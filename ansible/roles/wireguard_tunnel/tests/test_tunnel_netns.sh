#!/usr/bin/env bash
# Real WireGuard tunnels between network namespaces, through a router that does
# what the Dustin site's does: one public address, a forwarded port per gateway,
# masquerade on the way out. Linux and root only; run by validate-infra.yml.
#
#   far (oracle1) 203.0.113.9 --- 203.0.113.1 router 192.168.2.1 --- one (dpi2), two (dpi3)
#
# Shows four things:
#   1. why the tunnels drifted: a gateway that listens on another port than the
#      one forwarded to it is seen by the far end at the wrong port;
#   2. that a gateway with the same port on both sides of the router stays where
#      the config says, whoever starts and whatever the router forgets;
#   3. that wg-tunnel-check repairs a tunnel that is dead at a wrong endpoint,
#      and leaves a working one alone;
#   4. that dpi3 can move to a port of its own under running tunnels, with a
#      reload at each end and the old forward still there.
set -euo pipefail
[ "$(id -u)" = 0 ] || { echo "needs root" >&2; exit 2; }
here=$(cd "$(dirname "$0")" && pwd)
umask 077
work=$(mktemp -d)
# A copy, because Ubuntu's AppArmor profile keeps /usr/bin/wg out of $work.
mkdir "$work/bin"
cp "$(command -v wg)" "$work/bin/wg"
# wg0 here has no wg-quick unit: it started now.
printf '#!/bin/bash\necho "@$(date +%%s)"\n' >"$work/bin/systemctl"
chmod +x "$work/bin/systemctl"
PATH="$work/bin:$PATH"
spaces=(far router one two)
cleanup() { for n in "${spaces[@]}"; do ip netns del "wgt-$n" 2>/dev/null || true; done; rm -rf "$work"; }
trap cleanup EXIT
in_ns() { local n=$1; shift; ip netns exec "wgt-$n" "$@"; }
bad=0
check() { # name, got, want
  if [ "$2" = "$3" ]; then echo "ok   $1"; else echo "FAIL $1: got '$2', want '$3'"; bad=1; fi
}

for n in "${spaces[@]}"; do ip netns add "wgt-$n"; in_ns "$n" ip link set lo up; done
ip -n wgt-router link add lan type bridge
ip -n wgt-router addr add 192.168.2.1/24 dev lan
ip -n wgt-router link set lan up
ip link add wan netns wgt-router type veth peer name eth0 netns wgt-far
ip -n wgt-router addr add 203.0.113.1/24 dev wan
ip -n wgt-router link set wan up
ip -n wgt-far addr add 203.0.113.9/24 dev eth0
ip -n wgt-far link set eth0 up
for n in one two; do
  ip link add "to-$n" netns wgt-router type veth peer name eth0 netns "wgt-$n"
  ip -n wgt-router link set "to-$n" master lan up
  ip -n "wgt-$n" link set eth0 up
done
ip -n wgt-one addr add 192.168.2.24/24 dev eth0
ip -n wgt-two addr add 192.168.2.250/24 dev eth0
for n in one two; do ip -n "wgt-$n" route add default via 192.168.2.1; done
in_ns router sysctl -qw net.ipv4.ip_forward=1
in_ns router iptables -t nat -A POSTROUTING -o wan -j MASQUERADE

for n in far one two; do wg genkey >"$work/$n.key"; wg pubkey <"$work/$n.key" >"$work/$n.pub"; done
address() { case $1 in far) echo 10.100.0.3 ;; one) echo 10.100.0.1 ;; two) echo 10.100.0.4 ;; esac; }
conf() { # gateway, its port, then "peer endpoint" pairs
  local n=$1 port=$2; shift 2
  printf '[Interface]\nListenPort = %s\nPrivateKey = %s\n' "$port" "$(<"$work/$n.key")"
  while [ $# -gt 0 ]; do
    printf '\n[Peer]\n# %s\nPublicKey = %s\nEndpoint = %s\nAllowedIPs = %s/32\nPersistentKeepalive = 1\n' \
      "$1" "$(<"$work/$1.pub")" "$2" "$(address "$1")"
    shift 2
  done
}
up() { # gateway
  ip -n "wgt-$1" link add wg0 type wireguard
  in_ns "$1" wg setconf wg0 "$work/$1.conf"
  ip -n "wgt-$1" addr add "$(address "$1")/24" dev wg0
  ip -n "wgt-$1" link set wg0 up
}
down() { local n; for n in far one two; do ip -n "wgt-$n" link del wg0 2>/dev/null || true; done; }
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
  in_ns router iptables -t nat -A PREROUTING -i wan -p udp --dport 51821 -j DNAT --to 192.168.2.24:51821
  in_ns router iptables -t nat -A PREROUTING -i wan -p udp --dport "$dialled" -j DNAT --to "192.168.2.250:$listen"
  conf far 51821 one 203.0.113.1:51821 two "203.0.113.1:$dialled" >"$work/far.conf"
  conf one 51821 far 203.0.113.9:51821 >"$work/one.conf"
  conf two "$listen" far 203.0.113.9:51821 >"$work/two.conf"
  local n
  for n in "$@"; do up "$n"; sleep 2; done
}
state() { echo "far->one $(endpoint far one), far->two $(endpoint far two), one->far $(endpoint one far), two->far $(endpoint two far)"; }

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

echo "== 2. the same port on both sides of the router"
want="far->one 203.0.113.1:51821, far->two 203.0.113.1:51823, one->far 203.0.113.9:51821, two->far 203.0.113.9:51821"
for order in "two one far" "one two far" "far two one" "far one two"; do
  # shellcheck disable=SC2086
  mesh 51823 51823 $order
  check "started $order: far reaches one" "$(reach far one)" yes
  check "started $order: far reaches two" "$(reach far two)" yes
  check "started $order: every endpoint is the configured one" "$(state)" "$want"
  for _ in 1 2 3; do in_ns router conntrack -F 2>/dev/null; sleep 2; done
  check "started $order: and still is after the router forgot everything" "$(state)" "$want"
done

echo "== 3. the repair"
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

echo "== 4. two moves from 51821 behind 51822 to 51823, whichever end goes first"
for first in two far; do
  mesh 51821 51822 two one far
  check "$first first: far reaches two before" "$(reach far two)" yes
  in_ns router iptables -t nat -A PREROUTING -i wan -p udp --dport 51823 -j DNAT --to 192.168.2.250:51823
  conf far 51821 one 203.0.113.1:51821 two 203.0.113.1:51823 >"$work/far.conf"
  conf two 51823 far 203.0.113.9:51821 >"$work/two.conf"
  in_ns far ping -i 0.2 -c 100 -W 1 10.100.0.4 >"$work/ping-two" &
  in_ns far ping -i 0.2 -c 100 -W 1 10.100.0.1 >"$work/ping-one" &
  sleep 3
  in_ns "$first" wg syncconf wg0 "$work/$first.conf"
  sleep 6
  if [ "$first" = two ]; then second=far; else second=two; fi
  in_ns "$second" wg syncconf wg0 "$work/$second.conf"
  wait
  got=$(awk '/received/ { print $4 }' "$work/ping-two")
  echo "     $first first: $got of 100 pings to two answered"
  # The far end learns the new port from two's next packet, a keepalive at the
  # latest (1 s here, 25 s on the nodes).
  check "$first first: two is away for less than 3 s" "$([ "$got" -ge 85 ] && echo yes || echo no)" yes
  check "$first first: one is not touched" "$(awk '/received/ { print ($4 >= 98 ? "yes" : "no") }' "$work/ping-one")" yes
  check "$first first: every endpoint is the configured one" "$(state)" "$want"
  for _ in 1 2 3; do in_ns router conntrack -F 2>/dev/null; sleep 2; done
  check "$first first: and still is after the router forgot everything" "$(state)" "$want"
done
exit "$bad"
