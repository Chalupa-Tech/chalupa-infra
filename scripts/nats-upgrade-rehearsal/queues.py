#!/usr/bin/env python3
"""The work queues during a move between NATS 2.12 and 2.14 (platform phase 180).

An acknowledged message of a work queue is deleted when one member proposes it: up
to 2.12 the consumer's leader, from 2.14 the stream's. With the stream led by a
2.12 member and the consumer by a 2.14 one nobody does, and handled messages stay.

  check          (default, read-only) each queue's leaders and copies, and that every
                 other stream and its consumers are on three members. Exits 1 when
                 a copy holds more than its consumer has still to handle, the
                 copies differ, a stream or consumer is missing (streams.json has
                 the list) or has no leader with two current followers, or a queue
                 is in use, or the metadata group or a member's /healthz is not
                 well; and 2, as steer does, when it could not read them.
                 --without nats-N leaves out a member that is down: whether the
                 other two carry everything between them, so that it may restart.
  steer nats-N   makes nats-N, a member on 2.14, lead every work queue's stream, so
                 that none are left. After each member's move, up and on the way back.
  before nats-N --image T   (read-only) whether nats-N may be restarted now: the
                 other two are ready and carry everything between them, and its
                 pod would come back on server image tag T.
  after nats-N --image T    (read-only) whether that restart is done: its pod is
                 ready, from the newest template, on T, and check finds nothing.
                 Both print handled messages that are left and queues in use, and
                 let them pass: the members are current all the same. They look for
                 a quiet moment first, to compare the copies.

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
HANDLED = "handled messages not deleted on "
BUSY = "in use: its counts change, run this again when it is quiet"


METADATA = "JetStream metadata"
members = [0, 1, 2]  # those that are read; --without leaves one out


class Failed(Exception):
    pass


def run(args, n, command, stdin=None):
    cmd = shlex.split(args.exec.format(n=n)) + command
    return subprocess.run(cmd, input=stdin, capture_output=True, text=True, timeout=30, check=True).stdout


def expected():
    """{stream: (is it a work queue, its durables)}, from the definitions the rehearsal uses."""
    with open(os.path.join(os.path.dirname(os.path.abspath(__file__)), "streams.json")) as f:
        return {
            d["config"]["name"]: (
                d["config"]["retention"] == "workqueue",
                {c["durable_name"] for c in d.get("consumers") or []},
            )
            for d in json.load(f)
        }


def read(args):
    """{stream: {queue: is it a work queue, copies: {member: state}, led: group, consumers: {name: {led: group, left}}}}.
    A group is {views: who leads, by each member, behind: what its leader says of
    the other two}. left is how many messages the consumer has still to handle, as
    its leader counts them."""

    def empty(queue=False):
        return {
            "queue": queue,
            "copies": {},
            "led": {"views": {}, "behind": "has no leader that answers"},
            "consumers": {},
        }

    def look(group, n, cluster):
        leader = cluster.get("leader") or "nobody"
        if n in members:
            group["views"][f"nats-{n}"] = leader
        if leader == f"nats-{n}":
            current = sum(
                bool(r.get("current")) and not r.get("lag")
                for r in cluster.get("replicas") or []
                if r["name"] in [f"nats-{m}" for m in members]
            )
            need = len([m for m in members if m != n])
            group["behind"] = None if current == need else f"has {current} of {need} followers current"
        return leader == f"nats-{n}"

    queues = {METADATA: empty()}
    queues[METADATA]["unhealthy"] = []
    for name, (queue, durables) in expected().items():
        queues[name] = empty(queue)
        for c in durables:
            queues[name]["consumers"][c] = {"led": empty()["led"], "left": None}
    for n in range(3):
        url = "http://127.0.0.1:8222"
        both = f"wget -qO- '{url}/jsz?accounts=true&streams=true&consumers=true&config=true' && (wget -qO- {url}/healthz || true)"
        try:
            text = run(args, n, ["sh", "-c", both])
        except (subprocess.CalledProcessError, subprocess.TimeoutExpired):
            if n in members:
                raise
            continue  # it is down; were it up, what it leads would count
        out, end = json.JSONDecoder().raw_decode(text)
        look(queues[METADATA]["led"], n, out.get("meta_cluster") or {})
        if n in members and '"ok"' not in text[end:]:
            queues[METADATA]["unhealthy"].append(f"nats-{n}")
        for account in out.get("account_details") or []:  # none when JetStream is off
            for s in account.get("stream_detail", []):
                q = queues.setdefault(s["name"], empty(s["config"]["retention"] == "workqueue"))
                if n in members:
                    q["copies"][f"nats-{n}"] = tuple(s["state"][k] for k in ("messages", "first_seq", "last_seq"))
                look(q["led"], n, s["cluster"])
                for c in s.get("consumer_detail", []):
                    have = q["consumers"].setdefault(c["name"], {"led": empty()["led"], "left": None})
                    if look(have["led"], n, c["cluster"]):
                        have["left"] = c["num_pending"] + c["num_ack_pending"]
    if not any(q["copies"] for q in queues.values()):
        raise Failed("no stream found: is this the right cluster?")
    return queues


def leader(group):
    return " or ".join(sorted(set(group["views"].values()))) or "nobody"


def group_problem(group):
    if len(group["views"]) != len(members):
        return f"is on {len(group['views'])} members"
    if len(set(group["views"].values())) != 1:
        return "has no leader the members agree on"
    return group["behind"]


def empty_everywhere(q):
    """Then nothing is left behind, however busy the queue is."""
    return not any(messages for messages, _, _ in q["copies"].values())


def unsafe(q):
    """What is wrong with who holds it: a restart waits for that."""
    if q.get("unhealthy"):
        return f"/healthz fails on {', '.join(q['unhealthy'])}: its log says why"
    if p := group_problem(q["led"]):
        return f"its group {p}"
    for c, have in q["consumers"].items():
        if p := group_problem(have["led"]):
            return f"consumer {c} {p}"
    return None


def odd(q):
    """What is wrong with what a queue's copies hold, in a reading that stands."""
    if not q["queue"]:
        return None
    if empty_everywhere(q) and not any(c["left"] for c in q["consumers"].values()):
        return None
    if len({last for _, _, last in q["copies"].values()}) != 1:
        return "the copies end at different messages"
    if len(q["consumers"]) > 1:
        return "several consumers: look by hand"
    if q["consumers"]:
        # Floors would not do: behind one message in hand, later ones may be
        # acknowledged and still be there.
        left = next(iter(q["consumers"].values()))["left"]
        short = [m for m, (messages, _, _) in q["copies"].items() if messages < left]
        if short:
            return f"messages still to handle are missing on {', '.join(sorted(short))}"
        held = [m for m, (messages, _, _) in q["copies"].items() if messages > left]
        if held:
            return HANDLED + ", ".join(sorted(held))
    if len(set(q["copies"].values())) != 1:
        return "the copies differ"
    return None


def check(args, tries=6, passing=()):
    """passing: what the caller lets pass, so that it is not waited for."""
    # Counts are read one after another, so unless every copy is empty they mean
    # something only when two readings in a row are the same.
    queues = read(args)
    for _ in range(tries):
        before, queues = queues, (time.sleep(1), read(args))[1]
        bad = {}
        for name, q in queues.items():
            changes = q["queue"] and q != before.get(name)
            if p := unsafe(q) or (odd(q) if not changes else None if empty_everywhere(q) else BUSY):
                bad[name] = p
        if all(p.startswith(tuple(passing)) for p in bad.values()):
            break
    others = [q for name, q in queues.items() if not q["queue"] and name not in bad and name != METADATA]
    print(
        f"ok   {len(others)} streams that are no queues, with {sum(len(q['consumers']) for q in others)} consumers: each is current on {len(members)} members"
    )
    if METADATA not in bad:
        print(f"ok   {METADATA}: led by {leader(queues[METADATA]['led'])}; /healthz is ok on all {len(members)}")
    for name, q in sorted(queues.items()):
        if not q["queue"] and name not in bad:
            continue
        copies = ", ".join(f"{m} {c[0]}" for m, c in sorted(q["copies"].items()))
        consumers = ", ".join(
            f"{c} led by {leader(have['led'])}, {have['left']} to handle" for c, have in sorted(q["consumers"].items())
        )
        print(
            f"{'BAD ' if name in bad else 'ok  '} {name}: led by {leader(q['led'])}; {consumers or 'no consumer'}; messages: {copies}"
            + (f"; {bad[name]}" if name in bad else "")
        )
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
        todo = [
            name
            for name, q in read(args).items()
            if q["queue"] and (leader(q["led"]) != want or group_problem(q["led"]))
        ]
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


def kubernetes(kind, name):
    out = subprocess.run(
        ["kubectl", "-n", "nats", "get", kind, name, "-o", "json"],
        capture_output=True,
        text=True,
        timeout=30,
        check=True,
    ).stdout
    return json.loads(out)


def tag(pod_spec):
    return next(c["image"] for c in pod_spec["containers"] if c["name"] == "nats").rpartition(":")[2]


def pod_problems(pod):
    name, out = pod["metadata"]["name"], []
    if pod["metadata"].get("deletionTimestamp"):
        out.append(f"{name} is stopping")
    if not any(c["type"] == "Ready" and c["status"] == "True" for c in pod["status"].get("conditions") or []):
        out.append(f"{name} is not ready")
    return out


def restart_problems(args):
    """What is wrong in Kubernetes with restarting args.member, or with the
    restart that was made."""
    sts = kubernetes("statefulset", "nats")
    spec, status = sts["spec"], sts["status"]
    wrong = []
    if sts["metadata"]["generation"] != status.get("observedGeneration"):
        wrong.append("the cluster has not acted on the newest change of the StatefulSet yet")
    if tag(spec["template"]["spec"]) != args.image:
        wrong.append(
            f"the StatefulSet's template has {tag(spec['template']['spec'])}, not {args.image}: is the change merged and applied?"
        )
    if args.what == "before":
        strategy = spec["updateStrategy"]
        partition = (strategy.get("rollingUpdate") or {}).get("partition", 0)
        if strategy["type"] != "OnDelete" and int(args.member.removeprefix("nats-")) < partition:
            wrong.append(f"partition {partition}: {args.member} would come back from the old template")
        for n in range(3):
            if f"nats-{n}" != args.member:
                wrong += pod_problems(kubernetes("pod", f"nats-{n}"))
        print("new pods run", ", ".join(c["image"] for c in spec["template"]["spec"]["containers"]))
        return wrong
    pod = kubernetes("pod", args.member)
    wrong += pod_problems(pod)
    if pod["metadata"]["labels"].get("controller-revision-hash") != status.get("updateRevision"):
        wrong.append(f"{args.member} is not from the newest template")
    if tag(pod["spec"]) != args.image:
        wrong.append(f"{args.member} runs {tag(pod['spec'])}, not {args.image}")
    return wrong


def restart(args):
    wrong = restart_problems(args)
    if args.what == "before":
        members.remove(int(args.member.removeprefix("nats-")))
    # A member that is not back cannot answer: say that alone.
    if args.what == "before" or not wrong:
        wrong += [
            f"{name}: {why}"
            for name, why in check(args, passing=(HANDLED,))[1].items()
            if not why.startswith((HANDLED, BUSY))
        ]
    for w in wrong:
        print(f"NO   {w}")
    if wrong:
        sys.exit(1)
    print(
        f"YES  {args.member} may be restarted now, and comes back on {args.image}"
        if args.what == "before"
        else f"YES  {args.member} is back on {args.image}, and every stream, consumer and the metadata is on three members"
    )


def main():
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    p.add_argument("what", nargs="?", default="check", choices=["check", "steer", "before", "after"])
    p.add_argument("member", nargs="?", choices=["nats-0", "nats-1", "nats-2"])
    p.add_argument("--exec", default=KUBECTL)
    p.add_argument("--without", choices=["nats-0", "nats-1", "nats-2"])
    p.add_argument("--image", metavar="TAG")
    args = p.parse_args()
    args.via = None
    if (args.what != "check") != bool(args.member):
        p.error("check takes no member, and the others one")
    if (args.what in ("before", "after")) != bool(args.image):
        p.error("before and after take --image, and the others do not")
    if args.without:
        if args.what != "check":
            p.error("--without is for check")
        members.remove(int(args.without.removeprefix("nats-")))
    if args.what == "steer":
        steer(args)
        return
    if args.what != "check":
        restart(args)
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
