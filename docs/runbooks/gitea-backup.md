# Gitea backup

A nightly copy of Gitea's database and settings, pulled from the server by a cluster CronJob (`k8s/platform/gitea-backup`), encrypted and kept for 35 days in the MinIO bucket `gitea-backup` on fw1.
The server opens no connection: the job logs in as `gitea-backup` over the tailnet, and that login can only run `/usr/local/sbin/gitea-backup-stream`.

## What is in it

- `db.dump`: the `gitea` database (`pg_dump`, custom format).
- `opt-gitea.tar`: `/opt/gitea` without what is listed below, so `app.ini`, JWT keys, Gitea's SSH keys, avatars and the nginx configuration and certificate.
- `data-ssh.tar`: `/data/ssh` from the container (the host keys).
- `manifest`: time, Gitea version, row counts of `user`, `access_token`, `package`, `package_version`, `package_file` and `package_blob`, and the size and sha256 of each part.

## What it does not protect against

The job's MinIO login cannot delete, but it can write over a stored backup.
It is held by OpenBao and the job's pod, never by the Gitea server, so a break-in there cannot reach the backups.

## What is not in it

- `data/packages`, the image and package blobs, nearly all of the data.
  A restore of this backup alone gives the registry's records with no files behind them, until the second copy of the blobs exists.
- The live database folder `/opt/gitea/postgres`.
- Sessions (everyone logs in again), indexers, queues, logs and temporary files.
- `/data/git` in the container's volume: there are no repositories today.
  Add it to the stream script before anyone creates one.
- The off-site copy: `offsite-copy` does not read this bucket, so losing fw1's storage and the Gitea server together loses both.

## Keys

Make them on your own machine, in a folder outside any Git checkout.

```bash
ssh-keygen -t ed25519 -N '' -C gitea-backup -f gitea-backup
openssl rand -base64 30   # the MinIO secret key
openssl rand -base64 30   # the crypt password
openssl rand -base64 30   # the crypt salt
```

Add to `ansible/inventory/group_vars/all/vault.yml` with `ansible-vault edit`:

- `vault_minio_gitea_backup_secret_key`
- `vault_gitea_backup_crypt_password`
- `vault_gitea_backup_crypt_salt`
- `vault_gitea_backup_ssh_private_key`: the whole private key file, as a `|` block.

Keep the crypt password and salt in a password manager as well: without them no backup opens.
Commit the public half as `ansible/ssh_keys/gitea-backup.pub`, then delete both key files.

The server's host key line for `knownHosts` is read on the server itself, not over the network:

```bash
awk '{print "gitea.tailbecff0.ts.net " $1 " " $2}' /etc/ssh/ssh_host_ed25519_key.pub
```

## Switching it on

A merge to `main` that touches `ansible/` runs the Ansible playbooks by itself (`.github/workflows/deploy-infra.yml`), `docker-node.yml` on the Gitea server among them.
That includes the merge of the code itself: it changes `ansible/inventory` and `ansible/playbooks`, so `bootstrap.yml`, `minio.yml`, `docker-node.yml` and `wireguard.yml` all run.
Each `docker-node.yml` run also redoes Gitea's proxy, which interrupts it briefly.
So every merge below that touches `ansible/` acts on the server: merge it when that is meant to happen.

1. Merge the code.
   No backup runs: the chart is disabled, and the login, the MinIO user and the OpenBao setup are skipped while their keys do not exist.
   The bucket is made.
2. Add the four vault values and the public key, and merge.
3. Check that the MinIO user and the OpenBao role were made, or run them:

   ```bash
   cd ansible && ansible-playbook playbooks/minio.yml -l fw1 --tags minio-access
   cd ansible && ansible-playbook playbooks/control-plane-backups.yml --tags gitea-backup
   ```

4. Check the server's login, or run only those tasks:

   ```bash
   cd ansible && ansible-playbook playbooks/docker-node.yml -l docker_nodes --tags gitea-backup
   ```

5. Check from the server that `sshd` on port 22 answers on the tailnet address with that host key.
   If Tailscale SSH is on for this host, it answers port 22 on the tailnet itself and ignores `authorized_keys`: it must be off.
   The tailnet's access rules must let the cluster's nodes reach the server on port 22.
   On 2027-01-01 a pod on dpi3 reached it by address and got OpenSSH's greeting; the name did not resolve, because the cluster's DNS does not know tailnet names.
   So the chart carries the address (`address` in `values.yaml`): check it with `tailscale ip -4` on the server, and change it when the server is replaced.
6. Set `enabled: true` and `knownHosts` in `k8s/platform/gitea-backup/values.yaml`, and merge.
7. Run it once and read the logs of each step:

   ```bash
   kubectl -n gitea-backup create job --from=cronjob/gitea-backup gitea-backup-first
   kubectl -n gitea-backup logs job/gitea-backup-first --all-containers
   ```

8. Do a restore check (below) of that first backup.

To stop it, revert step 6.
Argo CD may refuse to prune an application down to nothing, so check that the CronJob is gone, and delete it if not.

To take its access back:

1. Delete `ansible/ssh_keys/gitea-backup.pub` and merge: the next `docker-node.yml` run removes the login's key and its sudo right.
2. Remove the MinIO user and the OpenBao path and role by hand: taking the vault values away only stops Ansible from making them again.

The backups in the bucket stay until they expire.

## Restore

Fetch one backup and decrypt it, with the MinIO root key or the job's key, and the crypt password and salt from Ansible Vault:

```bash
export RCLONE_CONFIG_MINIO_TYPE=s3 RCLONE_CONFIG_MINIO_PROVIDER=Minio RCLONE_CONFIG_MINIO_ENDPOINT=http://192.168.2.51:9000
read -rs RCLONE_CONFIG_MINIO_ACCESS_KEY_ID; read -rs RCLONE_CONFIG_MINIO_SECRET_ACCESS_KEY
export RCLONE_CONFIG_MINIO_ACCESS_KEY_ID RCLONE_CONFIG_MINIO_SECRET_ACCESS_KEY
export RCLONE_CONFIG_BACKUPS_TYPE=crypt RCLONE_CONFIG_BACKUPS_REMOTE=minio:gitea-backup
export RCLONE_CONFIG_BACKUPS_FILENAME_ENCRYPTION=off RCLONE_CONFIG_BACKUPS_DIRECTORY_NAME_ENCRYPTION=false RCLONE_CONFIG_BACKUPS_SUFFIX=.bin
read -rs p; export RCLONE_CONFIG_BACKUPS_PASSWORD="$(printf '%s' "$p" | rclone obscure -)"
read -rs s; export RCLONE_CONFIG_BACKUPS_PASSWORD2="$(printf '%s' "$s" | rclone obscure -)"
rclone lsf backups:daily --include '*.ok'   # only a NAME.tar with a NAME.tar.ok beside it is a backup
dir=$(mktemp -d) && cd "$dir"   # a new folder: an older gitea.tar must not be taken for this one
rclone copyto backups:daily/NAME.tar ./gitea.tar
[ "$(shasum -a 256 gitea.tar | cut -c1-64)" = "$(rclone cat backups:daily/NAME.tar.ok)" ] && echo "the one that was stored" || echo "STOP: not the same file"
```

Prove that it restores (needs Docker; publishes no port and removes what it makes):

```bash
/path/to/chalupa-infra/scripts/gitea/restore-check.sh "$dir/gitea.tar"
```

To restore for real, on a host set up by `docker-node.yml`, with the same Gitea version as the manifest says:

1. `sh k8s/platform/gitea-backup/files/check-backup.sh gitea.tar parts`
2. On the server, open a root shell that holds the backup's lock, and do the rest in it: `sudo flock /run/gitea-backup.lock bash`.
   A nightly run then stops instead of reading a half restored Gitea.
   Stop Gitea: `docker stop gitea`.
3. Restore into a new database beside the old one, and swap them only when it has worked:

   ```bash
   docker exec gitea-postgres createdb -U gitea gitea_new
   docker exec -i gitea-postgres pg_restore -U gitea -d gitea_new --exit-on-error --no-owner < parts/db.dump &&
     docker exec gitea-postgres psql -U gitea -d postgres -v ON_ERROR_STOP=1 \
       -c 'ALTER DATABASE gitea RENAME TO gitea_old' -c 'ALTER DATABASE gitea_new RENAME TO gitea'
   ```

4. Keep the present settings, then unpack the restored ones over them, and run `restorecon -R /opt/gitea` where SELinux is on:

   ```bash
   (umask 077; tar -C /opt/gitea --exclude=./postgres --exclude=./data/packages -cpf /root/gitea-settings-before.tar .) &&
     tar -C /opt/gitea -xpf parts/opt-gitea.tar
   ```

   The way back is to rename the databases the other way and unpack that file.

5. Put the host keys back: `docker cp - gitea:/data < parts/data-ssh.tar`.
6. Put the package blobs back into `/opt/gitea/data/packages` from their own copy.
7. Start Gitea: `docker start gitea`, then run `docker-node.yml` so that passwords and tokens match OpenBao.

Once Gitea works, drop `gitea_old` and delete `/root/gitea-settings-before.tar`, `gitea.tar` and `parts`: they hold secrets.
