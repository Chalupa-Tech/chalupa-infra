# sharadar-jobs

The Jobs over the licensed Sharadar data. Nothing here starts by itself except `backup`, every night, and `reconcile`, on Sundays; the operator starts the rest with `kubectl -n sharadar create job --from=cronjob/<template> <name>`. No session may create a Job, read a log or open a volume in this namespace.

## reconcile: the weekly comparison with our own data

py-ranking-rig `scripts/sharadar_reconcile` compares our security types, our S&P 500 option list and our daily prices with Sharadar's (data-estate phase 3m), on Sundays at 10:00 AM New York.
Prices are compared from Sharadar's first full month to the day of its newest verified pull that holds `stocks`, `actions` and `tickers`.
Its own README says what each count means.
Counts go to `derived.sharadar_checks` in the market database, which names no stock. Names go to `sharadar_findings.check_findings` in this namespace's database, which the operator reads as its owner; no session can.

It logs in to the market database as `sharadar_compare` (market migrations 038 and 039).
The password is seeded once, by hand, **before** the timescaledb chart first syncs the role: a managed role whose Secret is missing stops CloudNativePG's reconcile of every role.
`-cas=0` writes only if the path holds nothing:

```
bash -euo pipefail -c 'pw=$(openssl rand -hex 24); [[ $pw =~ ^[0-9a-f]{48}$ ]]; printf %s "$pw" | bao kv put -cas=0 secret/schwab-ddowell/timescaledb/sharadar_compare password=-'
```

Both charts read that one path: the timescaledb chart through `vault-backend` in `schwab-ddowell`, this one through `vault-backend` here, whose OpenBao role holds `sharadar-compare-reader-policy` for it (`ansible/roles/openbao_setup/tasks/platform_setup.yml`).

To see what a run found, as the owner of this namespace's database, who could also change it, so read-only:

```sql
SET default_transaction_read_only = on;
SELECT check_name, finding, symbol, details FROM sharadar_findings.check_findings
WHERE run_id = '<the run in the Job's log>' ORDER BY finding, symbol;
```

## backup: the encrypted copy of the files

`backup` (`files/backup.sh`, platform phase 98b) copies every finished pull and every diff to the bucket `sharadar-backup` on MinIO (fw1, whose disk is the NAS), every night at 08:00 UTC.
rclone encrypts names and contents in the pod, so neither MinIO nor the NAS holds anything readable.
Sharadar's written yes is for encrypted backups on our own servers, so the bucket is not in the off-site copy.

- `files/check_files.py` first reads every file against its recorded hash (tables by their pull's manifest, diffs by their names) and lists them; if one is damaged, nothing is copied.
- `files/backup.sh` copies what the list names, reads all of it back from MinIO and compares every byte, then stores the list beside the files and reads that back too. A restore fetches what the lists name, so an upload that was stopped halfway cannot spoil it. It never overwrites, and it fails when a file in the backup is gone from the volume or was written with another password.
- `SharadarBackupMissing` fires 50 hours after the last success.
- `backup.expectPulls` in `values.yaml` names the pulls that must be there: add each new one.
- The digests and results are not in it; they are made again from the pulls.
- The keys are at `secret/sharadar/backup` in OpenBao, seeded from Ansible Vault (`vault_minio_sharadar_backup_secret_key`, `vault_sharadar_backup_crypt_password`, `vault_sharadar_backup_crypt_salt`). A restore after losing OpenBao takes them from Ansible Vault; after losing fw1, any MinIO over the same NAS directory serves the bucket. Losing the volume and the NAS together loses the pulls.

**Prove a restore** (any time; it does not touch the pulls). It reads the start of every stored object to see that it is encrypted, fetches the backup into a scratch volume, checks every file there as above, and the scratch volume goes with the Job a day later:

```
kubectl -n sharadar create job --from=cronjob/restore-check restore-check-1
kubectl -n sharadar logs -f job/restore-check-1 -c rclone
kubectl -n sharadar logs -f job/restore-check-1 -c check      # ends FILES OK
```

**Put files back** after losing or damaging the volume. Fill a new volume and swap it in, so that the old one stays as it is until the new one is proven:

1. Make an empty volume, PV and claim `restore-sharadar-data` in this namespace (`docs/runbooks/longhorn-backups.md`, "Restore", steps 2 and 3, without `fromBackup`, 40 GiB).
2. Run the same Job on that claim, and go on only when it is `Complete`:

   ```
   kubectl -n sharadar create job --from=cronjob/restore-check put-back-1 --dry-run=client -o json \
     | jq '(.spec.template.spec.volumes[] | select(.name == "data")) = {name: "data", persistentVolumeClaim: {claimName: "restore-sharadar-data"}}' \
     | kubectl apply -f -
   kubectl -n sharadar wait --for=condition=Complete job/put-back-1 --timeout=4h
   ```

3. Swap it in as that runbook's part on `sharadar/sharadar-data` says.
