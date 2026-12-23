#!/usr/bin/env bash
# The nightly copy to Backblaze B2 (platform phases 94a and 98b): renders the CronJob, runs its copy
# script with a stand-in `rclone` that turns both remotes into local directories, and checks what is
# copied, what fails the job, the MinIO user's rights and the retention numbers.
# Needs helm, python3 with PyYAML, and rclone (on PATH, or RCLONE_IMAGE=1 to take the chart's own
# version out of its image with docker). No cluster.
set -euo pipefail

root="$(cd "$(dirname "$0")/../.." && pwd)"
work="$(mktemp -d "${TMPDIR:-/tmp}/offsite-copy.XXXXXX")"
trap 'rm -rf "$work"' EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }

# The chart without its OpenBao dependency, which this template does not use.
mkdir -p "$work/chart/templates"
sed '/^dependencies:/,$d' "$root/k8s/platform/openbao/Chart.yaml" >"$work/chart/Chart.yaml"
cp "$root/k8s/platform/openbao/values.yaml" "$work/chart/"
cp "$root/k8s/platform/openbao/templates/offsite-copy-cronjob.yaml" "$work/chart/templates/"
helm template o "$work/chart" >"$work/render.yaml"

ROOT="$root" WORK="$work" python3 -I - <<'PY'
import hashlib, os, yaml
root, work = os.environ["ROOT"], os.environ["WORK"]
load = lambda p: yaml.safe_load(open(os.path.join(root, p)))
job = [d for d in yaml.safe_load_all(open(f"{work}/render.yaml")) if d and d["kind"] == "CronJob"][0]
copy = job["spec"]["jobTemplate"]["spec"]["template"]["spec"]["containers"][0]
open(f"{work}/copy.sh", "w").write(copy["args"][0].replace("/creds/", f"{work}/creds/"))
open(f"{work}/image", "w").write(copy["image"])
values = load("k8s/platform/openbao/values.yaml")["offsiteCopy"]
minio = load("ansible/roles/minio_server/defaults/main.yml")

# Everything on B2 is gone within 30 days: rules run once a day, and a lock still on would stop the delete.
r = values["retention"]
assert r["hideDays"] + r["deleteDays"] + 2 <= 30, r
assert r["lockDays"] < r["hideDays"] + r["deleteDays"], r
kept = [b["expire_days"] for b in minio["minio_server_buckets"] if b["expire_days"]] + [14]
assert r["hideDays"] > max(kept), "MinIO keeps files longer than B2 shows them: each would be uploaded again"

# The MinIO user reads what is copied and nothing else.
want = {b["name"] + ("/" + b["path"] if b.get("path") else "") for b in values["buckets"]}
user = [u for u in minio["minio_server_scoped_users"] if u["policy"] == "offsite-copy-read"][0]
assert {a for s in user["statements"] for a in s["Action"]} == {"s3:GetBucketLocation", "s3:ListBucket", "s3:GetObject"}, user
reads = {x for s in user["statements"] if "s3:GetObject" in s["Action"] for x in s["Resource"]}
assert reads == {f"arn:aws:s3:::{w}/*" for w in want}, (reads, want)
lists = {x for s in user["statements"] if "s3:ListBucket" in s["Action"] for x in s["Resource"]}
assert lists == {f"arn:aws:s3:::{b['name']}" for b in values["buckets"]}, lists

# Of Longhorn's bucket only one volume goes, from the folder Longhorn puts it in.
[ledger] = [b for b in values["buckets"] if b["name"] == "longhorn-backups"]
volume = ledger["path"].rsplit("/", 1)[1]
h = hashlib.sha512(volume.encode()).hexdigest()
assert ledger["path"] == f"backupstore/volumes/{h[:2]}/{h[2:4]}/{volume}", ledger["path"]
assert ledger["newerThan"]
open(f"{work}/ledger", "w").write(f"longhorn-backups/{ledger['path']}")
PY

if [ "${RCLONE_IMAGE:-}" = 1 ]; then
  id="$(docker create "$(cat "$work/image")")"
  docker cp "$id:/usr/local/bin/rclone" "$work/rclone-real"
  docker rm "$id" >/dev/null
  real="$work/rclone-real"
else
  real="$(command -v rclone)" || fail "rclone not found; set RCLONE_IMAGE=1 to use docker"
fi

mkdir "$work/bin" "$work/creds"
for f in minio_access_key minio_secret_key b2_key_id b2_key crypt_password crypt_salt; do echo "made up" >"$work/creds/$f"; done
cat >"$work/bin/rclone" <<'SH'
#!/usr/bin/env bash
# minio:X and offsite:X become directories; every other word goes to the real rclone as it is.
unset "${!RCLONE_CONFIG_@}"
args=()
for a in "$@"; do
  case "$a" in
    minio:*) a="$WORK/minio/${a#minio:}";;
    offsite:*) a="$WORK/offsite/${a#offsite:}";;
  esac
  args+=("$a")
done
exec "$REAL" --config "$WORK/none.conf" "${args[@]}"
SH
chmod +x "$work/bin/rclone"
export WORK="$work" REAL="$real"
run() { PATH="$work/bin:$PATH" sh "$work/copy.sh" >"$work/out" 2>&1; }

ledger="$work/minio/$(cat "$work/ledger")"
for b in openbao-snapshots etcd-snapshots cnpg-backups; do mkdir -p "$work/minio/$b"; echo "$b" >"$work/minio/$b/file"; done
mkdir -p "$ledger/backups" "$ledger/blocks" "$work/minio/longhorn-backups/backupstore/volumes/aa/bb/pvc-other"
echo old >"$ledger/blocks/1.blk"; touch -t 202001010000 "$ledger/blocks/1.blk"
echo new >"$ledger/backups/backup_1.cfg"
echo other >"$work/minio/longhorn-backups/backupstore/volumes/aa/bb/pvc-other/volume.cfg"

run || { cat "$work/out"; fail "the copy failed"; }
for b in openbao-snapshots etcd-snapshots cnpg-backups; do cmp "$work/minio/$b/file" "$work/offsite/$b/file"; done
diff -r "$ledger" "$work/offsite/$(cat "$work/ledger")" || fail "the ledger's copy differs"
[ "$(find "$work/offsite/longhorn-backups" -type f | wc -l | tr -d ' ')" = 2 ] || fail "another volume's backup went off-site"

# A backup that stopped, or moved to another volume, fails the job; the other buckets are still copied.
touch -t 202001010000 "$ledger/backups/backup_1.cfg"
echo later >"$work/minio/cnpg-backups/later"
if run; then fail "passed with a stale ledger backup"; fi
grep -q "FAIL: nothing newer than" "$work/out" || { cat "$work/out"; fail "did not say the ledger backup is stale"; }
[ -f "$work/offsite/cnpg-backups/later" ] || fail "a stale ledger backup stopped the database copy"
rm -r "$ledger"
if run; then fail "passed with no ledger backup"; fi
grep -q "FAIL: nothing newer than" "$work/out" || { cat "$work/out"; fail "did not say the ledger backup is missing"; }

echo "PASS: off-site copy: what goes, what fails it, the MinIO user's rights, gone within 30 days"
