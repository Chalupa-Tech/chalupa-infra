#!/usr/bin/env bash
# Real WireGuard tunnels between network namespaces, through a router that does
# what the Dustin site's does: one public address, a forwarded port per gateway,
# masquerade on the way out. Linux and root only; run by validate-infra.yml.
#
#   far (oracle1) 203.0.113.9 --- 203.0.113.1 router 192.168.2.1 --- one (dpi2), two (dpi3)
#   away (tpi1) 192.168.1.125 --- 192.168.1.1 nat 198.51.100.2 ---^
#
# `nat` is the Tayven site's router: it forwards nothing, so only what `away` has
# written to can answer it.
#
# Shows five things:
#   1. why the tunnels drifted: a gateway that listens on another port than the
#      one forwarded to it is seen by the far end at the wrong port;
#   2. that a gateway with the same port on both sides of the router stays where
#      the config says, whoever starts and whatever the router forgets;
#   3. that wg-tunnel-check repairs a tunnel that is dead at a wrong endpoint,
#      and leaves a working one alone;
#   4. that dpi3 can move to a port of its own under running tunnels, with a
#      reload at each end and the old forward still there;
#   5. that tpi1 loses dpi3 from dpi3's reload until its own, so both go together.
# The parts run side by side, each in its own namespaces; an argument runs one.
set -euo pipefail
[ "$(id -u)" = 0 ] || { echo "needs root" >&2; exit 2; }
here=$(cd "$(dirname "$0")" && pwd)
if [ $# = 0 ]; then
  logs=$(mktemp -d)
  trap 'rm -rf "$logs"' EXIT
  parts=(drift same repair move move-drifted nat)
  for part in "${parts[@]}"; do
    { if bash "$0" "$part" >"$logs/$part" 2>&1; then touch "$logs/$part.ok"; fi; } &
  done
  wait
  rc=0
  for part in "${parts[@]}"; do
    cat "$logs/$part"
    [ -f "$logs/$part.ok" ] || { echo "FAIL part $part"; rc=1; }
  done
  exit "$rc"
fi
part=$1
umask 077
work=$(mktemp -d)
# A copy, because Ubuntu's AppArmor profile keeps /usr/bin/wg out of $work.
mkdir "$work/bin"
cp "$(command -v wg)" "$work/bin/wg"
# wg0 here has no wg-quick unit: it started now.
printf '#!/bin/bash\necho "@$(date +%%s)"\n' >"$work/bin/systemctl"
chmod +x "$work/bin/systemctl"
PATH="$work/bin:$PATH"
spaces=(far router one two nat away)
cleanup() { for n in "${spaces[@]}"; do ip netns del "wgt-$part-$n" 2>/dev/null || true; done; rm -rf "$work"; }
trap cleanup EXIT
in_ns() { local n=$1; shift; ip netns exec "wgt-$part-$n" "$@"; }
bad=0
check() { # name, got, want
  if [ "$2" = "$3" ]; then echo "ok   $1"; else echo "FAIL $1: got '$2', want '$3'"; bad=1; fi
}

for n in "${spaces[@]}"; do ip netns add "wgt-$part-$n"; in_ns "$n" ip link set lo up; done
ip -n "wgt-$part-router" link add lan type bridge
ip -n "wgt-$part-router" addr add 192.168.2.1/24 dev lan
ip -n "wgt-$part-router" link set lan up
ip link add wan netns "wgt-$part-router" type veth peer name eth0 netns "wgt-$part-far"
ip -n "wgt-$part-router" addr add 203.0.113.1/24 dev wan
ip -n "wgt-$part-router" link set wan up
ip -n "wgt-$part-far" addr add 203.0.113.9/24 dev eth0
ip -n "wgt-$part-far" link set eth0 up
for n in one two; do
  ip link add "to-$n" netns "wgt-$part-router" type veth peer name eth0 netns "wgt-$part-$n"
  ip -n "wgt-$part-router" link set "to-$n" master lan up
  ip -n "wgt-$part-$n" link set eth0 up
done
ip -n "wgt-$part-one" addr add 192.168.2.24/24 dev eth0
ip -n "wgt-$part-two" addr add 192.168.2.250/24 dev eth0
for n in one two; do ip -n "wgt-$part-$n" route add default via 192.168.2.1; done
in_ns router sysctl -qw net.ipv4.ip_forward=1
in_ns router iptables -t nat -A POSTROUTING -o wan+ -j MASQUERADE
ip link add wan2 netns "wgt-$part-router" type veth peer name wan netns "wgt-$part-nat"
ip -n "wgt-$part-router" addr add 198.51.100.1/24 dev wan2
ip -n "wgt-$part-router" link set wan2 up
ip -n "wgt-$part-nat" addr add 198.51.100.2/24 dev wan
ip -n "wgt-$part-nat" link set wan up
ip -n "wgt-$part-nat" route add default via 198.51.100.1
ip link add lan netns "wgt-$part-nat" type veth peer name eth0 netns "wgt-$part-away"
ip -n "wgt-$part-nat" addr add 192.168.1.1/24 dev lan
ip -n "wgt-$part-nat" link set lan up
ip -n "wgt-$part-away" addr add 192.168.1.125/24 dev eth0
ip -n "wgt-$part-away" link set eth0 up
ip -n "wgt-$part-away" route add default via 192.168.1.1
in_ns nat sysctl -qw net.ipv4.ip_forward=1
in_ns nat iptables -t nat -A POSTROUTING -o wan -j MASQUERADE
in_ns nat iptables -A INPUT -i wan -p udp -j DROP

for n in far one two away; do wg genkey >"$work/$n.key"; wg pubkey <"$work/$n.key" >"$work/$n.pub"; done
address() { case $1 in far) echo 10.100.0.3 ;; one) echo 10.100.0.1 ;; two) echo 10.100.0.4 ;; away) echo 10.100.0.2 ;; esac; }
conf() { # gateway, its port, then "peer endpoint" pairs, endpoint "-" for one that dials us
  local n=$1 port=$2; shift 2
  printf '[Interface]\nListenPort = %s\nPrivateKey = %s\n' "$port" "$(<"$work/$n.key")"
  while [ $# -gt 0 ]; do
    printf '\n[Peer]\n# %s\nPublicKey = %s\nAllowedIPs = %s/32\nPersistentKeepalive = 1\n' \
      "$1" "$(<"$work/$1.pub")" "$(address "$1")"
    [ "$2" = - ] || printf 'Endpoint = %s\n' "$2"
    shift 2
  done
}
up() { # gateway
  ip -n "wgt-$part-$1" link add wg0 type wireguard
  in_ns "$1" wg setconf wg0 "$work/$1.conf"
  ip -n "wgt-$part-$1" addr add "$(address "$1")/24" dev wg0
  ip -n "wgt-$part-$1" link set wg0 up
}
down() { local n; for n in far one two away; do ip -n "wgt-$part-$n" link del wg0 2>/dev/null || true; done; }
endpoint() { in_ns "$1" wg show wg0 endpoints | awk -v k="$(<"$work/$2.pub")" '$1 == k { print $2 }'; }
reach() { # from, to: yes or no, within 12 s
  if in_ns "$1" timeout 12 bash -c "until ping -c1 -W1 $(address "$2") >/dev/null 2>&1; do :; done"; then echo yes; else echo no; fi
}

# The mesh with `two` listening on $1 and dialled on $2, started in the order given.
mesh() {
  local listen=$1 dialled=$2; shift 2
  down
  in_ns router conntrack -F 2>/dev/null
  in_ns router iptables -t nat -F PREROUTING
  in_ns router iptables -t nat -A PREROUTING -i wan+ -p udp --dport 51821 -j DNAT --to 192.168.2.24:51821
  in_ns router iptables -t nat -A PREROUTING -i wan+ -p udp --dport "$dialled" -j DNAT --to "192.168.2.250:$listen"
  conf far 51821 one 203.0.113.1:51821 two "203.0.113.1:$dialled" >"$work/far.conf"
  conf one 51821 far 203.0.113.9:51821 >"$work/one.conf"
  conf two "$listen" far 203.0.113.9:51821 >"$work/two.conf"
  local n
  for n in "$@"; do up "$n"; sleep 2; done
}
state() { echo "far->one $(endpoint far one), far->two $(endpoint far two), one->far $(endpoint one far), two->far $(endpoint two far)"; }

# What every endpoint should be once `two` has a port of its own.
want="far->one 203.0.113.1:51821, far->two 203.0.113.1:51823, one->far 203.0.113.9:51821, two->far 203.0.113.9:51821"

drift_part() {
echo "== 1. listening on 51821, dialled on 51822 (dpi3 on 2026-12-21 and 2026-12-23)"
drifted=0
for order in "two one far" "one two far" "far two one" "far one two"; do
  # shellcheck disable=SC2086
  mesh 51821 51822 $order
  sleep 3
  echo "     started $order: $(state)"
  [ "$(state)" = "far->one 203.0.113.1:51821, far->two 203.0.113.1:51822, one->far 203.0.113.9:51821, two->far 203.0.113.9:51821" ] || drifted=$((drifted + 1))
done
check "some start order leaves an endpoint that is not the configured one" "$([ "$drifted" -gt 0 ] && echo yes || echo no)" yes
}

same_part() {
echo "== 2. the same port on both sides of the router"
for order in "two one far" "one two far" "far two one" "far one two"; do
  # shellcheck disable=SC2086
  mesh 51823 51823 $order
  check "started $order: far reaches one" "$(reach far one)" yes
  check "started $order: far reaches two" "$(reach far two)" yes
  check "started $order: every endpoint is the configured one" "$(state)" "$want"
  for _ in 1 2 3; do in_ns router conntrack -F 2>/dev/null; sleep 2; done
  check "started $order: and still is after the router forgot everything" "$(state)" "$want"
done
}

repair_part() {
echo "== 3. the repair"
mesh 51823 51823 far one two
reach far one >/dev/null
reach far two >/dev/null
run_check() { # gateway, seconds without a handshake that count as dead
  mkdir -p "$work/state-$1" "$work/metrics-$1"
  in_ns "$1" env WG_CHECK_CONF="$work/$1.conf" WG_CHECK_STATE="$work/state-$1" WG_CHECK_METRICS="$work/metrics-$1" \
    WG_CHECK_DEAD_AFTER="$2" bash "$here/../files/wg-tunnel-check" wg0
}
# Both ends wrong: with one end right, its next packet corrects the other.
break_link() {
  in_ns one wg set wg0 peer "$(<"$work/far.pub")" endpoint 203.0.113.9:2451
  in_ns far wg set wg0 peer "$(<"$work/one.pub")" endpoint 203.0.113.1:2451
}
break_link
sleep 6
check "one and far do not find each other again alone" "$(in_ns one ping -c2 -W1 10.100.0.3 >/dev/null 2>&1 && echo yes || echo no)" no
check "two is not affected" "$(reach far two)" yes
run_check one 100000
check "a handshake that is not old enough changes nothing" "$(endpoint one far)" 203.0.113.9:2451
run_check one 3
check "one is back at the configured endpoint" "$(endpoint one far)" 203.0.113.9:51821
check "and the tunnel carries traffic, repaired from one end" "$(reach one far)" yes
check "far followed" "$(endpoint far one)" 203.0.113.1:51821
check "the metrics name the repair" "$(grep -c '^wireguard_peer_last_repair_timestamp_seconds{.*peer="far"} [1-9]' "$work/metrics-one/wireguard.prom")" 1
}

add_forward() { in_ns router iptables -t nat -A PREROUTING -i wan+ -p udp --dport 51823 -j DNAT --to 192.168.2.250:51823; }
move() { # which end goes first
  local first=$1 second=two got ping_two ping_one
  [ "$first" = far ] || second=far
  check "$first first: far reaches two before" "$(reach far two)" yes
  check "$first first: far reaches one before" "$(reach far one)" yes
  echo "     $first first, before: $(state)"
  add_forward
  conf far 51821 one 203.0.113.1:51821 two 203.0.113.1:51823 >"$work/far.conf"
  conf two 51823 far 203.0.113.9:51821 >"$work/two.conf"
  in_ns far ping -i 0.2 -c 75 -W 1 10.100.0.4 >"$work/ping-two" & ping_two=$!
  in_ns far ping -i 0.2 -c 75 -W 1 10.100.0.1 >"$work/ping-one" & ping_one=$!
  sleep 3
  in_ns "$first" wg syncconf wg0 "$work/$first.conf"
  sleep 5
  in_ns "$second" wg syncconf wg0 "$work/$second.conf"
  wait "$ping_two" || true
  wait "$ping_one" || true
  got=$(awk '/received/ { print $4 }' "$work/ping-two")
  lost_one=$((75 - $(awk '/received/ { print $4 }' "$work/ping-one")))
  echo "     $first first: $got of 75 pings to two answered, $lost_one to one lost; after: $(state)"
  # The far end learns the new port from two's next packet, a keepalive at the
  # latest (1 s here, 25 s on the nodes).
  check "$first first: two is away for less than 3 s" "$([ "$got" -ge 60 ] && echo yes || echo no)" yes
}
settled() { # which end went first
  for _ in 1 2 3; do in_ns router conntrack -F 2>/dev/null; sleep 2; done
  check "$1 first: every endpoint is the configured one, also after the router forgot everything" "$(state)" "$want"
}

move_part() {
echo "== 4. two moves from 51821 behind 51822 to 51823, whichever end goes first"
for first in two far; do
  mesh 51821 51822 one two far
  move "$first"
  check "$first first: one was not touched" "$([ "$lost_one" -le 1 ] && echo yes || echo no)" yes
  settled "$first"
done
}

move_drifted_part() {
echo "== 4b. the same with one away from its endpoint at the start: far's reload moves it back"
for first in two far; do
  mesh 51821 51822 two one far
  move "$first"
  check "$first first: one is reachable after" "$(reach far one)" yes
  settled "$first"
done
}

nat_part() {
echo "== 5. two moves, and away is behind a NAT of its own"
for how in alone together; do
  mesh 51821 51822 one two far
  conf two 51821 far 203.0.113.9:51821 away - >"$work/two.conf"
  in_ns two wg syncconf wg0 "$work/two.conf"
  conf away 51821 two 203.0.113.1:51822 >"$work/away.conf"
  up away
  check "$how: away reaches two before" "$(reach away two)" yes
  add_forward
  conf two 51823 far 203.0.113.9:51821 away - >"$work/two.conf"
  conf away 51821 two 203.0.113.1:51823 >"$work/away.conf"
  in_ns two wg syncconf wg0 "$work/two.conf"
  if [ "$how" = alone ]; then
    sleep 3
    check "alone: away has lost two, though it still writes to it" "$(reach away two)" no
    check "alone: far has not" "$(reach far two)" yes
  fi
  in_ns away wg syncconf wg0 "$work/away.conf"
  sleep 3
  check "$how: away is back within 3 s of its own reload" \
    "$(in_ns away ping -c1 -W1 10.100.0.4 >/dev/null 2>&1 && echo yes || echo no)" yes
  check "$how: at the configured endpoint" "$(endpoint away two)" 203.0.113.1:51823
done
}

case $part in
  drift) drift_part ;;
  same) same_part ;;
  repair) repair_part ;;
  move) move_part ;;
  move-drifted) move_drifted_part ;;
  nat) nat_part ;;
  *) echo "no part $part" >&2; exit 2 ;;
esac
exit "$bad"
