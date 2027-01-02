#!/usr/bin/env python3
"""Check offline when two gateways go round a dead tunnel, and when they return.

Runs files/wg-tunnel-check for dpi2 and tpi1 in turn, every 10 seconds of a
made-up clock, against a model of the lines between them. The model answers the
script's `wg`, `ping` and `date`; what the script sets goes back into it. A
packet arrives only if both ends send and accept it on the same way, as in
WireGuard, and an end that goes round counts nothing as received on the direct
tunnel but handshakes and keepalives: data that comes from an address the peer
may not use now is dropped uncounted (wg_packet_consume_data_done, receive.c).
test_line_switch_netns.sh does the same with real tunnels, on Linux.

What takes both ends runs twice: with them in step, and with one 5 seconds later.

Run from anywhere: python3 ansible/roles/wireguard_tunnel/tests/test_way_round.py
Needs jinja2 and PyYAML. Exits 1 on any mismatch.
"""

import concurrent.futures
import os
import pathlib
import shutil
import subprocess
import sys
import tempfile

import jinja2
import yaml

ROLE = pathlib.Path(__file__).resolve().parent.parent
HOST_VARS = ROLE.parent.parent / "inventory/host_vars"
GATEWAYS = {h: yaml.safe_load((HOST_VARS / h / "wireguard.yml").read_text()) for h in ("dpi2", "dpi3", "oracle1", "tpi1")}
HOME, AWAY, VIA = "dpi2", "tpi1", "oracle1"
STEADY = 100  # shorter than on the nodes, to keep the test short
START = 2_000_000_000
# Functions, read through BASH_ENV: a program for each would take most of the time.
STUBS = """say() { local text; text=$(<"$D/$1"); printf '%s\\n' "$text"; }
wg() {
  case "$1 $3" in
    "show listen-port") ;;
    "show dump") say dump ;;
    "set peer")
      [ ! -f "$D/cut-off" ] || [ "$5" != allowed-ips ] || { echo "$4 $6" >>"$D/sets"; kill -9 $$; }
      echo "$4 $6" >>"$D/sets"
      ;;
    *) echo "stub wg: $*" >&2; return 2 ;;
  esac
}
ping() { [ ! -f "$D/broken-ping" ] || return 2; [ -f "$D/answers-${!#}" ]; }
date() { say clock; }
hostname() { say name; }
systemctl() { # with a file "restarts", wg0 starts again after the first look
  say started
  if [ -f "$D/restarts" ]; then cat "$D/restarts" >"$D/started"; fi
}
stat() { case "$3" in */wg0.conf) say written ;; *) return 1 ;; esac; }
"""


def render(template, host):
    env = jinja2.Environment(trim_blocks=True, keep_trailing_newline=True)
    text = (ROLE / "templates" / template).read_text()
    return env.from_string(text).render(**{**GATEWAYS[host], "wg_private_key": "x", "wg_interface": "wg0"})


class End:
    def __init__(self, folder, name):
        self.dir, self.name = folder / name, name
        self.peers = {p["name"]: p for p in GATEWAYS[name]["wg_peers"]}
        for d in ("run", "state", "metrics"):
            (self.dir / d).mkdir(parents=True)
        for file, text in (("wg0.conf", render("wg0.conf.j2", name)), ("wg0.relay", render("wg0.relay.j2", name)),
                           ("stubs", STUBS), ("name", name), ("started", "@100"), ("written", "50")):  # fmt: skip
            (self.dir / file).write_text(text)
        self.log = ""
        self.received = 1000
        self.on = True
        self.restart()

    def restart(self):
        """wg0 takes its config again."""
        self.holds = {n: list(p["allowed_ips"]) for n, p in self.peers.items()}

    def round(self, other):
        moved = set(self.peers[other]["allowed_ips"])
        assert not moved & set(self.holds[other]) or not moved & set(self.holds[VIA]), self.holds
        return moved <= set(self.holds[VIA])

    def run(self, now, other, handshakes, answers):
        key = {n: p["public_key"] for n, p in self.peers.items()}
        rows = []
        for n in self.peers:
            received = self.received if n == other else now
            rows.append([key[n], "(none)", self.peers[n].get("endpoint") or "71.211.153.88:51821",
                         ",".join(self.holds[n]) or "(none)", handshakes.get(n, now - 40), received, 1, 25])  # fmt: skip
        (self.dir / "dump").write_text("SECRET\tpublic\t51821\toff\n" + "".join("\t".join(map(str, r)) + "\n" for r in rows))
        (self.dir / "clock").write_text(str(now))
        (self.dir / "sets").write_text("")
        for n in self.peers:
            file = self.dir / f"answers-{GATEWAYS[n]['wg_tunnel_ip'].split('/')[0]}"
            file.touch() if answers.get(n, True) else file.unlink(missing_ok=True)
        env = {**os.environ, "BASH_ENV": f"{self.dir}/stubs", "D": str(self.dir),
               "WG_CHECK_CONF": f"{self.dir}/wg0.conf", "WG_CHECK_RELAYS": f"{self.dir}/wg0.relay",
               "WG_CHECK_STATE": f"{self.dir}/state", "WG_CHECK_METRICS": f"{self.dir}/metrics",
               "WG_CHECK_RUN": f"{self.dir}/run", "WG_CHECK_STEADY_FOR": str(STEADY)}  # fmt: skip
        done = subprocess.run(["bash", ROLE / "files/wg-tunnel-check", "wg0"], capture_output=True, text=True, env=env, check=False)
        self.rc = done.returncode
        self.log += "".join(f"{now - START:5} {self.name} {line}\n" for line in (done.stdout + done.stderr).splitlines())
        names = {k: n for n, k in key.items()}
        self.greeted = False
        for line in (self.dir / "sets").read_text().splitlines():
            peer, value = line.split()
            if value == "off":  # and on again in the same command: a keepalive goes out
                self.greeted |= names[peer] == other
            if "/" not in value:
                continue  # an endpoint
            for holder in self.holds.values():  # WireGuard takes a prefix from whoever had it
                holder[:] = [ip for ip in holder if ip not in value.split(",")]
            self.holds[names[peer]] = value.split(",")
        # The metric is there for a peer with a way round, and says what the kernel holds.
        found = [r for r in (self.dir / "metrics/wireguard.prom").read_text().splitlines() if r.startswith("wireguard_peer_relayed{")]
        want = f'wireguard_peer_relayed{{gateway="{self.name}",peer="{other}"}} {int(self.round(other))}'
        if (self.dir / "cut-off").exists():
            return  # it ended before it wrote them
        self.reported = (want in found) if f"\n{other} " in (self.dir / "wg0.relay").read_text() else not found


class World:
    """The direct tunnel, each direction apart, and the way through oracle1."""

    def __init__(self, folder, late):
        self.ends = {HOME: End(folder, HOME), AWAY: End(folder, AWAY)}
        self.late = late
        self.now = START
        self.to = {HOME: True, AWAY: True}  # the direct tunnel carries packets to this end
        self.via = {HOME: True, AWAY: True}  # this end reaches oracle1
        self.shaken = START - 40
        self.via_shaken = {HOME: START - 40, AWAY: START - 40}
        self.mute = set()  # ends that answer no ping
        self.reached = []  # [seconds since the start, yes or no]

    def works(self):
        home, away = self.ends[HOME], self.ends[AWAY]
        if not (home.on and away.on) or home.round(AWAY) != away.round(HOME):
            return False
        return all(self.via.values()) if home.round(AWAY) else all(self.to.values())

    def turn(self, name):
        other = AWAY if name == HOME else HOME
        end = self.ends[name]
        if end.on:
            end.run(self.now, other, {other: self.shaken, VIA: self.via_shaken[name]}, {other: self.works() and other not in self.mute, VIA: self.via[name]})
            if end.greeted and self.ends[other].on and self.to[other]:
                self.ends[other].received += 32

    def go(self, seconds):
        for _ in range(seconds // 10):
            self.now += 10
            both = all(e.on for e in self.ends.values())
            shook = both and all(self.to.values()) and self.now - self.shaken >= 120
            if shook:
                self.shaken = self.now - 1
            for name, end in self.ends.items():
                # WireGuard's own keepalive is left out: any packet puts it off.
                if shook or (both and self.to[name] and not end.round(AWAY if name == HOME else HOME)):
                    end.received += 148
                if self.via[name] and self.now - self.via_shaken[name] >= 120:
                    self.via_shaken[name] = self.now - 1
            self.turn(HOME)
            if self.late:
                self.now += 5
            self.turn(AWAY)
            if self.late:
                self.now -= 5
            self.reached.append((self.now - START, self.works()))

    def line(self, up, ends=(HOME, AWAY)):
        """No handshake comes with it: a session under two minutes old goes on."""
        for name in ends:
            self.to[name] = up

    def way(self):
        return "".join("round " if e.round(o) else "direct " for e, o in
                       ((self.ends[HOME], AWAY), (self.ends[AWAY], HOME))).strip()  # fmt: skip

    def lost(self, since):
        """How many of the looks after that second found no way."""
        return sum(not ok for at, ok in self.reached if at > since)


def outage(w, check):
    w.go(60)
    check("a working tunnel is left alone", w.way() == "direct direct" and not w.lost(0))
    w.line(False)
    w.go(30)
    check("30 s without an answer change nothing", w.way() == "direct direct")
    w.go(30)
    check("within a minute both go round", w.way() == "round round" and w.works())
    at = w.now - START
    w.go(200)
    check("and stay there while the tunnel is dead", w.way() == "round round" and not w.lost(at))
    w.line(True)
    w.go(STEADY - 20)
    check("not back before it has been steady", w.way() == "round round")
    w.go(50)
    check("then both are back", w.way() == "direct direct" and w.works())
    check("and the return cost one look at most", w.lost(at) <= 1)
    at = w.now - START
    w.go(60)
    check("and they stay", w.way() == "direct direct" and not w.lost(at))


def short(w, check):
    for _ in range(2):
        w.line(False)
        w.go(30)
        w.line(True)
        w.go(60)
    check("two breaks of 30 s move nothing", w.way() == "direct direct" and "going through" not in w.ends[HOME].log + w.ends[AWAY].log)


def one_way(w, check):
    for deaf in (HOME, AWAY):
        w.line(False, (deaf,))
        w.go(70)
        check(f"only {deaf} hears nothing: both go round", w.way() == "round round" and w.works())
        at = w.now - START
        w.go(200)
        check("and stay, though the other end still receives", w.way() == "round round" and not w.lost(at))
        w.line(True, (deaf,))
        w.go(STEADY + 40)
        check("and return", w.way() == "direct direct" and w.works())


def second_break(w, check):
    w.line(False)
    w.go(60)
    at = w.now - START
    for _ in range(2):
        w.line(True)
        w.go(STEADY - 30)
        w.line(False)
        w.go(100)
    check("a tunnel that comes and goes is not used", w.way() == "round round" and not w.lost(at))
    w.line(True)
    w.go(STEADY - 20)
    check("and the time starts again", w.way() == "round round")
    w.go(50)
    check("until it holds", w.way() == "direct direct" and w.works())


def reboot(w, check):
    for name in (HOME, AWAY):
        end = w.ends[name]
        end.on = False
        w.go(80)
        end.restart()
        shutil.rmtree(end.dir / "run")
        (end.dir / "run").mkdir()
        end.on = True
        w.shaken = w.now + 1
        w.go(20)
        check(f"{name} was off: the other end is back at once, not after the steady time", w.way() == "direct direct" and w.works())


def reload_midway(w, check):
    w.line(False)
    w.go(60)
    w.ends[AWAY].restart()
    w.go(60)
    check("wg0 taken again while round: round again within a minute", w.way() == "round round" and w.works())


def far_end_without(w, check):
    (w.ends[AWAY].dir / "wg0.relay").write_text("")
    w.line(False)
    w.go(120)
    check("the far end cannot go round: this one tries", w.way() == "round direct" and not w.works())
    w.shaken = w.now - 70  # a break so short that the session goes on
    w.line(True)
    w.go(60)
    check("and is back with the next handshake", w.way() == "direct direct" and w.works())


def false_alarm(w, check):
    for name, other in ((HOME, AWAY), (AWAY, HOME)):
        w.go(60)
        at = w.now - START
        w.mute = {other}  # only this end gets no answer, and the tunnel works
        w.go(50)
        w.mute = set()
        check(f"{name} alone goes round", w.ends[name].round(other) and not w.ends[other].round(name))
        w.go(30)
        check("and is back before the other follows", w.way() == "direct direct" and w.lost(at) <= 3)
        w.go(400)
        check("and both stay", w.way() == "direct direct" and w.lost(at) <= 3)


def returns_apart(w, check):
    w.line(False)
    w.go(60)
    w.line(True)
    w.go(20)
    at = w.now - START
    (w.ends[AWAY].dir / "run" / HOME).write_text((w.ends[AWAY].dir / "run" / HOME).read_text().replace(str(w.now), "0", 1))
    w.go(STEADY * 4)  # the one counts from later than the other, by a look that was missed
    check("one end is back before the other: half a minute, once", w.way() == "direct direct" and w.lost(at) <= 3)


def oracle_dies(w, check):
    w.line(False)
    w.go(60)
    w.via = {HOME: False, AWAY: False}
    w.go(60)
    w.line(True)
    w.go(20)
    check("oracle1 is gone and the tunnel works: back at once", w.way() == "direct direct" and w.works())
    w.go(180)
    w.line(False)
    w.go(70)
    check("with oracle1 gone nobody goes round", w.way() == "direct direct")


def switched_off(w, check):
    w.line(False)
    w.go(60)
    for end in w.ends.values():
        (end.dir / "wg0.relay").write_text("")
    w.go(10)
    check("the line taken out of the file: back on the next run", w.way() == "direct direct")
    w.go(60)
    check("and not round again", w.way() == "direct direct")


def no_memory(w, check):
    w.line(False)
    w.go(60)
    shutil.rmtree(w.ends[AWAY].dir / "run")
    w.go(10)
    check("nowhere to keep the time: back on its own tunnel, and it says so", not w.ends[AWAY].round(HOME) and w.ends[AWAY].rc != 0)
    w.go(60)
    check("and it does not go round", not w.ends[AWAY].round(HOME))
    w.line(True)
    w.go(20)
    check("and both are direct once the tunnel works", w.way() == "direct direct" and w.works())


def config_waits(w, check):
    (w.ends[AWAY].dir / "written").write_text("200")
    w.line(False)
    w.go(60)
    check("a config not in force yet: this end does not go round", not w.ends[AWAY].round(HOME))


def config_written_while_round(w, check):
    w.line(False)
    w.go(60)
    end = w.ends[AWAY]
    conf = end.dir / "wg0.conf"
    conf.write_text(conf.read_text().replace("192.168.2.0/24", "192.168.2.0/24, 192.168.9.0/24"))
    (end.dir / "written").write_text("200")
    w.line(True)
    w.go(STEADY + 50)
    check("a config written while round: what was moved goes back, not what the file says now", end.holds[HOME] == end.peers[HOME]["allowed_ips"])


def back_between_the_two(w, check):
    w.go(5 * 10)
    for seconds in (40, 50, 60):
        w.line(False)
        w.go(seconds)
        w.line(True)
        w.go(30)
        check(f"a break of {seconds} s: 30 s later both take the same way", w.works())
        w.go(200)
        check("and end up direct", w.way() == "direct direct" and w.works())


def ping_fails(w, check):
    (w.ends[AWAY].dir / "broken-ping").touch()
    w.go(120)
    check("a ping that cannot run is no outage, and it says so", w.way() == "direct direct" and w.works() and w.ends[AWAY].rc != 0)


def no_echo(w, check):
    (w.ends[AWAY].dir / "wg0.relay").write_text("")
    w.mute = {AWAY}
    w.go(600)
    check("a far end that answers no ping and cannot go round: one try, no more", w.ends[HOME].log.count("going through") == 1)
    # It sends no keepalive at every run either, so a handshake must tell.
    check("which costs no more than the time to a handshake", w.lost(0) <= 13 and w.way() == "direct direct")
    w.line(False)
    w.go(200)
    check("a tunnel that is really dead still counts", w.ends[HOME].round(AWAY))


def one_write_fails(w, check):
    w.line(False)
    w.go(60)
    at = w.now - START
    (w.ends[AWAY].dir / "run/.dpi2").mkdir()
    w.go(10)
    check("one failed write while round changes nothing, and it says so", w.way() == "round round" and w.ends[AWAY].rc != 0)
    (w.ends[AWAY].dir / "run/.dpi2").rmdir()
    w.go(60)
    check("and it goes on", not w.lost(at) and w.ends[AWAY].rc == 0)


def started_again_midway(w, check):
    w.line(False)
    w.go(50)
    (w.ends[AWAY].dir / "restarts").write_text("@200")
    w.go(10)
    check("wg0 started again during the run: nothing is set", w.way() == "round direct" and w.ends[AWAY].rc != 0)
    (w.ends[AWAY].dir / "restarts").unlink()
    w.go(10)
    check("the next run does it", w.way() == "round round" and w.works())


def clock_steps(w, check):
    w.go(60)
    w.line(False)
    w.go(10)
    w.now += 40
    w.line(True, (HOME, AWAY))
    w.shaken = w.now - 1
    w.line(False)
    w.go(20)
    check("a clock set 40 s forward is not 40 s without an answer", w.way() == "direct direct")
    w.go(40)
    check("and a real outage still counts", w.way() == "round round")


def cut_off(w, check):
    w.line(False)
    w.go(50)
    end = w.ends[AWAY]
    (end.dir / "cut-off").touch()
    w.go(10)
    (end.dir / "cut-off").unlink()
    conf = end.dir / "wg0.conf"
    conf.write_text(conf.read_text().replace("192.168.2.0/24", "192.168.2.0/24, 192.168.9.0/24"))
    (end.dir / "written").write_text("200")
    check("killed just after the move: it is round", end.round(HOME))
    w.line(True)
    w.go(STEADY + 60)
    check("and it knew what to put back", end.holds[HOME] == end.peers[HOME]["allowed_ips"] and w.works())


TOGETHER = [outage, back_between_the_two, one_way, second_break, reboot, reload_midway, far_end_without, false_alarm, returns_apart, oracle_dies]  # both ends matter
ALONE = [short, switched_off, no_memory, config_waits, config_written_while_round, ping_fails, clock_steps, cut_off, no_echo, one_write_fails, started_again_midway]


def run_case(case, late):
    lines = []
    with tempfile.TemporaryDirectory() as tmp:
        world = World(pathlib.Path(tmp), late)

        def check(name, ok):
            for end in world.ends.values():
                ok = ok and end.reported and "SECRET" not in end.log
            lines.append((ok, f"{case.__name__}{' (5 s apart)' if late else ''}: {name}"))
            if not ok:
                lines.append((ok, f"    at {world.now - START}: {world.way()}\n" + world.ends[HOME].log + world.ends[AWAY].log))

        case(world, check)
    return lines


def main():
    for host, peers in ((HOME, [AWAY]), ("dpi3", [AWAY]), (AWAY, [HOME, "dpi3"]), (VIA, [])):
        rows = [r.split() for r in render("wg0.relay.j2", host).splitlines() if not r.startswith("#")]
        assert rows == [[p, VIA] for p in peers], (host, rows)
    jobs = [(case, False) for case in TOGETHER + ALONE] + [(case, True) for case in TOGETHER]
    bad = 0
    with concurrent.futures.ThreadPoolExecutor(8) as pool:
        for lines in pool.map(lambda job: run_case(*job), jobs):
            for ok, text in lines:
                bad += not ok
                print(f"{'ok  ' if ok else 'FAIL'} {text}")
    return 1 if bad else 0


if __name__ == "__main__":
    sys.exit(main())
