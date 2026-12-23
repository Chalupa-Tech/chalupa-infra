#!/usr/bin/env bash
# The encrypted backup of the Sharadar files (platform phase 98b): renders the sharadar jobs chart,
# takes the two scripts out of its ConfigMap, and runs them against a local directory in place of
# MinIO, with made-up files. The check runs with a stand-in for py-ranking-rig's `common`, whose rule
# it calls; SHARADAR_CHECKS=<py-ranking-rig>/scripts/sharadar_checks runs it with the real one.
# Needs helm, python3 with PyYAML, and rclone (on PATH, or RCLONE_IMAGE=1 to take the chart's own
# version out of its image with docker). No cluster.
set -euo pipefail

root="$(cd "$(dirname "$0")/../.." && pwd)"
work="$(mktemp -d "${TMPDIR:-/tmp}/sharadar-backup.XXXXXX")"
trap 'rm -rf "$work"' EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }

helm template j "$root/k8s/apps/sharadar/jobs" >"$work/render.yaml"
WORK="$work" python3 -I - <<'PY'
import os, yaml
work = os.environ["WORK"]
docs = [d for d in yaml.safe_load_all(open(f"{work}/render.yaml")) if d]
by = {(d["kind"], d["metadata"]["name"]): d for d in docs}
for name, text in by["ConfigMap", "sharadar-backup"]["data"].items():
    open(f"{work}/{name}", "w").write(text)
backup, restore = by["CronJob", "backup"]["spec"], by["CronJob", "restore-check"]["spec"]
assert backup["suspend"] is False and restore["suspend"] is True
pod = lambda c: c["jobTemplate"]["spec"]["template"]["spec"]
vols = lambda c: {v["name"]: v for v in pod(c)["volumes"]}
# The backup reads the pulls and cannot write them; the restore never sees them.
assert vols(backup)["data"]["persistentVolumeClaim"]["claimName"] == "sharadar-data"
assert [m["readOnly"] for c in pod(backup)["initContainers"] + pod(backup)["containers"] for m in c["volumeMounts"] if m["name"] == "data"] == [True, True]
order = lambda c: [x["name"] for x in pod(c)["initContainers"] + pod(c)["containers"]]
assert order(backup) == ["check", "rclone"] and order(restore) == ["rclone", "check"], "check before a copy, and after a fetch"
assert vols(restore)["data"]["ephemeral"]["volumeClaimTemplate"]["spec"]["storageClassName"] == "longhorn"
assert "sharadar-data" not in str(restore)
open(f"{work}/image", "w").write(pod(backup)["containers"][0]["image"])
PY

# The licensed files stay on our own servers, and their MinIO user cannot delete.
ROOT="$root" python3 -I - <<'PY'
import os, yaml
root = os.environ["ROOT"]
load = lambda p: yaml.safe_load(open(os.path.join(root, p)))
bucket = load("k8s/apps/sharadar/jobs/values.yaml")["backup"]["bucket"]
assert bucket not in [b["name"] for b in load("k8s/platform/openbao/values.yaml")["offsiteCopy"]["buckets"]], "the licensed files must not go off-site"
minio = load("ansible/roles/minio_server/defaults/main.yml")
assert {"name": bucket, "expire_days": 0} in minio["minio_server_buckets"], "the bucket, with no expiry"
touching = [u for u in minio["minio_server_scoped_users"] if any(bucket in r for s in u["statements"] for r in s["Resource"])]
assert [u["policy"] for u in touching] == ["sharadar-backup-put"], touching
assert not [a for s in touching[0]["statements"] for a in s["Action"] if "Delete" in a or "*" in a], "the backup's user must not delete"
PY

if [ "${RCLONE_IMAGE:-}" = 1 ]; then
  id="$(docker create "$(cat "$work/image")")"
  mkdir "$work/bin"
  docker cp "$id:/usr/local/bin/rclone" "$work/bin/rclone"
  docker rm "$id" >/dev/null
  PATH="$work/bin:$PATH"
fi
command -v rclone >/dev/null || fail "rclone not found; set RCLONE_IMAGE=1 to use docker"

mkdir "$work/creds" "$work/store" "$work/checks"
printf 'user' >"$work/creds/access_key"
printf 'secret' >"$work/creds/secret_key"
printf 'made-up password' >"$work/creds/crypt_password"
printf 'made-up salt' >"$work/creds/crypt_salt"
export CREDS_DIR="$work/creds" BACKUP_STORE="$work/store" RCLONE_CONFIG="$work/none.conf"
run() { sh "$work/backup.sh" "$@" >"$work/out" 2>&1; }
expect_fail() { # text, then the command
  local text=$1; shift
  if "$@"; then cat "$work/out"; fail "passed, but should say: $text"; fi
  grep -qF -- "$text" "$work/out" || { cat "$work/out"; fail "did not say: $text"; }
}

cat >"$work/checks/common.py" <<'PY'
import hashlib, json, os, pathlib
def data_dir(): return pathlib.Path(os.environ["SHARADAR_DATA_DIR"])
def read_manifest(p):
    try: return json.loads((data_dir() / "pulls" / p / "manifest.json").read_text())
    except ValueError: return None
def recorded_tables(p): return set(read_manifest(p)["tables"])
def complete_problem(p):
    m = read_manifest(p)
    if not m or m.get("complete") is not True: return f"{p} has no complete manifest naming it"
    for t, v in m["tables"].items():
        f = data_dir() / "pulls" / p / f"{t}.zip"
        if not f.is_file() or hashlib.sha256(f.read_bytes()).hexdigest() != v["sha256"]:
            return f"{p}'s {t} file is not the one its manifest records"
PY
checks="${SHARADAR_CHECKS:-$work/checks}"
SRC="$work/src" python3 -I - <<'PY'
import hashlib, json, os, pathlib
src = pathlib.Path(os.environ["SRC"])
sha = lambda b: hashlib.sha256(b).hexdigest()
def pull(name, complete=True):
    d = src / "pulls" / name; d.mkdir(parents=True)
    tables = {}
    for t in ("tickers", "stocks"):
        body = f"PLAIN ROWS of {name} {t}\n".encode() * 5000
        (d / f"{t}.zip").write_bytes(body); tables[t] = {"sha256": sha(body), "bytes": len(body)}
    (d / "manifest.json").write_text(json.dumps({"pull": name, "complete": complete, "requested_tables": sorted(tables),
                                                 "finished_utc": "2026-12-15T01:02:03Z", "tables": tables}, indent=1))
pull("p1"); pull("x1"); pull("p3", complete=False)
# What a load leaves (py-ranking-rig load.py): a diff, the index that names it, and a killed run's leftovers.
body = b"PLAIN DIFF\n" * 100
d = src / "diffs" / "x1"; d.mkdir(parents=True)
(d / f"stocks.{sha(body)}.gz").write_bytes(body)
index = json.dumps({"pull": "x1", "tables": {"stocks": {"diff_sha256": sha(body)}, "tickers": {"diff_sha256": None}}})
(d / f"index.{sha(b'history')}.json").write_text(index)
(d / "stocks.0011.writing").write_bytes(b"half")
(d / f"index.{sha(b'later')}.json.pending").write_bytes(b"half")
PY
check() { # directory, then the pulls to expect
  local dir=$1; shift
  SHARADAR_CHECKS="$checks" SHARADAR_DATA_DIR="$dir" python3 "$work/check_files.py" "$@" >"$work/out" 2>&1
}
src="$work/src"; back="$work/back"

mkdir "$work/empty"
expect_fail "no finished pull" run backup "$work/empty"
check "$src" p1 x1 || { cat "$work/out"; fail "the check of good files"; }
grep -q "pull p3: not finished, so not backed up" "$work/out" || fail "the check did not name the unfinished pull"
expect_fail "pull p2: not there" check "$src" p1 x1 p2
expect_fail "pull p3: not finished" check "$src" p3
expect_fail "FILES CHECK FAILED" check "$src"

run backup "$src" || { cat "$work/out"; fail "the first backup"; }
grep -q "skipped: pull p3 is not finished" "$work/out" || fail "an unfinished pull was not named"
run backup "$src" || { cat "$work/out"; fail "a second backup of the same files"; }
[ "$(find "$work/store" -type f | wc -l | tr -d ' ')" = 8 ] || fail "expected 8 stored objects: two pulls of 3 files, a diff, an index"
if grep -rlaE 'PLAIN|manifest' "$work/store"; then fail "readable text in the store"; fi
if find "$work/store" | grep -E 'pulls|tickers|manifest'; then fail "a readable name in the store"; fi

run restore "$back" || { cat "$work/out"; fail "the restore"; }
grep -q "8 stored objects read" "$work/out" || fail "the restore did not read every object"
diff -r "$src/pulls/p1" "$back/pulls/p1" && diff -r "$src/pulls/x1" "$back/pulls/x1" || fail "a restored pull differs"
check "$back" p1 x1 || { cat "$work/out"; fail "the check of the restored files"; }

# Damage that keeps a file's size and date, which rclone cannot see: the check does, on a pull and
# on a diff; and a restore over the damage puts the file back.
rot() {
  python3 -I - "$1" <<'PY'
import os, sys
p = sys.argv[1]; st = os.stat(p)
with open(p, "r+b") as f: f.write(b"rot")
os.utime(p, ns=(st.st_atime_ns, st.st_mtime_ns))
PY
}
rot "$back/pulls/p1/tickers.zip"
expect_fail "tickers file is not the one its manifest records" check "$back" p1 x1
diff_file="$(find "$back/diffs" -name 'stocks.*.gz')"
rot "$diff_file"
expect_fail "does not match its name" check "$back" p1 x1
run restore "$back" && check "$back" p1 x1 || { cat "$work/out"; fail "a restore over damaged files"; }
rm "$diff_file"
expect_fail "names 1 diffs that are not there" check "$back" p1 x1

# A file that changed after its backup: refused, and the backup keeps the good one.
cp -p "$src/pulls/p1/stocks.zip" "$work/good"
printf 'damage' >>"$src/pulls/p1/stocks.zip"
expect_fail "pulls/p1: rclone's ERROR lines above say why" run backup "$src"
rm -rf "$back"; run restore "$back"
cmp "$work/good" "$back/pulls/p1/stocks.zip" || fail "the damaged file replaced the backup"
cp -p "$work/good" "$src/pulls/p1/stocks.zip"

# What is lost from the volume and still in the backup: one table, a pull, a diff, every diff.
lost() { # path, what the backup must say
  mv "$1" "$work/lost"
  expect_fail "$2" run backup "$src"
  mv "$work/lost" "$1"
}
lost "$src/pulls/p1/stocks.zip" "pulls/p1: the volume and the backup do not hold the same files"
lost "$src/pulls/x1" "pull x1 is in the backup"
lost "$(find "$src/diffs" -name 'stocks.*.gz')" "diffs: the volume and the backup do not hold the same files"
lost "$src/diffs" "the backup has diffs, and the volume has none"
run backup "$src" || { cat "$work/out"; fail "a backup with everything put back"; }

# An object that was stored as it was, and one that cannot be read.
printf 'PLAIN' >"$work/store/readable"
expect_fail "readable is not encrypted" run restore "$work/back2"
if [ "$(id -u)" != 0 ]; then
  chmod 000 "$work/store/readable"
  expect_fail "readable could not be read" run restore "$work/back2"
fi
rm -f "$work/store/readable"

# Another password: neither a restore nor a backup may pass over what it cannot decrypt.
printf 'another password' >"$work/creds/crypt_password"
expect_fail "8 objects are stored and 0 can be decrypted" run restore "$work/back3"
expect_fail "8 objects are stored and 0 can be decrypted" run backup "$src"

echo "PASS: encrypted names and contents, no overwrite, every loss and damage named, restore checked file by file"
