#!/usr/bin/env bash
# The home router switches between its two internet lines, under real WireGuard
# tunnels between network namespaces. Linux and root only; validate-infra.yml.
#
#   far (oracle1) 203.0.113.9 ------------------------- net
#   router, cable line (Comcast) 192.0.2.10 ----------- net
#   router, cell line (T-Mobile) 10.64.0.2 --- cgnat 198.18.0.10 --- net
#   away (tpi1) 192.168.1.125 --- nat 198.51.100.2 ---- net
#   one (dpi2) 192.168.2.24 and two (dpi3) 192.168.2.250 are behind router
#
# `cgnat` and `nat` let in only answers: nobody can dial home on the cell line,
# and nobody can dial `away`. `net` carries everything else.
#
# What is assumed about the router, from what was seen on it (ADR 007):
#   - a connection stays on the line it began on, as long as its record lives;
#   - when a line is given up, its records go;
#   - when the cable line returns, the cell line's records stay.
#
# An argument runs one part; without one they run side by side.
set -euo pipefail
[ "$(id -u)" = 0 ] || { echo "needs root" >&2; exit 2; }
here=$(cd "$(dirname "$0")" && pwd)
if [ $# = 0 ]; then
  logs=$(mktemp -d)
  trap 'rm -rf "$logs"' EXIT
  parts=(today stuck relay itself oneway late reboot again alarm)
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
# wg0 here has no wg-quick unit: it started once, after the configs were written.
# shellcheck disable=SC2016 # the stub reads the file, not this line
printf '#!/bin/bash\necho "@$(<%q)"\n' "$work/started" >"$work/bin/systemctl"
chmod +x "$work/bin/systemctl"
PATH="$work/bin:$PATH"
spaces=(net far router cgnat one two nat away)
# shellcheck disable=SC2329 # the trap runs it
cleanup() { for n in "${spaces[@]}"; do ip netns del "wgl-$part-$n" 2>/dev/null || true; done; rm -rf "$work"; }
trap cleanup EXIT
in_ns() { local n=$1; shift; ip netns exec "wgl-$part-$n" "$@"; }
ipn() { local n=$1; shift; ip -n "wgl-$part-$n" "$@"; }
bad=0
check() { # name, got, want
  if [ "$2" = "$3" ]; then echo "ok   $1"; else echo "FAIL $1: got '$2', want '$3'"; bad=1; fi
}
wire() { # ns, its device, its address or -, other ns, device, address or -
  ip link add "$2" netns "wgl-$part-$1" type veth peer name "$5" netns "wgl-$part-$4"
  [ "$3" = - ] || ipn "$1" addr add "$3" dev "$2"
  [ "$6" = - ] || ipn "$4" addr add "$6" dev "$5"
  ipn "$1" link set "$2" up
  ipn "$4" link set "$5" up
}

for n in "${spaces[@]}"; do
  ip netns add "wgl-$part-$n"
  ipn "$n" link set lo up
  in_ns "$n" sysctl -qw net.ipv4.ip_forward=1 net.ipv4.conf.all.rp_filter=0 net.ipv4.conf.default.rp_filter=0
done
wire far eth0 203.0.113.9/24 net far 203.0.113.1/24
wire router cable 192.0.2.10/24 net cable 192.0.2.1/24
wire router cell 10.64.0.2/24 cgnat in 10.64.0.1/24
wire cgnat out 198.18.0.10/24 net cell 198.18.0.1/24
wire nat out 198.51.100.2/24 net away 198.51.100.1/24
wire away eth0 192.168.1.125/24 nat in 192.168.1.1/24
ipn router link add lan type bridge
ipn router addr add 192.168.2.1/24 dev lan
ipn router link set lan up
wire one eth0 192.168.2.24/24 router to-one -
wire two eth0 192.168.2.250/24 router to-two -
ipn router link set to-one master lan
ipn router link set to-two master lan
ipn far route add default via 203.0.113.1
ipn cgnat route add default via 198.18.0.1
ipn nat route add default via 198.51.100.1
ipn away route add default via 192.168.1.1
ipn one route add default via 192.168.2.1
ipn two route add default via 192.168.2.1
# Another port outside than inside, which a carrier's NAT is free to choose.
in_ns cgnat iptables -t nat -A POSTROUTING -o out -p udp -j MASQUERADE --random-fully
in_ns cgnat iptables -A FORWARD -i out -m conntrack --ctstate NEW -j DROP
in_ns nat iptables -t nat -A POSTROUTING -o out -j MASQUERADE
in_ns nat iptables -A INPUT -i out -p udp -j DROP
in_ns nat iptables -A FORWARD -i out -m conntrack --ctstate NEW -j DROP

ipn router route add default via 192.0.2.1
ipn router route add default via 192.0.2.1 table 1
ipn router route add default via 10.64.0.1 table 2
ipn router rule add fwmark 1 table 1
ipn router rule add fwmark 2 table 2
mangle() { in_ns router iptables -t mangle -A "$@"; }
mangle PREROUTING -i cable -j CONNMARK --set-mark 1
mangle PREROUTING -i cell -j CONNMARK --set-mark 2
mangle PREROUTING -i lan -j CONNMARK --restore-mark
mangle POSTROUTING -o cable -j CONNMARK --set-mark 1
mangle POSTROUTING -o cell -j CONNMARK --set-mark 2
in_ns router iptables -t nat -A POSTROUTING -o cable -j MASQUERADE
in_ns router iptables -t nat -A POSTROUTING -o cell -j MASQUERADE
in_ns router iptables -t nat -A PREROUTING -i cable -p udp --dport 51821 -j DNAT --to 192.168.2.24:51821
in_ns router iptables -t nat -A PREROUTING -i cable -p udp --dport 51823 -j DNAT --to 192.168.2.250:51823

cut() { in_ns net iptables -I FORWARD -i "$1" -j DROP; in_ns net iptables -I FORWARD -o "$1" -j DROP; }
mend() { in_ns net iptables -D FORWARD -i "$1" -j DROP; in_ns net iptables -D FORWARD -o "$1" -j DROP; }
forget() { in_ns router conntrack -D --mark "$1" >/dev/null 2>&1 || true; } # fails when there is none
cable_fails() { cut cable; ipn router route replace default via 10.64.0.1; forget 1; }
cable_returns() { mend cable; ipn router route replace default via 192.0.2.1; }

for n in far one two away; do wg genkey >"$work/$n.key"; wg pubkey <"$work/$n.key" >"$work/$n.pub"; done
declare -A address=([far]=10.100.0.3 [one]=10.100.0.1 [two]=10.100.0.4 [away]=10.100.0.2)
declare -A port=([far]=51821 [one]=51821 [two]=51823 [away]=51821)
# A third of the nodes' 25 s where the check runs by itself, as its other times:
# with one a second the tunnels told it far more than they do on the nodes.
case $part in today | stuck | relay) keepalive=1 ;; *) keepalive=8 ;; esac
# What each peer may send, as in host_vars.
declare -A prefixes=([far]="10.100.0.3/32" [one]="10.100.0.1/32,192.168.2.0/24"
  [two]="10.100.0.4/32,192.168.2.250/32" [away]="10.100.0.2/32,192.168.1.0/24")
conf() { # gateway, then "peer endpoint" pairs, endpoint "-" for one that dials us
  local n=$1; shift
  printf '[Interface]\nListenPort = %s\nPrivateKey = %s\n' "${port[$n]}" "$(<"$work/$n.key")"
  while [ $# -gt 0 ]; do
    printf '\n[Peer]\n# %s\nPublicKey = %s\nAllowedIPs = %s\nPersistentKeepalive = %s\n' \
      "$1" "$(<"$work/$1.pub")" "${prefixes[$1]}" "$keepalive"
    [ "$2" = - ] || printf 'Endpoint = %s\n' "$2"
    shift 2
  done
}
home=192.0.2.10
conf far one $home:51821 two $home:51823 away - >"$work/far.conf"
conf one far 203.0.113.9:51821 away - >"$work/one.conf"
conf two far 203.0.113.9:51821 away - >"$work/two.conf"
conf away one $home:51821 two $home:51823 far 203.0.113.9:51821 >"$work/away.conf"
date +%s >"$work/started"
for n in far one two away; do
  ipn "$n" link add wg0 mtu 1420 type wireguard
  in_ns "$n" wg setconf wg0 "$work/$n.conf"
  ipn "$n" addr add "${address[$n]}/32" dev wg0
  ipn "$n" link set wg0 up
  ipn "$n" route add 10.100.0.0/24 dev wg0
done
ipn far route add 192.168.1.0/24 dev wg0
ipn far route add 192.168.2.0/24 dev wg0
ipn away route add 192.168.2.0/24 dev wg0
ipn one route add 192.168.1.0/24 dev wg0
ipn two route add 192.168.1.0/24 dev wg0

endpoint() { in_ns "$1" wg show wg0 endpoints | awk -v k="$(<"$work/$2.pub")" '$1 == k { print $2 }'; }
received() { in_ns "$1" wg show wg0 transfer | awk -v k="$(<"$work/$2.pub")" '$1 == k { print $2 }'; }
ping1() { in_ns "$1" ping -c1 -W1 "${address[$2]}" >/dev/null 2>&1; }
# yes or no; the third is how long to go on trying. It prints the time to stderr.
reach() {
  local began=$SECONDS
  while [ $((SECONDS - began)) -lt "${3:-20}" ]; do
    if ping1 "$1" "$2"; then echo "     $1 reached $2 after $((SECONDS - began)) s" >&2; echo yes; return; fi
  done
  echo no
}
line() { case $(endpoint "$1" "$2") in "$home":*) echo cable ;; 198.18.0.10:*) echo cell ;; *) endpoint "$1" "$2" ;; esac; }
run_check() { # gateway, seconds without a handshake that count as dead; here it never goes round
  mkdir -p "$work/state-$1" "$work/metrics-$1"
  in_ns "$1" env WG_CHECK_CONF="$work/$1.conf" WG_CHECK_STATE="$work/state-$1" WG_CHECK_METRICS="$work/metrics-$1" \
    WG_CHECK_APPLIED=/nonexistent WG_CHECK_RELAYS=/nonexistent WG_CHECK_DEAD_AFTER="$2" bash "$here/../files/wg-tunnel-check" wg0
}
all_up() {
  local pair
  for pair in "far one" "far two" "away one" "away two" "away far"; do
    # shellcheck disable=SC2086
    check "$1: ${pair/ / reaches }" "$(reach $pair)" yes
  done
}

today_part() {
echo "== 1. a switch and back, with the tunnels as they are today"
all_up "on cable"
cable_fails
check "cable down: far reaches one, because home dials it" "$(reach far one 40)" yes
check "cable down: far reaches two" "$(reach far two 40)" yes
check "cable down: far sees one on the cell line" "$(line far one)" cell
check "cable down: away cannot reach one" "$(reach away one)" no
check "cable down: away cannot reach two" "$(reach away two)" no
check "cable down: away still reaches far" "$(reach away far)" yes
run_check away 5
check "cable down: the check on away changes nothing" "$(endpoint away one)" $home:51821
check "cable down: and away still cannot reach one" "$(reach away one 10)" no
run_check far 180
check "cable down: the check leaves far's working tunnel on the cell line" "$(line far one)" cell
in_ns far wg syncconf wg0 "$work/far.conf"
check "cable down: a reload on far points it at the cable line" "$(line far one)" cable
check "cable down: and home's next packet corrects that" "$(reach far one)" yes
check "cable down: far is on the cell line again" "$(line far one)" cell
cable_returns
check "cable back: away reaches one" "$(reach away one 40)" yes
check "cable back: away reaches two" "$(reach away two 40)" yes
}

stuck_part() {
echo "== 2. a tunnel left on the cell line"
all_up "on cable"
cable_fails
check "cable down: far reaches one" "$(reach far one 40)" yes
cable_returns
sleep 15
run_check far 180
check "cable back for 15 s: far still has one on the cell line" "$(line far one)" cell
check "cable back for 15 s: and two" "$(line far two)" cell
check "cable back: that tunnel works" "$(reach far one)" yes
# The cell line dies and the router does not notice: only the check helps.
cut cell
check "cell dead, its records kept: far loses one" "$(reach far one 8)" no
run_check far 5
check "cell dead: the check points far at the cable line" "$(line far one)" cable
check "cell dead: and the tunnel is back" "$(reach far one 40)" yes
echo "     one now has far at $(endpoint one far), two has far at $(endpoint two far)"
}

# away and one reach each other through far: the prefixes a peer may send move
# to far's entry. One command each way; WireGuard takes them from the old entry.
via_far() { in_ns "$1" wg set wg0 peer "$(<"$work/far.pub")" allowed-ips "${prefixes[far]},${prefixes[$2]}"; }
direct() { in_ns "$1" wg set wg0 peer "$(<"$work/$2.pub")" allowed-ips "${prefixes[$2]}"; }
grows() { local was; was=$(received "$1" "$2"); sleep 4; if [ "$(received "$1" "$2")" -gt "$was" ]; then echo yes; else echo no; fi; }

relay_part() {
echo "== 3. away and home through far while the cable line is down"
all_up "on cable"
check "on cable: away keeps receiving from one, nothing else sent" "$(grows away one)" yes
cable_fails
check "cable down: far reaches one" "$(reach far one 40)" yes
check "cable down: far reaches two" "$(reach far two 40)" yes
check "cable down: away receives nothing from one" "$(grows away one)" no
check "cable down: one receives nothing from away" "$(grows one away)" no
via_far away one
check "only away has moved: no answer from one" "$(reach away one 6)" no
via_far one away
check "both have moved: away reaches one" "$(reach away one)" yes
check "and one reaches away" "$(reach one away)" yes
check "two has not moved: away cannot reach it" "$(reach away two 6)" no
in_ns away wg set wg0 peer "$(<"$work/far.pub")" allowed-ips "${prefixes[far]},${prefixes[one]},${prefixes[two]}"
via_far two away
check "two has moved: away reaches it" "$(reach away two)" yes
check "and still reaches one" "$(reach away one)" yes
check "the sites' own addresses too" \
  "$(in_ns away ping -c2 -W2 -I 192.168.1.125 192.168.2.24 >/dev/null 2>&1 && echo yes || echo no)" yes
check "a full packet passes unbroken" \
  "$(in_ns away ping -c2 -W2 -M "do" -s 1392 10.100.0.1 >/dev/null 2>&1 && echo yes || echo no)" yes
check "away still reaches far" "$(reach away far)" yes
cable_returns
sleep 20
check "cable back: away receives from one again, though traffic goes through far" "$(grows away one)" yes
check "cable back: and one from away" "$(grows one away)" yes
in_ns away ping -i 0.2 -c 50 -W 1 10.100.0.1 >"$work/ping" & local ping=$!
sleep 3
direct away one
sleep 2
direct one away
wait "$ping" || true
echo "     $(grep received "$work/ping"), the two ends moved 2 s apart"
direct away two
direct two away
all_up "direct again"
check "far has only its own prefix on away again" \
  "$(in_ns away wg show wg0 allowed-ips | awk -v k="$(<"$work/far.pub")" '$1 == k { $1 = ""; print }' | tr -d ' ')" 10.100.0.3/32
}

# From here on wg-tunnel-check runs by itself, as its timer does: by the clock,
# with every time but WireGuard's own 180 s at a third or less of the real one.
declare -A watcher=()
watch_over() { # gateway...
  local n
  for n in "$@"; do
    mkdir -p "$work/state-$n" "$work/metrics-$n" "$work/run-$n"
    case $n in away) printf 'one far\ntwo far\n' ;; *) echo "away far" ;; esac >"$work/$n.relay"
    while :; do
      in_ns "$n" env WG_CHECK_CONF="$work/$n.conf" WG_CHECK_STATE="$work/state-$n" WG_CHECK_METRICS="$work/metrics-$n" \
        WG_CHECK_APPLIED=/nonexistent WG_CHECK_RELAYS="$work/$n.relay" WG_CHECK_RUN="$work/run-$n" WG_CHECK_LOST_AFTER=13 \
        WG_CHECK_SPLIT_AFTER=8 WG_CHECK_QUIET_AFTER=6 WG_CHECK_PING_WAIT=1 WG_CHECK_STEADY_FOR=18 bash "$here/../files/wg-tunnel-check" wg0 >>"$work/log-$n" 2>&1 || true
      sleep $((3 - $(date +%s) % 3))
    done &
    watcher[$n]=$!
  done
}
unwatch() { kill "${watcher[$1]}"; wait "${watcher[$1]}" 2>/dev/null || true; }
goes() { # gateway, peer: round or direct, as the kernel has it
  if [ "$(in_ns "$1" wg show wg0 allowed-ips | awk -v k="$(<"$work/$2.pub")" '$1 == k { print $2 }')" = "(none)" ]; then
    echo round
  else
    echo direct
  fi
}
ways() { echo "$(goes away one) $(goes one away) $(goes away two) $(goes two away)"; }
becomes() { # what ways must print, within how many seconds; prints what it was last
  local began=$SECONDS now
  while :; do
    now=$(ways)
    if [ "$now" = "$1" ]; then echo "     '$1' after $((SECONDS - began)) s" >&2; break; fi
    [ $((SECONDS - began)) -lt "$2" ] || break
    sleep 0.3
  done
  echo "$now"
}
told() { local n; for n in one two away; do [ ! -f "$work/log-$n" ] || sed "s/^/     $n: /" "$work/log-$n"; done; }
direct4="direct direct direct direct" round4="round round round round"

itself_part() {
echo "== 4. both ends go round by themselves, and back"
watch_over away one two
all_up "on cable"
sleep 20
check "on cable: nobody goes round" "$(ways)" "$direct4"
cable_fails
check "cable down: all four go round" "$(becomes "$round4" 30)" "$round4"
check "away reaches one" "$(reach away one)" yes
check "away reaches two" "$(reach away two)" yes
# A run writes its metrics last, after it has moved anything.
told_round() { grep -c '^wireguard_peer_relayed{.*} 1$' "$work/metrics-away/wireguard.prom" || true; }
for _ in $(seq 50); do [ "$(told_round)" != 2 ] || break; sleep 0.2; done
check "the metric says so" "$(told_round)" 2
in_ns away ping -i 0.2 -W 1 10.100.0.1 >"$work/ping" & local ping=$!
sleep 5
cable_returns
check "cable back: all four return" "$(becomes "$direct4" 75)" "$direct4"
sleep 4
kill -INT "$ping"
wait "$ping" || true
echo "     $(grep received "$work/ping"), from while round to back on the direct tunnel"
check "the return cost at most 5 s" \
  "$(awk '/received/ { print ($1 - $4 <= 25) ? "yes" : "no" }' "$work/ping")" yes
all_up "direct again"
sleep 20
check "and they stay" "$(ways)" "$direct4"
}

oneway_part() {
echo "== 5. only one direction is lost"
watch_over away one two
all_up "on cable"
in_ns net iptables -I FORWARD -i away -o cable -j DROP
check "home hears nothing from away: all four go round" "$(becomes "$round4" 30)" "$round4"
check "away reaches one" "$(reach away one)" yes
sleep 30
check "30 s later still round" "$(ways)" "$round4"
in_ns net iptables -D FORWARD -i away -o cable -j DROP
check "mended: all four return" "$(becomes "$direct4" 150)" "$direct4"
all_up "direct again"
}

late_part() {
echo "== 6. one end without the check, as tpi1 is until it is set up by hand"
watch_over one two
all_up "on cable"
cable_fails
check "cable down: only home goes round" "$(becomes "direct round direct round" 30)" "direct round direct round"
check "far reaches one all the same" "$(reach far one 40)" yes
cable_returns
check "cable back: home returns" "$(becomes "$direct4" 60)" "$direct4"
all_up "direct again"
}

reboot_part() {
echo "== 7. one end is off for a while"
watch_over away one two
all_up "on cable"
unwatch one
ipn one link set wg0 down
check "one is off: away goes round for it alone" "$(becomes "round direct direct direct" 30)" "round direct direct direct"
sleep 10
rm -rf "$work/run-one"
ipn one link set wg0 up
ipn one route add 10.100.0.0/24 dev wg0
ipn one route add 192.168.1.0/24 dev wg0
watch_over one
check "one is on again: away reaches it" "$(reach away one 40)" yes
check "on the direct tunnels" "$(becomes "$direct4" 30)" "$direct4"
}

again_part() {
echo "== 8. the line comes back, and fails again"
watch_over away one two
all_up "on cable"
cable_fails
check "cable down: all four go round" "$(becomes "$round4" 30)" "$round4"
cable_returns
check "cable back: away receives from one again" "$(sleep 20; grows away one)" yes
cable_fails
sleep 3
check "cable down again: away reaches one" "$(reach away one 60)" yes
check "all four end up round" "$(becomes "$round4" 40)" "$round4"
cable_returns
# No new handshake was due in the second break, and one may take two minutes.
check "cable back for good: all four return" "$(becomes "$direct4" 150)" "$direct4"
all_up "direct again"
}

alarm_part() {
echo "== 9. a false alarm: one end alone gets no answer, and the tunnel works"
watch_over away one two
all_up "on cable"
# First its whole line: then far does not answer either, and a move would not help.
in_ns one iptables -I INPUT -i wg0 -p icmp --icmp-type echo-reply -j DROP
sleep 25
check "no answer from far either: nobody goes round" "$(ways)" "$direct4"
in_ns one iptables -D INPUT -i wg0 -p icmp --icmp-type echo-reply -j DROP
sleep 5
in_ns one iptables -I INPUT -i wg0 -s "${address[away]}" -p icmp --icmp-type echo-reply -j DROP
check "one goes round, alone" "$(becomes "direct round direct direct" 30)" "direct round direct direct"
in_ns one iptables -D INPUT -i wg0 -s "${address[away]}" -p icmp --icmp-type echo-reply -j DROP
check "and is back before away follows it" "$(becomes "$direct4" 13)" "$direct4"
check "away never went round" "$(grep -c 'going through' "$work/log-away" || true)" 0
all_up "direct again"
sleep 20
check "and they stay" "$(ways)" "$direct4"
}

case $part in
  itself | oneway | late | reboot | again | alarm)
    case $part in
      itself) itself_part ;;
      oneway) oneway_part ;;
      late) late_part ;;
      reboot) reboot_part ;;
      again) again_part ;;
      alarm) alarm_part ;;
    esac
    told
    for n in "${!watcher[@]}"; do unwatch "$n"; done
    ;;
  today) today_part ;;
  stuck) stuck_part ;;
  relay) relay_part ;;
  *) echo "no part $part" >&2; exit 2 ;;
esac
exit "$bad"
