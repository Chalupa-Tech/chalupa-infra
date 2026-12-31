#!/usr/bin/env bash
# The annual reports' texts, packed and read back (data-estate phase 5d): renders the filing-text chart, takes the script
# out of its ConfigMap, and runs it on made-up files with a local directory in place of MinIO.
# Needs helm, python3 with PyYAML, and rclone; or, with RCLONE_IMAGE=1, docker: then it runs in the chart's own image,
# whose tar, comm and sha256sum are not those of a full system. No cluster.
set -euo pipefail

root="$(cd "$(dirname "$0")/../.." && pwd)"
work="$(mktemp -d "${TMPDIR:-/tmp}/filing-text-pack.XXXXXX")"
trap 'chmod -R u+rwx "$work"; rm -rf "$work"' EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }

helm template f "$root/k8s/apps/schwab/filing-text" >"$work/render.yaml"
ROOT="$root" WORK="$work" python3 -I - <<'PY'
import os, pathlib, yaml
root, work = os.environ["ROOT"], pathlib.Path(os.environ["WORK"])
load = lambda p: yaml.safe_load(open(os.path.join(root, p)))
by = {(d["kind"], d["metadata"]["name"]): d for d in yaml.safe_load_all(open(work / "render.yaml")) if d}
(work / "scripts").mkdir()
for name, text in by["ConfigMap", "filing-text-pack"]["data"].items():
    (work / "scripts" / name).write_text(text)
job = by["CronJob", "filing-text-pack"]["spec"]
assert job["suspend"] is True, "it is started by hand"
[c] = job["jobTemplate"]["spec"]["template"]["spec"]["containers"]
assert {m["name"]: m.get("readOnly") for m in c["volumeMounts"]} == {"work": True, "scripts": True, "creds": True, "tmp": None}, "it only reads the volume"
bucket = load("k8s/apps/schwab/filing-text/values.yaml")["pack"]["bucket"]
assert c["command"][3:] == ["minio:" + bucket, "198053", "97"]
[apart] = job["jobTemplate"]["spec"]["template"]["spec"]["affinity"]["podAntiAffinity"]["requiredDuringSchedulingIgnoredDuringExecution"]
assert apart["labelSelector"]["matchLabels"].items() <= job["jobTemplate"]["spec"]["template"]["metadata"]["labels"].items(), "two never run together"
(work / "image").write_text(c["image"])
minio = load("ansible/roles/minio_server/defaults/main.yml")
assert {"name": bucket, "expire_days": 0} in minio["minio_server_buckets"], "the bucket, with no expiry"
[user] = [u for u in minio["minio_server_scoped_users"] if any(bucket in r for s in u["statements"] for r in s["Resource"])]
assert not [a for s in user["statements"] for a in s["Action"] if "Delete" in a or "*" in a], "its user must not delete"
assert {r.split(":::")[1].split("/")[0] for s in user["statements"] for r in s["Resource"]} == {bucket}, "its own bucket alone"
PY

export COPYFILE_DISABLE=1   # a Mac's tar would add files of its own
mkdir -p "$work/creds" "$work/store" "$work/tmp"
printf 'user' >"$work/creds/access_key"
printf 'secret' >"$work/creds/secret_key"
if [ "${RCLONE_IMAGE:-}" = 1 ]; then
  run() { docker run --rm --user "$(id -u):$(id -g)" --read-only --network none -v "$work:$work" -e CREDS_DIR="$work/creds" -e TMPDIR="$work/tmp" -e HOME="$work/tmp" \
    -e RCLONE_CONFIG="$work/tmp/none.conf" --entrypoint /bin/sh "$(cat "$work/image")" "$work/scripts/pack.sh" "$work/src" "$work/store" "${reports:-300}" 3 >"$work/out" 2>&1; }
else
  command -v rclone >/dev/null || fail "rclone not found; set RCLONE_IMAGE=1 to use docker"
  run() { CREDS_DIR="$work/creds" TMPDIR="$work/tmp" RCLONE_CONFIG="$work/none.conf" sh "$work/scripts/pack.sh" "$work/src" "$work/store" "${reports:-300}" 3 >"$work/out" 2>&1; }
fi
passes() { run || { cat "$work/out"; fail "$1"; }; }
stops() { if run; then cat "$work/out"; fail "passed, but should say: $1"; fi; grep -qF -- "$1" "$work/out" || { cat "$work/out"; fail "did not say: $1"; }; }
fresh() {
  rm -rf "$work/src" "$work/store"; mkdir "$work/store"
  SRC="$work/src" python3 -I - <<'PY'
import gzip, os, pathlib
src = pathlib.Path(os.environ["SRC"])
def put(path, body):
    f = src / path; f.parent.mkdir(parents=True, exist_ok=True); f.write_bytes(body)
data, index = "www.sec.gov/Archives/edgar/data", "www.sec.gov/Archives/edgar/full-index"
for i in range(300):   # over two years
    year = ("97", "03")[i % 2]
    put(f"{data}/{1000 + i % 7}/0000320193-{year}-{i:06d}.txt.gz", gzip.compress(f"report {i}\n".encode() * 50))
    put(f"counts/1/{'1997' if year == '97' else '2003'}/0000320193-{year}-{i:06d}.json.gz", b"counts")
for q in (1, 2):
    put(f"{index}/1997/QTR{q}/master.gz.gz", gzip.compress(b"list %d" % q))
put("gone.txt", b"0000320193-97-999999\n")
put("lost.log", b"dropped\n")
PY
}

packed() { rm -rf "$work/src" "$work/store"; cp -Rp "$work/kept/src" "$work/kept/store" "$work/"; }   # as the first run left them

# All of it: a tar for each year and the lists, each with the hashes of its originals, and the README.
fresh; passes "the first run"
mkdir "$work/kept"; cp -Rp "$work/src" "$work/store" "$work/kept/"
grep -qF "300 reports and 3 lists to pack; left out: 300 word counts, 1 leftovers" "$work/out" || { cat "$work/out"; fail "what it packs"; }
grep -qF "all 303 files are in" "$work/out" || fail "what it packed"
[ "$(find "$work/store" -type f | sed "s|.*/||" | LC_ALL=C sort | xargs)" = "03.sha256 03.tar 97.sha256 97.tar README.md indexes.sha256 indexes.tar" ] || fail "stored: $(ls "$work/store")"
mkdir "$work/open"; for t in "$work"/store/*.tar; do tar -xf "$t" -C "$work/open"; done
(cd "$work/src" && find www.sec.gov gone.txt -type f | while read -r f; do cmp "$f" "$work/open/$f"; done)
[ "$(find "$work/open" -type f | wc -l | tr -d ' ')" = 303 ] || fail "another number of files is in the tars"
cp "$work"/store/*.tar "$work/open/"; cat "$work"/store/*.sha256 >"$work/lists"; (cd "$work/open" && sha256sum -c "$work/lists" >/dev/null) || fail "the lists of hashes"

# Again: nothing is packed twice, and what is stored is read again.
cp "$work/store/97.tar" "$work/before"; touch -t 200001010000 "$work/store/97.tar"; passes "the second run"
cmp "$work/before" "$work/store/97.tar"; [ -n "$(find "$work/store/97.tar" ! -newermt 2001-01-01)" ] || fail "97.tar was packed again"

# A stored file that was damaged, in a run that would not have packed it.
python3 -I - "$work/store/97.tar" <<'PY'
import sys, tarfile
name = sys.argv[1]
with tarfile.open(name) as t: at = next(m for m in t if m.isfile()).offset_data
with open(name, "r+b") as f: f.seek(at + 5); f.write(b"\xff\xff\xff\xff")
PY
stops "97.tar is not stored as it was sent"

# The same, where the tar's own hash was made of the damaged one: each file is still held against its original.
new=$(sha256sum "$work/store/97.tar" | cut -c1-64); sed -i.old "s/^[0-9a-f]*  97.tar$/$new  97.tar/" "$work/store/97.sha256"; rm "$work/store/97.sha256.old"
stops "97.tar holds a file that is not its original"

# A tar cut short, with no list yet: a run that stopped. The next packs it again.
packed; rm "$work/store/97.sha256"; head -c 20000 "$work/before" >"$work/store/97.tar"; passes "after a stop"
cmp <(tar -tf "$work/before" | sort) <(tar -tf "$work/store/97.tar" | sort) || fail "97.tar is not whole after a stop"

# A tar with a file too many.
packed; (cd "$work/src" && touch extra && tar -rf "$work/store/03.tar" extra && rm extra)
new=$(sha256sum "$work/store/03.tar" | cut -c1-64); sed -i.old "s/^[0-9a-f]*  03.tar$/$new  03.tar/" "$work/store/03.sha256"; rm "$work/store/03.sha256.old"
stops "03.tar holds 151 files, not 150"

# An original changed after it was packed; and a file the script does not know.
packed; f=$(find "$work/src" -name '*-97-000002.txt.gz'); echo other >"$f"; stops "97.sha256 is stored and is not the volume's"
fresh; echo x >"$work/src/www.sec.gov/Archives/edgar/data/1000/notes.txt"; stops "files are none this script knows"
[ -z "$(ls "$work/store")" ] || fail "something was packed beside an unknown file"

# An original that cannot be read, and a volume with no report.
if [ "$(id -u)" != 0 ]; then fresh; chmod 000 "$(find "$work/src" -name '*-97-000002.txt.gz')"; stops "an original could not be read"; chmod -R u+rw "$work/src"; fi

# A volume read in part: a folder that cannot be opened, and fewer reports than were counted.
if [ "$(id -u)" != 0 ]; then fresh; chmod 000 "$work/src/www.sec.gov/Archives/edgar/data/1003"; stops "could not be read whole"; chmod -R u+rwx "$work/src"; fi
fresh; rm "$(find "$work/src" -name '*-97-000002.txt.gz')"; stops "299 reports and 3 lists were found, not the 300 and 3 that were counted"
[ -z "$(ls "$work/store")" ] || fail "something was packed of a volume read in part"

# A tar without its last blocks: every file is in it, and it is not the one that was stored.
packed; python3 -I - "$work/store/97.tar" <<'PY'
import sys, tarfile
name = sys.argv[1]
with tarfile.open(name) as t: end = max(m.offset_data + -(-m.size // 512) * 512 for m in t)
with open(name, "r+b") as f: f.truncate(end)
PY
stops "97.tar is not stored as it was sent"

# One of the SEC's lists is missing, and what a stopped run left of it is there: the number of files is the same.
fresh; m="$work/src/www.sec.gov/Archives/edgar/full-index/1997/QTR1/master.gz"; mv "$m.gz" "$m.part"; stops "300 reports and 2 lists were found"

# The tar's name is only a folder, with a whole tar in it.
packed; mv "$work/store/97.tar" "$work/moved"; mkdir "$work/store/97.tar"; mv "$work/moved" "$work/store/97.tar/x"; stops "97.tar could not be read back"

# As many reports as were counted, and one of them another; a list of a year that is not ours; a report cut short on the volume.
fresh; f=$(find "$work/src" -name '*-97-000002.txt.gz'); mv "$f" "${f%000002.txt.gz}777777.txt.gz"; stops "the reports are not those that were counted"
fresh; i="$work/src/www.sec.gov/Archives/edgar/full-index"; mkdir -p "$i/2020"; mv "$i/1997/QTR1" "$i/2020/QTR1"; stops "files are none this script knows"
[ -z "$(ls "$work/store")" ] || fail "something was packed of the wrong files"
fresh; f=$(find "$work/src" -name '*-97-000002.txt.gz'); head -c 30 "$f" >"$work/short"; cp "$work/short" "$f"; stops "97: a file is no whole gzip"
[ ! -e "$work/store/97.sha256" ] || fail "a report cut short has its place on a list"
echo "filing-text-pack: OK"
