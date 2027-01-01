#!/usr/bin/env python3
"""The work queues during a move between NATS 2.12 and 2.14 (platform phase 180).

An acknowledged message of a work queue is deleted when one member proposes it: up
to 2.12 the consumer's leader, from 2.14 the stream's. With the stream led by a
2.12 member and the consumer by a 2.14 one nobody does, and handled messages stay.

  check          (default, read-only) each queue's leaders and copies. Exits 1 when
                 a copy holds more than its consumer has still to handle, the
                 copies differ, or a queue or consumer is missing (streams.json has
                 the list), and 2, as steer does, when it could not read them. A
                 queue in use can look uneven: then run it again.
  steer nats-N   makes nats-N, a member on 2.14, lead every work queue's stream, so
                 that none are left. After each member's move, up and on the way back.

--exec is how to run a command in member {n}; the rehearsal (run.sh) gives docker.
Once NATS requires a login (data-boundaries phase 3c) steer needs one.
"""
import argparse
import json
import os
import shlex
import subprocess
import sys
import time

KUBECTL = "kubectl -n nats exec -i nats-{n} -c nats --"


class Failed(Exception):
    pass


def run(args, n, command, stdin=None):
    cmd = shlex.split(args.exec.format(n=n)) + command
    return subprocess.run(cmd, input=stdin, capture_output=True, text=True, timeout=30, check=True).stdout


def expected():
    """{queue: its durables}, from the definitions the rehearsal uses."""
    with open(os.path.join(os.path.dirname(os.path.abspath(__file__)), "streams.json")) as f:
        return {d["config"]["name"]: {c["durable_name"] for c in d.get("consumers") or []}
                for d in json.load(f) if d["config"]["retention"] == "workqueue"}


def read(args):
    """{queue: {copies: {member: state}, leaders: who leads, by any member's view,
    consumers: {name: {leaders, left}}}}. left is how many messages the consumer
    has still to handle, as its leader counts them."""
    queues = {name: {"copies": {}, "leaders": set(), "consumers": {c: {"leaders": set(), "left": None} for c in durables}}
              for name, durables in expected().items()}
    for n in range(3):
        out = json.loads(run(args, n, ["wget", "-qO-", "http://127.0.0.1:8222/jsz?accounts=true&streams=true&consumers=true&config=true"]))
        for account in out["account_details"]:
            for s in account.get("stream_detail", []):
                if s["config"]["retention"] != "workqueue":
                    continue
                q = queues.setdefault(s["name"], {"copies": {}, "leaders": set(), "consumers": {}})
                q["copies"][f"nats-{n}"] = tuple(s["state"][k] for k in ("messages", "first_seq", "last_seq"))
                q["leaders"].add(s["cluster"].get("leader") or "nobody")
                for c in s.get("consumer_detail", []):
                    have = q["consumers"].setdefault(c["name"], {"leaders": set(), "left": None})
                    leader = c["cluster"].get("leader") or "nobody"
                    have["leaders"].add(leader)
                    if leader == f"nats-{n}":
                        have["left"] = c["num_pending"] + c["num_ack_pending"]
    if not any(q["copies"] for q in queues.values()):
        raise Failed("no work queue found: is this the right cluster?")
    return queues


def problem(q):
    if len(q["copies"]) != 3:
        return f"{len(q['copies'])} copies"
    for c, have in q["consumers"].items():
        if have["left"] is None or len(have["leaders"]) != 1:
            return f"consumer {c} is missing, or has no leader the members agree on"
    if len(q["leaders"]) != 1 or "nobody" in q["leaders"]:
        return "the members do not agree on a leader"
    if len({last for _, _, last in q["copies"].values()}) != 1:
        return "the copies end at different messages: one is behind, or the queue is busy (then run this again)"
    if len(q["consumers"]) > 1:
        return "several consumers: look by hand"
    if q["consumers"]:
        # Floors would not do: behind one message in hand, later ones may be
        # acknowledged and still be there.
        left = next(iter(q["consumers"].values()))["left"]
        held = [m for m, (messages, _, _) in q["copies"].items() if messages > left]
        if held:
            return f"handled messages not deleted on {', '.join(sorted(held))}"
    if len(set(q["copies"].values())) != 1:
        return "the copies differ"
    return None


def check(args, tries=5):
    for left in reversed(range(tries)):  # members are read one after another, so a busy queue can look uneven
        queues = read(args)
        bad = {name: p for name, q in queues.items() if (p := problem(q))}
        if not bad or not left:
            break
        time.sleep(2)
    for name, q in sorted(queues.items()):
        copies = ", ".join(f"{m} {c[0]}" for m, c in sorted(q["copies"].items()))
        consumers = ", ".join(f"{c} led by {' or '.join(sorted(have['leaders']))}, {have['left']} to handle"
                              for c, have in sorted(q["consumers"].items()))
        print(f"{'BAD ' if name in bad else 'ok  '} {name}: led by {' or '.join(sorted(q['leaders'])) or 'nobody'}; {consumers or 'no consumer'}; messages: {copies}"
              + (f"; {bad[name]}" if name in bad else ""))
    return queues, bad


def request(args, subject, body):
    text = json.dumps(body)
    lines = ['CONNECT {"verbose":false}', "SUB _INBOX.queues 1", f"PUB {subject} _INBOX.queues {len(text)}", text]
    # Keeps nc's input open until the reply has had time to come.
    script = "{ printf '%s\\r\\n' " + " ".join(shlex.quote(x) for x in lines) + "; sleep 2; } | nc 127.0.0.1 4222"
    out = run(args, 0 if args.via is None else args.via, ["sh", "-c", script])
    replies = [x for x in out.splitlines() if x.startswith("{")]
    if not replies:
        raise Failed(f"{subject}: no reply")
    return json.loads(replies[-1])


def steer(args):
    want = args.member
    args.via = int(want.removeprefix("nats-"))
    version = json.loads(run(args, args.via, ["wget", "-qO-", "http://127.0.0.1:8222/varz"]))["version"]
    if tuple(int(x) for x in version.split(".")[:2]) < (2, 14):
        raise Failed(f"{want} runs {version}: a stream led by it is what leaves messages behind")
    for left in reversed(range(11)):
        todo = [name for name, q in read(args).items() if q["leaders"] != {want}]
        if not todo:
            print(f"{want} ({version}) leads every work queue")
            return
        if not left:
            raise Failed(f"{want} does not lead: {', '.join(todo)}")
        for name in todo:
            reply = request(args, f"$JS.API.STREAM.LEADER.STEPDOWN.{name}", {"placement": {"preferred": want}})
            if "error" in reply:
                print(f"{name}: {reply['error'].get('description')}")
        time.sleep(1)


def main():
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    p.add_argument("what", nargs="?", default="check", choices=["check", "steer"])
    p.add_argument("member", nargs="?", choices=["nats-0", "nats-1", "nats-2"])
    p.add_argument("--exec", default=KUBECTL)
    args = p.parse_args()
    args.via = None
    if (args.what == "steer") != bool(args.member):
        p.error("steer takes a member, and check takes none")
    if args.what == "steer":
        steer(args)
        return
    if check(args)[1]:
        sys.exit(1)


if __name__ == "__main__":
    try:
        main()
    except subprocess.CalledProcessError as e:
        print(f"{e}: {e.stderr}", file=sys.stderr)
        sys.exit(2)
    except (Failed, subprocess.TimeoutExpired, OSError, ValueError, KeyError) as e:
        print(f"{type(e).__name__}: {e}", file=sys.stderr)
        sys.exit(2)
