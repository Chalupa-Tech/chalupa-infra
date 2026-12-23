#!/usr/bin/env bash
# The encrypted backup of the Sharadar files (platform phase 98b): renders the sharadar jobs chart,
# takes the two scripts out of its ConfigMap, and runs them against a local directory in place of
# MinIO, with made-up files. The restore check runs with a stand-in for py-ranking-rig's `common`,
# whose rule it calls; the real one runs in the cluster's restore-check Job.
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
assert [m["readOnly"] for m in pod(backup)["containers"][0]["volumeMounts"] if m["name"] == "data"] == [True]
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
def recorded_tables(p): return set(json.loads((data_dir() / "pulls" / p / "manifest.json").read_text())["tables"])
def complete_problem(p):
    d = data_dir() / "pulls" / p
    m = json.loads((d / "manifest.json").read_text())
    for t, v in m["tables"].items():
        f = d / f"{t}.zip"
        if not f.is_file() or hashlib.sha256(f.read_bytes()).hexdigest() != v["sha256"]:
            return f"{t}: not the recorded file"
    return None
PY
SRC="$work/src" python3 -I - <<'PY'
import hashlib, json, os, pathlib
src = pathlib.Path(os.environ["SRC"])
def pull(name, complete=True):
    d = src / "pulls" / name; d.mkdir(parents=True)
    tables = {}
    for t in ("tickers", "stocks"):
        body = f"PLAIN ROWS of {name} {t}\n".encode() * 5000
        (d / f"{t}.zip").write_bytes(body); tables[t] = {"sha256": hashlib.sha256(body).hexdigest(), "bytes": len(body)}
    (d / "manifest.json").write_text(json.dumps({"pull": name, "complete": complete, "tables": tables}, indent=1))
pull("p1"); pull("x1"); pull("p3", complete=False)
body = b"PLAIN DIFF\n" * 100
d = src / "diffs" / "x1"; d.mkdir(parents=True)
(d / f"stocks.{hashlib.sha256(body).hexdigest()}.gz").write_bytes(body)
(d / "stocks.0011.writing").write_bytes(b"half")
PY

expect_fail "no finished pull" run backup "$work/checks"
run backup "$work/src" || { cat "$work/out"; fail "the first backup"; }
grep -q "skipped: pull p3 is not finished" "$work/out" || fail "an unfinished pull was not named"
run backup "$work/src" || { cat "$work/out"; fail "a second backup of the same files"; }
[ "$(find "$work/store" -type f | wc -l | tr -d ' ')" = 7 ] || fail "expected 7 stored objects: two pulls of 3 files, one diff"
if grep -rlaE 'PLAIN|manifest' "$work/store"; then fail "readable text in the store"; fi
if find "$work/store" | grep -E 'pulls|tickers|manifest'; then fail "a readable name in the store"; fi

run restore "$work/back" || { cat "$work/out"; fail "the restore"; }
grep -q "7 stored objects read" "$work/out" || fail "the restore did not read every object"
diff -r "$work/src/pulls/p1" "$work/back/pulls/p1" && diff -r "$work/src/pulls/x1" "$work/back/pulls/x1" || fail "a restored pull differs"
check() { SHARADAR_CHECKS="$work/checks" SHARADAR_DATA_DIR="$work/back" python3 "$work/restore_check.py" "$@" >"$work/out" 2>&1; }
check p1 x1 || { cat "$work/out"; fail "the restore check"; }
expect_fail "pull p2: not in the backup" check p1 x1 p2
expect_fail "RESTORE CHECK FAILED" check

# A file that changed after its backup: refused, and the backup keeps the good one.
cp "$work/src/pulls/p1/stocks.zip" "$work/good"
printf 'damage' >>"$work/src/pulls/p1/stocks.zip"
expect_fail "pulls/p1: not copied whole, or a file differs" run backup "$work/src"
rm -rf "$work/back"; run restore "$work/back"
cmp "$work/good" "$work/back/pulls/p1/stocks.zip" || fail "the damaged file replaced the backup"
cp -p "$work/back/pulls/p1/stocks.zip" "$work/src/pulls/p1/stocks.zip"
run backup "$work/src" || { cat "$work/out"; fail "the file put back from the backup"; }

# A pull lost from the volume.
mv "$work/src/pulls/x1" "$work/lost"
expect_fail "pull x1 is in the backup" run backup "$work/src"
mv "$work/lost" "$work/src/pulls/x1"

# A restored file that does not match its record.
printf 'x' >>"$work/back/pulls/x1/tickers.zip"
expect_fail "pull x1: tickers: not the recorded file" check p1 x1
f="$(find "$work/back/diffs" -type f)"; printf 'x' >>"$f"
expect_fail "does not match its name" check p1 x1

# Put back over damage that kept the file's size and date.
python3 -I - "$work/back/pulls/p1/tickers.zip" <<'PY'
import os, sys
p = sys.argv[1]; st = os.stat(p)
with open(p, "r+b") as f: f.write(b"rot")
os.utime(p, ns=(st.st_atime_ns, st.st_mtime_ns))
PY
run restore "$work/back" && check p1 x1 || { cat "$work/out"; fail "a restore over damaged files"; }

# An object that was stored as it was, and a wrong password.
printf 'PLAIN' >"$work/store/readable"
expect_fail "readable is not encrypted" run restore "$work/back2"
rm "$work/store/readable"
printf 'another password' >"$work/creds/crypt_password"
if run restore "$work/back3" && [ -d "$work/back3/pulls" ]; then fail "a wrong password read the backup"; fi

echo "PASS: encrypted names and contents, no overwrite, no silent loss, restore checked file by file"
