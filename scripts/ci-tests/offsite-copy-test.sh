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
import os, yaml
root, work = os.environ["ROOT"], os.environ["WORK"]
load = lambda p: yaml.safe_load(open(os.path.join(root, p)))
job = [d for d in yaml.safe_load_all(open(f"{work}/render.yaml")) if d and d["kind"] == "CronJob"][0]
copy = job["spec"]["jobTemplate"]["spec"]["template"]["spec"]["containers"][0]
open(f"{work}/copy.sh", "w").write(copy["args"][0].replace("/creds/", f"{work}/creds/"))
open(f"{work}/image", "w").write(copy["image"])
open(f"{work}/bucket", "w").write(load("k8s/platform/openbao/values.yaml")["offsiteCopy"]["b2Bucket"])
values = load("k8s/platform/openbao/values.yaml")["offsiteCopy"]
minio = load("ansible/roles/minio_server/defaults/main.yml")

# Everything on B2 is gone within 30 days: rules run once a day, and a lock still on would stop the delete.
r = values["retention"]
assert r["hideDays"] + r["deleteDays"] + 2 <= 30, r
assert r["lockDays"] < r["hideDays"] + r["deleteDays"], r
# A file MinIO keeps longer than hideDays goes missing from B2 until the next copy.
keeps = {b["name"]: b["expire_days"] for b in minio["minio_server_buckets"]}
days = load("k8s/apps/schwab/timescaledb/values.yaml")["backup"]["retentionPolicy"]
assert days.endswith("d"), days
keeps["cnpg-backups"] = int(days[:-1])  # expired by CNPG, not by MinIO
# By K3s: a count of snapshots over 3 servers, each taking one every 12 hours.
etcd = load("ansible/roles/k3s_hardening/defaults/main.yml")
assert etcd["k3s_etcd_snapshot_schedule"] == "0 */12 * * *", etcd["k3s_etcd_snapshot_schedule"]
keeps["etcd-snapshots"] = etcd["k3s_hardening_etcd_s3_retention"] / 6
want = {b["name"] for b in values["buckets"]}
for name in want:
    assert 0 < keeps[name] < r["hideDays"], (name, keeps[name])

# The MinIO user reads what is copied and nothing else.
user = [u for u in minio["minio_server_scoped_users"] if u["policy"] == "offsite-copy-read"][0]
assert {a for s in user["statements"] for a in s["Action"]} == {"s3:GetBucketLocation", "s3:ListBucket", "s3:GetObject"}, user
reads = {x for s in user["statements"] if "s3:GetObject" in s["Action"] for x in s["Resource"]}
assert reads == {f"arn:aws:s3:::{w}/*" for w in want}, (reads, want)
lists = {x for s in user["statements"] if "s3:ListBucket" in s["Action"] for x in s["Resource"]}
assert lists == {f"arn:aws:s3:::{w}" for w in want}, lists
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
if [ "$1 $2" = "backend cleanup" ]; then echo "$*" >>"$WORK/cleanup"; exit "$(cat "$WORK/cleanup-exit")"; fi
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
echo 0 >"$work/cleanup-exit"
run() { PATH="$work/bin:$PATH" sh "$work/copy.sh" >"$work/out" 2>&1; }

for b in openbao-snapshots etcd-snapshots cnpg-backups longhorn-backups sharadar-backup; do mkdir -p "$work/minio/$b"; echo "$b" >"$work/minio/$b/file"; done
run || { cat "$work/out"; fail "the copy failed"; }
for b in openbao-snapshots etcd-snapshots cnpg-backups; do cmp "$work/minio/$b/file" "$work/offsite/$b/file"; done
[ "$(find "$work/offsite" -type f | wc -l | tr -d ' ')" = 3 ] || fail "something else went off-site"

# Parts of unfinished uploads are cancelled after a day, on this bucket, and a refusal fails the job.
[ "$(cat "$work/cleanup")" = "backend cleanup -o max-age=24h b2:$(cat "$work/bucket") -v" ] || fail "cleanup ran as: $(cat "$work/cleanup")"
echo 1 >"$work/cleanup-exit"
if run; then fail "passed when the cleanup failed"; fi
echo 0 >"$work/cleanup-exit"

# A bucket that cannot be read fails the job, and the others are still copied.
rm -r "$work/minio/openbao-snapshots"; echo later >"$work/minio/cnpg-backups/later"
if run; then fail "passed with a bucket missing"; fi
[ -f "$work/offsite/cnpg-backups/later" ] || fail "a missing bucket stopped the database copy"

echo "PASS: off-site copy: what goes, what fails it, the MinIO user's rights, gone within 30 days"
