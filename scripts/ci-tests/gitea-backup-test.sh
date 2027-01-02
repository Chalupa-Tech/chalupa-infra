#!/usr/bin/env bash
# The pull backup of Gitea (docs/runbooks/gitea-backup.md): runs the server's stream script and the
# restore check with a stand-in `docker` and made-up files, cuts and changes the stream, encrypts it
# with the chart's upload script into a local folder, renders the chart, and checks the MinIO user's
# rights, the names that must agree and what Ansible does while the keys do not exist.
# Needs helm, python3 with PyYAML, rclone (on PATH, or RCLONE_IMAGE=1 to take the chart's own
# version out of its image with docker) and ansible-playbook. No cluster, no server.
set -euo pipefail

root="$(cd "$(dirname "$0")/../.." && pwd)"
work="$(mktemp -d "${TMPDIR:-/tmp}/gitea-backup.XXXXXX")"
trap 'rm -rf "$work"' EXIT
fail() {
  echo "FAIL: $*" >&2
  exit 1
}
export COPYFILE_DISABLE=1 # macOS tar would add its own members
chart="$root/k8s/platform/gitea-backup"
check="$chart/files/check-backup.sh"
bin="$work/bin"
mkdir -p "$bin" "$work/tmp" "$work/data/ssh"
echo "made up host key" >"$work/data/ssh/ssh_host_ed25519_key"

# A made-up /opt/gitea.
gitea="$work/gitea"
for f in data/conf/app.ini data/jwt/private.pem data/ssh/gitea.rsa data/avatars/a.png nginx/conf/gitea-ssl.conf \
  postgres/PG_VERSION data/packages/blob data/sessions/s data/indexers/i data/queues/q data/tmp/t data/log/gitea.log; do
  mkdir -p "$gitea/$(dirname "$f")"
  echo "$f" >"$gitea/$f"
done

cat >"$bin/docker" <<'SH'
#!/usr/bin/env bash
# The calls the two scripts make, and nothing else.
echo "$*" >>"$WORK/docker.log"
case "$*" in
  "exec -i gitea-postgres psql "*)
    while IFS= read -r line; do
      case "$line" in
        *pg_export_snapshot*) echo 00000003-0000001B-1 ;;
        *'count(*) FROM "package_blob"'*) [ "${FAIL:-}" = count ] && exit 3; echo 6 ;;
        *'count(*)'*) echo 5 ;;
      esac
    done
    ;;
  "exec gitea-postgres pg_dump "*"--snapshot=00000003-0000001B-1")
    printf 'PGDMP made up'
    [ "${FAIL:-}" != dump ] || exit 1
    ;;
  "exec gitea tar -C /data -cf - ssh")
    [ "${FAIL:-}" != ssh ] || exit 1
    tar -C "$WORK/data" -cf - ssh
    ;;
  "inspect -f {{.Id}} {{.State.StartedAt}} gitea")
    [ "${FAIL:-}" != replaced ] || echo x >>"$WORK/ids"
    echo "id$(cat "$WORK/ids" 2>/dev/null | wc -l | tr -d ' ')"
    ;;
  "exec -u git gitea gitea --version") echo "gitea version 1.25.5 built with made-up tools" ;;
  "run -d "* | "rm -f -v "*) ;;
  "exec gitea-restore-check-"*" pg_isready "*) ;;
  "exec -i gitea-restore-check-"*" pg_restore "*) cat >/dev/null; [ "${FAIL:-}" != restore ] || exit 1 ;;
  "exec gitea-restore-check-"*'FROM "package_blob"') echo "${BLOBS:-6}" ;;
  "exec gitea-restore-check-"*" psql "*) echo 5 ;;
  *) echo "unexpected docker call: $*" >&2; exit 64 ;;
esac
SH
# macOS has neither. The real ones run in CI.
# shellcheck disable=SC2016 # for the stand-in to expand
command -v flock >/dev/null || printf '#!/bin/sh\n[ ! -e "$WORK/locked" ]\n' >"$bin/flock"
command -v timeout >/dev/null || printf '#!/bin/sh\nshift 3\nexec bash "$@"\n' >"$bin/timeout"
chmod +x "$bin"/*
export WORK="$work"

script="$root/ansible/roles/gitea_setup/files/gitea-backup-stream"
sed -e "s|^PATH=.*|PATH=$bin:\$PATH|" -e "s|^GITEA_DIR=.*|GITEA_DIR=$gitea|" -e "s|^TMP_PARENT=.*|TMP_PARENT=$work/tmp|" \
  "$script" >"$work/stream.sh"
chmod +x "$work/stream.sh"
stream() { "$work/stream.sh" "$@" </dev/null >"$work/backup.tar" 2>"$work/err"; }
no_leftovers() { [ "$(ls -A "$work/tmp")" = gitea-backup.lock ] || fail "$1 left files in the temporary folder"; }

stream || {
  cat "$work/err"
  fail "the stream script failed"
}
no_leftovers "a good run"
sh "$check" "$work/backup.tar" "$work/parts" >/dev/null || fail "the checker refused a good backup"
tar -tf "$work/parts/opt-gitea.tar" >"$work/list"
for f in data/conf/app.ini data/jwt/private.pem data/ssh/gitea.rsa data/avatars/a.png nginx/conf/gitea-ssl.conf; do
  grep -qx "./$f" "$work/list" || fail "$f is not in the backup"
done
if grep -E '^\./(postgres|data/(packages|sessions|indexers|queues|tmp|log))(/|$)' "$work/list"; then fail "something left out went in"; fi
grep -q 'ssh_host_ed25519_key' < <(tar -tf "$work/parts/data-ssh.tar") || fail "the host key is not in the backup"
for line in $'gitea_version\t1.25.5' $'rows\tuser\t5' $'rows\tpackage_blob\t6'; do
  grep -qx "$line" "$work/parts/manifest" || fail "the manifest lacks: $line"
done
cp "$work/backup.tar" "$work/good.tar"

if stream anything; then fail "the stream script took an argument"; fi
for broken in dump count ssh replaced; do
  if FAIL=$broken stream; then fail "passed although $broken failed"; fi
  [ ! -s "$work/backup.tar" ] || fail "a failed $broken still wrote to stdout"
  no_leftovers "a failed $broken"
done
# What a killed run left is gone after the next one.
mkdir "$work/tmp/gitea-backup" && echo secret >"$work/tmp/gitea-backup/db.dump"
stream || fail "a killed run's leftovers stop the next one"
no_leftovers "a run after a killed one"
# One at a time.
if [ -e "$bin/flock" ]; then touch "$work/locked"; else
  exec 8>"$work/tmp/gitea-backup.lock"
  flock -n 8
fi
if stream; then fail "two backups ran at once"; fi
grep -q "another backup is running" "$work/err" || fail "the second run does not say why it stopped"
rm -f "$work/locked"
exec 8>&-
mv "$gitea/data/conf/app.ini" "$work/app.ini"
if stream; then fail "passed without app.ini"; fi
mv "$work/app.ini" "$gitea/data/conf/app.ini"

refused() {
  rm -rf "$work/bad"
  if sh "$check" "$1" "$work/bad" >/dev/null 2>&1; then fail "the checker took $2"; fi
}
# Cut anywhere before the end of the manifest's content.
cuts=$(python3 -I - "$work/good.tar" <<'PY'
import sys, tarfile
with tarfile.open(sys.argv[1]) as t:
    m = t.getmembers()
last = m[-1]
print(1, 100, m[1].offset, m[2].offset_data + 10, last.offset, last.offset_data + 1, last.offset_data + last.size - 2)
PY
)
for n in $cuts; do
  head -c "$n" "$work/good.tar" >"$work/cut.tar"
  refused "$work/cut.tar" "a stream cut at byte $n"
done
rm -rf "$work/edit" && mkdir "$work/edit" && tar -xf "$work/good.tar" -C "$work/edit"
pack() { tar -C "$work/edit" -cf "$work/edit.tar" "$@"; }
pack db.dump opt-gitea.tar data-ssh.tar
refused "$work/edit.tar" "a backup with no manifest"
cp "$work/edit/manifest" "$work/manifest"
sed '$d' "$work/manifest" >"$work/edit/manifest"
pack db.dump opt-gitea.tar data-ssh.tar manifest
refused "$work/edit.tar" "a manifest with no end"
cp "$work/manifest" "$work/edit/manifest"
echo more >>"$work/edit/db.dump"
pack db.dump opt-gitea.tar data-ssh.tar manifest
refused "$work/edit.tar" "a changed dump"

# Whole archives with the wrong things in them: the manifest agrees, and the checker must still refuse.
reseal() {
  cp "$work/manifest" "$work/edit/manifest"
  tar -xf "$work/good.tar" -C "$work/edit" db.dump opt-gitea.tar data-ssh.tar
  tar -C "$work/none" -cf "$work/edit/$1" "$2"
  python3 -I - "$work/edit" "$1" <<'PY'
import hashlib, pathlib, sys
d, part = pathlib.Path(sys.argv[1]), sys.argv[2]
b = (d / part).read_bytes()
lines = [f"part\t{part}\t{hashlib.sha256(b).hexdigest()}\t{len(b)}" if l.startswith(f"part\t{part}\t") else l for l in (d / "manifest").read_text().splitlines()]
(d / "manifest").write_text("\n".join(lines) + "\n")
PY
  pack db.dump opt-gitea.tar data-ssh.tar manifest
}
mkdir -p "$work/none/ssh" "$work/none/data/conf"
reseal opt-gitea.tar .
refused "$work/edit.tar" "settings without app.ini"
ln -s /etc/hosts "$work/none/data/conf/app.ini"
reseal opt-gitea.tar .
refused "$work/edit.tar" "a link in place of app.ini"
reseal data-ssh.tar ssh
refused "$work/edit.tar" "an SSH folder with no host key"
: >"$work/none/ssh/ssh_host_ed25519_key"
reseal data-ssh.tar ssh
refused "$work/edit.tar" "an empty host key"
echo "a key" >"$work/none/ssh/ssh_host_ed25519_key"
reseal data-ssh.tar ssh
sh "$check" "$work/edit.tar" "$work/bad" >/dev/null || fail "the checker refused a resealed good backup"

restore() { PATH="$bin:$PATH" bash "$root/scripts/gitea/restore-check.sh" "$1" >"$work/out" 2>&1; }
removed() { grep -q '^rm -f -v gitea-restore-check-' "$work/docker.log" || fail "$1: the container was not removed"; }
: >"$work/docker.log"
restore "$work/good.tar" || {
  cat "$work/out"
  fail "the restore check failed on a good backup"
}
removed "a good restore"
grep -q '^run -d .*--network none' "$work/docker.log" || fail "the restore container has a network"
if grep -qE '^run .*(-p |--publish)' "$work/docker.log"; then fail "the restore container publishes a port"; fi
grep -q 'restored and compared in' "$work/out" || fail "no duration printed"
: >"$work/docker.log"
if BLOBS=7 restore "$work/good.tar"; then fail "passed with another row count"; fi
removed "differing counts"
: >"$work/docker.log"
if FAIL=restore restore "$work/good.tar"; then fail "passed although pg_restore failed"; fi
removed "a failed restore"

# The upload, into a folder in place of the bucket.
if [ "${RCLONE_IMAGE:-}" = 1 ]; then
  image="$(sed -n 's|^  rclone: ||p' "$chart/values.yaml")"
  id="$(docker create "$image")"
  docker cp "$id:/usr/local/bin/rclone" "$bin/rclone"
  docker rm "$id" >/dev/null
else
  command -v rclone >/dev/null || fail "rclone not found; set RCLONE_IMAGE=1 to use docker"
fi
mkdir "$work/creds" "$work/store"
for f in access_key secret_key crypt_password crypt_salt; do echo "made up" >"$work/creds/$f"; done
upload() {
  PATH="$bin:$PATH" RCLONE_CONFIG="$work/none.conf" CREDS_DIR="$work/creds" BACKUP_FILE="$work/good.tar" \
    BACKUP_STORE="$work/store" sh "$chart/files/upload.sh" >"$work/out" 2>&1
}
upload || {
  cat "$work/out"
  fail "the upload failed"
}
stored=("$work/store/daily/"gitea-*.tar.bin)
[ -s "${stored[0]%.bin}.ok.bin" ] || fail "a good upload has no record"
[ "$(head -c 6 "${stored[0]}")" = RCLONE ] || fail "the stored backup is not encrypted"
if grep -q 'data/conf/app.ini' "${stored[0]}"; then fail "the stored backup can be read"; fi
# What comes back differs: the object stays, and gets no record.
rm -rf "$work/store" && mkdir "$work/store" "$work/badbin"
real="$(PATH="$bin:$PATH" command -v rclone)"
# shellcheck disable=SC2016 # for the stand-in to expand
printf '#!/bin/sh\ncase "$1 $2" in "cat backups:"*) echo other ;; *) exec "%s" "$@" ;; esac\n' "$real" >"$work/badbin/rclone"
chmod +x "$work/badbin/rclone"
if bin="$work/badbin:$bin" upload; then fail "stored a backup that reads back differently"; fi
grep -q "is not what was fetched" "$work/out" || fail "the upload failed for another reason: $(cat "$work/out")"
if ls "$work/store/daily/"*.ok.bin >/dev/null 2>&1; then fail "a failed upload has a record"; fi
: >"$work/creds/crypt_salt"
if upload; then fail "uploaded with an empty salt"; fi

# The chart.
helm template gitea-backup "$chart" -n gitea-backup >"$work/off.yaml"
if grep -q '[^[:space:]]' <(grep -vE '^(---|#.*)?$' "$work/off.yaml"); then fail "the disabled chart renders something"; fi
if helm template gitea-backup "$chart" --set enabled=true >"$work/out" 2>&1; then fail "enabled without a host key renders"; fi
grep -q "enabled needs knownHosts" "$work/out" || fail "the failure does not say what is missing: $(cat "$work/out")"
helm template gitea-backup "$chart" -n gitea-backup --set enabled=true \
  --set knownHosts='gitea.tailbecff0.ts.net ssh-ed25519 AAAAmadeup' >"$work/on.yaml"

ROOT="$root" python3 -I - <<'PY'
import os, re, yaml
root, work = os.environ["ROOT"], os.environ["WORK"]
text = lambda p: open(os.path.join(root, p)).read()
load = lambda p: yaml.safe_load(text(p))
values = load("k8s/platform/gitea-backup/values.yaml")
assert values["enabled"] is False and values["knownHosts"] == "", "this change must run nothing"
docs = {d["kind"]: d for d in yaml.safe_load_all(open(f"{work}/on.yaml")) if d}
job = docs["CronJob"]
pod = job["spec"]["jobTemplate"]["spec"]["template"]["spec"]
steps = pod["initContainers"] + pod["containers"]
assert [c["name"] for c in steps] == ["credentials", "fetch", "check", "read", "upload"], "the upload must come after the checks"
assert pod["securityContext"]["runAsNonRoot"] and all(c["securityContext"]["readOnlyRootFilesystem"] and c["resources"]["limits"] for c in steps)
assert all(":" in c["image"] and not c["image"].endswith(":latest") for c in steps)
fetch = steps[1]["args"][0]
assert "StrictHostKeyChecking=yes" in fetch and f'"{values["user"]}@{values["host"]}"' in fetch
assert docs["ConfigMap"]["data"]["check-backup.sh"].strip() == text("k8s/platform/gitea-backup/files/check-backup.sh").strip()
env = {e["name"]: e["value"] for e in steps[-1]["env"]}
# The cluster's DNS knows no tailnet name: the pod must carry the server's address itself.
pod = docs["CronJob"]["spec"]["jobTemplate"]["spec"]["template"]["spec"]
assert pod["hostAliases"] == [{"ip": values["address"], "hostnames": [values["host"]]}], pod.get("hostAliases")
assert re.fullmatch(r"100\.(6[4-9]|[7-9]\d|1[01]\d|12[0-7])\.\d+\.\d+", values["address"]), "not a tailnet address: no public one goes in this repository"

# One bucket name everywhere, and a user that cannot delete.
minio = load("ansible/roles/minio_server/defaults/main.yml")
(bucket,) = [b for b in minio["minio_server_buckets"] if b["name"] == values["bucket"]]
assert bucket["expire_days"] == 35, bucket
assert env["BACKUP_STORE"] == "minio:" + values["bucket"]
(user,) = [u for u in minio["minio_server_scoped_users"] if u["policy"] == "gitea-backup-put"]
assert {a for s in user["statements"] for a in s["Action"]} == {"s3:GetBucketLocation", "s3:ListBucket", "s3:GetObject", "s3:PutObject"}, user
assert {r for s in user["statements"] for r in s["Resource"]} == {f"arn:aws:s3:::{values['bucket']}", f"arn:aws:s3:::{values['bucket']}/*"}, user
assert all(s["Effect"] == "Allow" for s in user["statements"])
others = [u["policy"] for u in minio["minio_server_scoped_users"] if u is not user and f":::{values['bucket']}" in str(u)]
assert not others, ("another user reaches the bucket", others)

# The job, OpenBao and Argo CD name the same things.
setup = text("ansible/roles/openbao_setup/tasks/gitea_backup_setup.yml")
assert f"auth/kubernetes/role/{values['authRole']}" in setup and f"secret/data/{values['keyPath']}" in setup
assert re.findall(r'path "([^"]+)"', setup) == [f"secret/data/{values['keyPath']}"], "the policy reads that one path only"
assert "bound_service_account_names: [gitea-backup]" in setup and "bound_service_account_namespaces: [gitea-backup]" in setup
for field in re.search(r"for f in ([a-z_ ]+); do", steps[0]["args"][0]).group(1).split():
    assert re.search(rf"^ +{field}: ", setup, re.M), ("not seeded", field)
(app,) = [e for e in load("k8s/bootstrap/core-apps-appset.yaml")["spec"]["generators"][0]["list"]["elements"] if e["name"] == "gitea-backup"]
assert (app["namespace"], app["path"]) == ("gitea-backup", "k8s/platform/gitea-backup"), app
bao = load("k8s/platform/openbao/values.yaml")["openbao"]["server"]["image"]["tag"]
assert values["images"]["openbao"].endswith(":" + bao), "the OpenBao client is not the server's version"

# The server: the script's paths are the role's, and sudo takes no argument.
gitea = load("ansible/roles/gitea_setup/defaults/main.yml")
assert f"\nGITEA_DIR={gitea['gitea_data_dir']}\n" in text("ansible/roles/gitea_setup/files/gitea-backup-stream")
tasks = text("ansible/roles/gitea_setup/tasks/backup.yml")
assert 'gitea-backup ALL=(root) NOPASSWD: /usr/local/sbin/gitea-backup-stream ""' in tasks and "validate: visudo -cf %s" in tasks
assert 'restrict,command="sudo -n /usr/local/sbin/gitea-backup-stream"' in tasks
PY

# Ansible while nothing exists yet, and with the tag that asks for it.
: >"$work/ansible.cfg"
cat >"$work/play.yml" <<YML
- hosts: localhost
  gather_facts: false
  vars_files:
    - $root/ansible/roles/minio_server/defaults/main.yml
  vars:
    minio_gitea_backup_access_key: gitea-backup
    minio_gitea_backup_secret_key: ""
    gitea_backup_crypt_password: ""
    gitea_backup_crypt_salt: ""
    gitea_backup_ssh_private_key: ""
  tasks:
    - ansible.builtin.assert:
        that: minio_server_skipped_users == ['gitea-backup']
      tags: [always]
    - ansible.builtin.include_tasks:
        file: $root/ansible/roles/openbao_setup/tasks/gitea_backup_setup.yml
        apply:
          tags: [gitea-backup]
      tags: [gitea-backup]
YML
play() { ANSIBLE_LOCALHOST_WARNING=False ANSIBLE_CONFIG="$work/ansible.cfg" ANSIBLE_LOCAL_TEMP="$work/ansible-tmp" ANSIBLE_REMOTE_TEMP="$work/ansible-tmp" ansible-playbook -i localhost, -c local "$work/play.yml" "$@" >"$work/out" 2>&1; }
play || {
  cat "$work/out"
  fail "a normal run fails while the vault values are missing"
}
grep -q "Gitea backup not set up" "$work/out" || fail "a normal run does not say it skipped"
if play --tags gitea-backup; then fail "the explicit tag passed with no vault values"; fi
for name in vault_minio_gitea_backup_secret_key vault_gitea_backup_crypt_password vault_gitea_backup_crypt_salt vault_gitea_backup_ssh_private_key; do
  grep -q "$name" "$work/out" || fail "the explicit tag does not name $name"
done

# The public key: nothing while its file is absent, the file's line once it is there.
mkdir -p "$work/roles/gitea_setup/defaults" "$work/roles/gitea_setup/tasks" "$work/ssh_keys"
cp "$root/ansible/roles/gitea_setup/defaults/main.yml" "$work/roles/gitea_setup/defaults/"
cat >"$work/roles/gitea_setup/tasks/main.yml" <<'YML'
- ansible.builtin.assert:
    that: gitea_setup_backup_public_key | trim == expected
YML
printf -- '- hosts: localhost\n  gather_facts: false\n  roles: [gitea_setup]\n' >"$work/play.yml"
play -e expected= || {
  cat "$work/out"
  fail "a public key appeared from nowhere"
}
echo "ssh-ed25519 AAAAmadeup gitea-backup" >"$work/ssh_keys/gitea-backup.pub"
play -e 'expected="ssh-ed25519 AAAAmadeup gitea-backup"' || {
  cat "$work/out"
  fail "the public key file is not read"
}

echo "PASS: gitea backup: stream, checker, restore check, upload, chart, MinIO rights, names, missing keys"
