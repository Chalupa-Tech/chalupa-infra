#!/usr/bin/env python3
"""Check offline when files/wg-tunnel-check moves a peer, and what it reports.

Runs the script against a stub `wg` that keeps its peers in a file, with a
wg0.conf rendered from the role's own template and the repo's host_vars.
test_tunnel_netns.sh does the same with real tunnels, on Linux as root.

Run from anywhere: python3 ansible/roles/wireguard_tunnel/tests/test_tunnel_check.py
Needs jinja2 and PyYAML. Exits 1 on any mismatch.
"""
import os
import pathlib
import re
import subprocess
import sys
import tempfile
import time

import jinja2
import yaml

ROLE = pathlib.Path(__file__).resolve().parent.parent
HOST_VARS = ROLE.parent.parent / "inventory/host_vars"
GATEWAYS = {d.name: yaml.safe_load((d / "wireguard.yml").read_text())
            for d in sorted(HOST_VARS.iterdir()) if (d / "wireguard.yml").exists()}
STUB = """#!/bin/bash
case "$1 $3" in
  "show listen-port") [ ! -f "$WG_DIR/down" ] ;;
  "show dump") cat "$WG_DIR/dump"; [ ! -f "$WG_DIR/rewrite" ] || touch -t 203001010000 "$WG_DIR/wg0.conf" ;;
  "set peer") [ "$4" != "$(cat "$WG_DIR/refuse" 2>/dev/null)" ] || exit 1; echo "$4 $6" >>"$WG_DIR/sets" ;;
  *) echo "stub wg: $*" >&2; exit 2 ;;
esac
"""


def render(host):
    env = jinja2.Environment(trim_blocks=True, keep_trailing_newline=True)
    template = env.from_string((ROLE / "templates/wg0.conf.j2").read_text())
    return template.render(**{**GATEWAYS[host], "wg_private_key": "x"})


class Host:
    def __init__(self, tmp, name):
        self.tmp, self.name = pathlib.Path(tmp), name
        self.peers = {p["name"]: p for p in GATEWAYS[name]["wg_peers"]}
        for d in ("state", "metrics", "bin"):
            (self.tmp / d).mkdir()
        (self.tmp / "wg0.conf").write_text(render(name))
        (self.tmp / "bin/wg").write_text(STUB)
        (self.tmp / "bin/hostname").write_text(f"#!/bin/bash\necho {name}\n")
        (self.tmp / "bin/systemctl").write_text(
            '#!/bin/bash\n[ "$*" = "show --timestamp=unix -p ActiveEnterTimestamp --value wg-quick@wg0" ] || exit 2\ncat "$WG_DIR/started"\n')
        (self.tmp / "started").write_text(f"@{int(time.time())}\n")
        # GNU stat on the gateways, BSD stat on a Mac.
        (self.tmp / "bin/stat").write_text(f'#!/bin/bash\n{sys.executable} -c "import os, sys; print(int(os.stat(sys.argv[1]).st_mtime))" "$3"\n')
        for f in ("wg", "hostname", "systemctl", "stat"):
            (self.tmp / "bin" / f).chmod(0o755)

    def run(self, live):
        """live: {peer: (handshake age or None for never, endpoint)}; returns (rc, sets, metrics, output)."""
        now = int(time.time())
        key = {n: p["public_key"] for n, p in self.peers.items()}
        # The interface's line, then a line per peer, as `wg show wg0 dump` prints them.
        (self.tmp / "dump").write_text("SECRET\tpublic\t51821\toff\n" + "".join(
            f"{key[n]}\t(none)\t{e}\t10.100.0.9/32\t{0 if age is None else now - age}\t1\t2\t25\n"
            for n, (age, e) in live.items()))
        (self.tmp / "sets").write_text("")
        done = subprocess.run(
            ["bash", ROLE / "files/wg-tunnel-check", "wg0"], capture_output=True, text=True,
            env={**os.environ, "PATH": f"{self.tmp}/bin:{os.environ['PATH']}", "WG_DIR": str(self.tmp),
                 "WG_CHECK_CONF": str(self.tmp / "wg0.conf"), "WG_CHECK_STATE": str(self.tmp / "state"),
                 "WG_CHECK_METRICS": str(self.tmp / "metrics"), "WG_CHECK_APPLIED": str(self.tmp / "applied")})
        names = {k: n for n, k in key.items()}
        sets = {names[k]: e for k, e in (line.split() for line in (self.tmp / "sets").read_text().splitlines())}
        prom = self.tmp / "metrics/wireguard.prom"
        metrics = {}
        if prom.exists():
            for line in prom.read_text().splitlines():
                m = re.fullmatch(r'(\w+)\{gateway="([^"]+)"(?:,peer="([^"]+)")?\} (\d+)', line)
                if m:
                    assert m[2] == self.name, line
                    metrics[m[1], m[3]] = int(m[4])
                else:
                    assert line.startswith("# "), f"not a metric: {line}"
        assert "SECRET" not in done.stdout + done.stderr + (prom.read_text() if prom.exists() else "")
        return done.returncode, sets, metrics, done.stdout + done.stderr


def main():
    bad = 0

    def check(name, ok, detail=""):
        nonlocal bad
        bad += not ok
        print(f"{'ok  ' if ok else 'FAIL'} {name}" + ("" if ok else f": {detail}"))

    as_conf, moved, repair = ("wireguard_peer_endpoint_as_configured", "wireguard_peer_last_handshake_timestamp_seconds",
                              "wireguard_peer_last_repair_timestamp_seconds")
    run = "wireguard_check_last_run_timestamp_seconds"
    for name, facts in GATEWAYS.items():
        want = {p["name"]: p.get("endpoint") for p in facts["wg_peers"]}
        healthy = {n: (40, e or "71.211.153.88:51821") for n, e in want.items()}
        with tempfile.TemporaryDirectory() as tmp:
            host = Host(tmp, name)
            rc, sets, metrics, out = host.run(healthy)
            check(f"{name}: healthy tunnels are left alone", (rc, sets) == (0, {}), out)
            check(f"{name}: every peer is reported", {p for m, p in metrics if m == moved} == set(want), metrics)
            check(f"{name}: only dialled peers have an endpoint to compare",
                  {p: v for (m, p), v in metrics.items() if m == as_conf} == {n: 1 for n, e in want.items() if e}, metrics)
            check(f"{name}: no repair yet", all(v == 0 for (m, _), v in metrics.items() if m == repair), metrics)

            wrong = {n: "203.0.113.7:2451" for n in want}
            rc, sets, metrics, out = host.run({n: (170, e) for n, e in wrong.items()})
            check(f"{name}: a working tunnel elsewhere is left there, and reported",
                  (rc, sets) == (0, {}) and all(v == 0 for (m, _), v in metrics.items() if m == as_conf), (sets, metrics))

            for label, age in (("dead", 200), ("never up", None)):
                rc, sets, metrics, out = host.run({n: (age, e) for n, e in wrong.items()})
                check(f"{name}: a {label} tunnel goes back, one without an endpoint does not",
                      (rc, sets) == (0, {n: e for n, e in want.items() if e}), (rc, sets, out))
                check(f"{name}: and says so ({label})",
                      all(metrics[repair, n] > time.time() - 30 and f"<4>{n}: " in out for n, e in want.items() if e), out)

            rc, sets, metrics, out = host.run({n: (900, e or "71.211.153.88:51821") for n, e in want.items()})
            check(f"{name}: dead at the right endpoint is not touched again, the repair is remembered",
                  (rc, sets) == (0, {}) and all(metrics[repair, n] > 0 for n, e in want.items() if e), (sets, metrics))

            before = host.tmp / "metrics/wireguard.prom"
            stamp = before.read_text()
            (host.tmp / "down").touch()
            rc, sets, _, out = host.run(healthy)
            check(f"{name}: with wg0 down it fails, starts nothing and leaves the old metrics to age",
                  rc != 0 and not sets and before.read_text() == stamp, (rc, sets, out))
            (host.tmp / "down").unlink()
            gone, *others = want
            rc, sets, metrics, out = host.run({n: (200, wrong[n]) for n in others})
            check(f"{name}: a peer missing from wg0 is an error, and the others are still repaired",
                  rc != 0 and f"{gone} is in" in out and sets == {n: want[n] for n in others if want[n]}, (rc, sets, out))
            check(f"{name}: and still reported, the missing one as never seen",
                  metrics[moved, gone] == 0 and all(time.time() - metrics[moved, n] < 230 for n in others)
                  and time.time() - metrics[run, None] < 30, metrics)

            dialled = [n for n, e in want.items() if e]
            (host.tmp / "refuse").write_text(host.peers[dialled[0]]["public_key"])
            rc, sets, metrics, out = host.run({n: (200, e) for n, e in wrong.items()})
            check(f"{name}: one endpoint that cannot be set does not stop the others",
                  rc != 0 and sets == {n: want[n] for n in dialled[1:]} and metrics[as_conf, dialled[0]] == 0, (rc, sets, out))
            (host.tmp / "refuse").unlink()

            for started in (f"@{int(time.time()) - 3600}", ""):
                (host.tmp / "started").write_text(started)
                rc, sets, metrics, out = host.run({n: (200, e) for n, e in wrong.items()})
                check(f"{name}: a config newer than the running wg0 is not applied (started '{started[:1]}')",
                      (rc, sets) == (0, {}) and "is newer than" in out and (moved, gone) in metrics, (rc, sets, out))
            stamped = (host.tmp / "wg0.conf").stat().st_mtime
            (host.tmp / "applied").touch()
            os.utime(host.tmp / "applied", (stamped - 60, stamped - 60))  # an earlier config was reloaded
            rc, sets, metrics, out = host.run({n: (200, e) for n, e in wrong.items()})
            check(f"{name}: nor one written since the last reload", (rc, sets) == (0, {}) and "is newer than" in out, (rc, sets, out))
            os.utime(host.tmp / "applied", (stamped, stamped))  # by the role, after a reload that worked
            rc, sets, metrics, out = host.run({n: (200, e) for n, e in wrong.items()})
            check(f"{name}: and is after a reload", (rc, sets) == (0, {n: e for n, e in want.items() if e}), (rc, sets, out))
            (host.tmp / "rewrite").touch()
            rc, sets, metrics, out = host.run({n: (200, e) for n, e in wrong.items()})
            check(f"{name}: a config written while the check runs stops it", (rc, sets) == (0, {}), (rc, sets, out))
            (host.tmp / "rewrite").unlink()
            os.utime(host.tmp / "wg0.conf", (stamped, stamped))
            (host.tmp / "applied").unlink()
            (host.tmp / "started").write_text(f"@{int(time.time())}")
            check(f"{name}: no temporary file is left", [p.name for p in (host.tmp / "metrics").iterdir()] == ["wireguard.prom"])
            for d in ("state", "metrics"):
                (host.tmp / d).rename(host.tmp / f"{d}.gone")
            rc, sets, _, out = host.run({n: (200, e) for n, e in wrong.items()})
            check(f"{name}: with nowhere to write it still repairs, and fails",
                  rc != 0 and sets == {n: e for n, e in want.items() if e}, (rc, sets, out))
    return 1 if bad else 0


if __name__ == "__main__":
    sys.exit(main())
