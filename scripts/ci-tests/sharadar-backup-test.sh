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
fail() {
  echo "FAIL: $*" >&2; exit 1
}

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
# The database's dumps (data-estate phase 15): the same rules, and kept 35 days, the monthly ones a year.
jobs = load("k8s/apps/sharadar/jobs/values.yaml")
dumps = jobs["dbBackup"]["bucket"]
assert dumps not in [b["name"] for b in load("k8s/platform/openbao/values.yaml")["offsiteCopy"]["buckets"]], "the dumps must not go off-site"
kept, = [b for b in minio["minio_server_buckets"] if b["name"] == dumps]
assert kept["expire_days"] == 0 and kept["expire_prefixes"] == [{"prefix": "daily/", "days": 35}, {"prefix": "monthly/", "days": 370}], kept
assert [u["policy"] for u in minio["minio_server_scoped_users"] if any(dumps in r for s in u["statements"] for r in s["Resource"])] == ["sharadar-backup-put"]
objects = [r for u in minio["minio_server_scoped_users"] for s in u["statements"] for r in s["Resource"] if dumps + "/" in r]
assert objects == [f"arn:aws:s3:::{dumps}/daily/*", f"arn:aws:s3:::{dumps}/monthly/*"], objects
assert jobs["dbBackup"]["image"] == load("k8s/apps/sharadar/db/values.yaml")["image"]["name"], "the dump's image is not the database's"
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
  if "$@"; then
    cat "$work/out"
    fail "passed, but should say: $text"
  fi
  grep -qF -- "$text" "$work/out" || {
    cat "$work/out"
    fail "did not say: $text"
  }
}

cat >"$work/checks/common.py" <<'PY'
import hashlib, json, os, pathlib
def data_dir(): return pathlib.Path(os.environ["SHARADAR_DATA_DIR"])
def read_manifest(p):
    try: return json.loads((data_dir() / "pulls" / p / "manifest.json").read_text())
    except ValueError: return None
def table_file(p, t): return data_dir() / "pulls" / p / f"{t}.zip"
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
rec = {"pull_no": 2, "pull": "x1", "files": "{}", "verified": True}
earlier = [{"pull_no": 1, "pull": "p1", "files": "{}", "verified": True}]
name = sha(json.dumps([*earlier, rec], sort_keys=True).encode())
index = {"format": 1, **rec, "tables": {"stocks": {"diff_sha256": sha(body)}, "tickers": {"diff_sha256": None}}, "earlier": earlier}
(d / f"index.{name}.json").write_text(json.dumps(index, sort_keys=True, indent=1) + "\n")
(d / "stocks.0011.writing").write_bytes(b"half")
(d / f"index.{sha(b'later')}.json.pending").write_bytes(b"half")
PY
check() { # list or restored, directory, then the pulls to expect
  local mode=$1 dir=$2 list=(); shift 2
  [ "$mode" = restored ] || list=("$work/list")
  rm -f "$work/list"
  SHARADAR_CHECKS="$checks" SHARADAR_DATA_DIR="$dir" python3 "$work/check_files.py" "$mode" ${list[@]+"${list[@]}"} "$@" >"$work/out" 2>&1
}
src="$work/src"
back="$work/back"
night() { check list "$src" p1 x1 && run backup "$src" "$work/list"; } # the Job: the copy only after a good check
stored() { find "$work/store" -type f | wc -l | tr -d ' '; }

expect_fail "pull p2: not there" check list "$src" p1 x1 p2
expect_fail "pull p3: not finished" check list "$src" p3
expect_fail "FILES CHECK FAILED" check list "$src"
[ ! -e "$work/list" ] || fail "a failed check left a list"
: >"$work/none"
expect_fail "names no file" run backup "$src" "$work/none"

night || {
  cat "$work/out"
  fail "the first backup"
}
grep -q "^8 files are in the backup" "$work/out" || fail "expected 8 files: two pulls of 3, a diff, an index"
[ "$(stored)" = 9 ] || fail "expected 9 stored objects: the 8 files and their list"
night || {
  cat "$work/out"
  fail "a second backup of the same files"
}
[ "$(stored)" = 9 ] || fail "the same files made another object"
# A nightly or weekly pull is neither listed nor checked, so deleting it a week on stops no backup.
for each in d20261224 w20261224; do # finished pulls, so only their names leave them out
  cp -R "$src/pulls/p1" "$src/pulls/$each"
  sed "s/\"pull\": \"p1\"/\"pull\": \"$each\"/" "$src/pulls/p1/manifest.json" >"$src/pulls/$each/manifest.json"
done
night || {
  cat "$work/out"
  fail "a night with nightly pulls on the volume"
}
[ "$(stored)" = 9 ] || fail "a nightly pull reached the backup"
if grep -E '[dw]20261224' "$work/list"; then fail "a nightly pull is on the list"; fi
rm -rf "$src/pulls/d20261224" "$src/pulls/w20261224"
night || {
  cat "$work/out"
  fail "the night after the nightly pulls were deleted"
}
check list "$src" p1 x1
grep -q "pull p3: not finished, so not backed up" "$work/out" || fail "the check did not name the unfinished pull"
if grep -E 'p3|half|writing|pending' "$work/list"; then fail "an unfinished file is on the list"; fi
if grep -rlaE 'PLAIN|manifest' "$work/store"; then fail "readable text in the store"; fi
if find "$work/store" | grep -E 'pulls|tickers|manifest'; then fail "a readable name in the store"; fi

fetch() {
  rm -rf "$back"
  run restore "$back"
}
fetch || {
  cat "$work/out"
  fail "the restore"
}
grep -q "9 stored objects are encrypted" "$work/out" || fail "the restore did not read every object"
diff -r "$src/pulls/p1" "$back/pulls/p1" && diff -r "$src/pulls/x1" "$back/pulls/x1" || fail "a restored pull differs"
check restored "$back" p1 x1 || {
  cat "$work/out"
  fail "the check of the restored files"
}

# Damage that keeps a file's size and date, which a listing cannot show.
rot() {
  python3 -I - "$1" <<'PY'
import os, sys
p = sys.argv[1]; st = os.stat(p)
with open(p, "r+b") as f: f.seek(-3, 2); f.write(b"rot")
os.utime(p, ns=(st.st_atime_ns, st.st_mtime_ns))
PY
}
spoil() { # rot or rm, a file, what must be said, then the command that must say it
  local how=$1 file=$2 text=$3; shift 3
  cp -p "$file" "$work/kept"
  "$how" "$file"
  expect_fail "$text" "$@"
  cp -p "$work/kept" "$file"
}
diff_file() { find "$1/diffs" -name 'stocks.*.gz'; }
index_file() { find "$1/diffs" -name 'index.*.json'; }
# In a restored copy.
spoil rot "$back/pulls/p1/tickers.zip" "tickers file is not the one its manifest records" check restored "$back" p1 x1
spoil rot "$(diff_file "$back")" "does not match its name" check restored "$back" p1 x1
spoil rm "$(diff_file "$back")" "names 1 diffs that are not there" check restored "$back" p1 x1
spoil rot "$(index_file "$back")" "is not a readable index" check restored "$back" p1 x1
cp "$(find "$back/lists" -type f)" "$work/list-a"
sed 's/^.\{64\}/'"$(printf '%064d' 0)"'/' "$work/list-a" >"$work/list-b"
list_b="$back/lists/$(shasum -a 256 "$work/list-b" | cut -c1-64).sha256"
cp "$work/list-b" "$list_b"
expect_fail "is on two lists with different hashes" check restored "$back" p1 x1
rm "$list_b"
spoil rm "$back/pulls/x1/manifest.json" "pulls/x1/manifest.json: was backed up and is not here" check restored "$back" p1
spoil rot "$(find "$back/lists" -type f)" "does not match its name" check restored "$back" p1 x1
mv "$back/diffs" "$work/diffs" # the index and its diffs together, which only the list can tell
expect_fail "was backed up and is not here" check restored "$back" p1 x1
mv "$work/diffs" "$back/diffs"
mv "$back/lists" "$work/lists"
expect_fail "lists: 0 read" check restored "$back" p1 x1
mv "$work/lists" "$back/lists"
check restored "$back" p1 x1 || {
  cat "$work/out"
  fail "the restored files, put back"
}
# An index under another history's name.
index="$(index_file "$back")"
other="$(dirname "$index")/index.$(printf '%064d' 7).json"
mv "$index" "$other"
expect_fail "is not the index its name says" check restored "$back" p1 x1
mv "$other" "$index"

# On the volume: the check stops the night before anything is copied.
spoil rot "$src/pulls/p1/stocks.zip" "stocks file is not the one its manifest records" night
spoil rm "$src/pulls/p1/stocks.zip" "stocks file" night
spoil rm "$(diff_file "$src")" "names 1 diffs that are not there" night
[ "$(stored)" = 9 ] || fail "a damaged volume added to the backup"
# A database rebuild writes a diff again: the same bytes, a new date.
touch "$(diff_file "$src")"
night || {
  cat "$work/out"
  fail "a diff written again with the same bytes failed the night"
}
# A file damaged after the check read it and before its first copy.
cp -Rp "$work/store" "$work/store-before"
rm -rf "$work/store"
mkdir "$work/store"
check list "$src" p1 x1
spoil rot "$src/pulls/p1/stocks.zip" "what is stored is not what the list says" run backup "$src" "$work/list"
rm -rf "$work/store"
mv "$work/store-before" "$work/store"
# What a killed restore leaves in a pull: named, never backed up.
printf 'half' >"$src/pulls/p1/stocks.zip.a1b2.partial"
expect_fail "stocks.zip.a1b2.partial is not in its manifest" night
rm "$src/pulls/p1/stocks.zip.a1b2.partial"
# A listed file that changed after its backup: refused, and the backup keeps the good one.
check list "$src" p1 x1
cp "$work/list" "$work/kept-list"
cp -p "$src/pulls/p1/stocks.zip" "$work/good"
printf 'damage' >>"$src/pulls/p1/stocks.zip"
expect_fail "rclone's ERROR lines above say why" run backup "$src" "$work/kept-list"
fetch
cmp "$work/good" "$back/pulls/p1/stocks.zip" || fail "the damaged file replaced the backup"
cp -p "$work/good" "$src/pulls/p1/stocks.zip"
# Gone from the volume, still in the backup.
mv "$src/diffs" "$work/diffs"
expect_fail "are in the backup and not on the volume" night
mv "$work/diffs" "$src/diffs"

# In the store: damage of the same size and date, an object stored as it was.
object="$(find "$work/store" -type f -size +100k | head -n 1)"
spoil rot "$object" "what is stored is not what the list says" night
spoil rot "$object" "the restore did not finish" fetch
printf 'PLAIN' >"$work/store/readable"
expect_fail "objects are stored and 9 can be decrypted" fetch
rm "$work/store/readable"
plain() { printf 'PLAIN' >"$1"; }
spoil plain "$object" "is not encrypted" fetch
spoil rm "$object" "were backed up and are not in the store" fetch
night || {
  cat "$work/out"
  fail "a backup with everything put back"
}

# The stored list, damaged: the next night says so, and so does a restore.
only_list() { # the encrypted object that holds the list: the one whose folder holds a single file named by hash
  local o
  while read -r o; do
    cp -p "$o" "$work/kept"
    rm "$o"
    if fetch; then
      cp -p "$work/kept" "$o"; continue
    fi
    cp -p "$work/kept" "$o"
    if grep -q "has no list of its files" "$work/out"; then
      echo "$o"; return
    fi
  done < <(find "$work/store" -type f)
}
list_object="$(only_list)"
[ -n "$list_object" ] || fail "the stored list was not found"
spoil rot "$list_object" "lists/" night
spoil rot "$list_object" "lists/" fetch

# A night stopped halfway: a new index is stored, its diff and the list are not. The backup before it
# still restores whole.
cp -Rp "$src" "$work/later"
LATER="$work/later" python3 -I - <<'PY'
import hashlib, json, os, pathlib
d = pathlib.Path(os.environ["LATER"]) / "diffs" / "p1"; d.mkdir()
rec = {"pull_no": 1, "pull": "p1"}
name = hashlib.sha256(json.dumps([rec], sort_keys=True).encode()).hexdigest()
(d / f"index.{name}.json").write_text(json.dumps({"format": 1, **rec, "tables": {"stocks": {"diff_sha256": "0" * 64}}, "earlier": []}))
PY
expect_fail "names 1 diffs that are not there" check list "$work/later" p1 x1
cp -Rp "$work/store" "$work/store-before"
(cd "$work/later" && find pulls/p1 pulls/x1 diffs -type f ! -name '*.writing' ! -name '*.pending' | sed 's/^/'"$(printf '%064d' 0)"'  /') >"$work/half"
printf '%064d  %s\n' 0 "pulls/p1/not-yet-written.zip" >>"$work/half"
expect_fail "what is stored is not what the list says" run backup "$work/later" "$work/half"
[ "$(stored)" = 10 ] || fail "the stopped night should have left one object, not $(($(stored) - 9))"
fetch && check restored "$back" p1 x1 || {
  cat "$work/out"
  fail "a stopped night spoiled the backup before it"
}
night || {
  cat "$work/out"
  fail "what a stopped night left broke the night after a restore"
}
rm -rf "$work/store"
mv "$work/store-before" "$work/store"

# Another password: neither a restore nor a backup may pass over what it cannot decrypt.
printf 'another password' >"$work/creds/crypt_password"
expect_fail "9 objects are stored and 0 can be decrypted" run restore "$work/back3"
expect_fail "9 objects are stored and 0 can be decrypted" run backup "$src" "$work/kept-list"

echo "PASS: encrypted names and contents, no overwrite, every loss and damage named, restore checked file by file"
