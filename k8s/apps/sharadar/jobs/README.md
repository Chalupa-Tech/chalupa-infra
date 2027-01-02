# sharadar-jobs

The Jobs over the licensed Sharadar data. Nothing here starts by itself except `update`, `weekly-held`, `backup`, `db-backup` and `recurring`, every day, `daily`, on Saturdays, `reconcile`, on Sundays, and `picks-check`, four times a day once it is turned on; the operator starts the rest with `kubectl -n sharadar create job --from=cronjob/<template> <name>`. No session may create a Job, read a log or open a volume in this namespace.

## update: the nightly pull

`update` (py-ranking-rig `scripts/sharadar_load/daily.py`), at 05:00 UTC: downloads tonight's full pull as `dYYYYMMDD` (and, once a week, the three 13F tables as `wYYYYMMDD`), loads every unfinished pull oldest first, then deletes each verified pull once a newer one of its kind is verified, so one nightly and one weekly stay (and the nightly one a weekly one that stays was mapped by). Of the rejected pulls only the newest can stay. `p1`, `x1`, `p2` and every diff stay for good.

It fails when a download or a load fails, a held weekly pull apart (`weekly-held`, below). After a failed **load** the next night's run downloads its own pull and then loads the waiting one first, so no day is lost while someone looks. A **download** that did not finish is not resumed: the next night deletes it, and the revisions the vendor made that day are gone. To keep them, start the Job again before midnight UTC (5:00 PM Mountain standard time): `kubectl -n sharadar create job --from=cronjob/update update-retry`.
A table that would retire more than 1% of its rows stops the pull: nothing of it is loaded, and the log says which tables, with counts.
A stopped **weekly** pull does not hold back the nightly ones or price reads, but no new weekly pull is downloaded until it is loaded or rejected.
A stopped or failed **nightly** pull holds back every later pull.
Price reads as of after its download are refused from the moment it is downloaded, unless an older pull has to go in first: then from that pull's turn.
Deleting its folder does not undo that: `reject` it (below).

After finding out why, either accept the pull or reject it for good.
Set `ARGS` with **one** of these two lines.
To accept it (a `w` pull also takes `--tickers-pull <the d pull of that day>`):

```bash
ARGS='load --pull dYYYYMMDD --allow-retired <table>'
```

To never load it (rejecting a `d` pull also rejects that day's `w` pull):

```bash
ARGS='reject --pull dYYYYMMDD --reason "why"'
```

Then start the Job:

```bash
IMG=$(kubectl -n sharadar get cronjob update -o jsonpath='{.spec.jobTemplate.spec.template.spec.containers[0].image}')
kubectl -n sharadar create job --from=cronjob/load-p2 fix-pull --dry-run=client -o json \
  | jq --arg img "$IMG" --arg run "python /app/scripts/sharadar_load/load.py $ARGS" '.spec.template.spec.containers[0] |= (.image = $img | .args = [$run])' \
  | kubectl create -f -
```

The image is `update`'s, since `image.tag`'s loader knows neither.
Delete the Job `fix-pull` before using the name again.
There is no command to take a rejection back, and a rejected pull's files are deleted in time, like a verified one's (they are not in the backup).

The `rebuild` template replays every pull that has diffs and holds the volume's lock while it runs, so an `update` that starts meanwhile fails and downloads nothing.
Start it soon after an `update` ends.
If it is still running at 05:00 UTC, run `update-retry` (above) when it ends, before midnight UTC.
`SharadarUpdateMissing` fires when no run has succeeded since 05:00 UTC by 08:00. The pull may have loaded all the same: a run also fails when the newest stock price is more than 7 days old.
`SharadarUpdateMissing30Days` fires 30 days and an hour after the last `update` that succeeded, and says what to start if the data has ended (data-estate phases 7 and 39). A pull loaded by hand does not count.

## weekly-held: a weekly pull that waits

`weekly-held` (py-ranking-rig `scripts/sharadar_load/daily.py --held`), at 12:05 UTC: fails while a weekly pull on the volume is neither loaded nor rejected, and `CronJobFailed` names it.
`update` exits 0 when that is its only trouble, so `SharadarUpdateMissing` no longer fires for it.
A log line that starts `held:` names the pull, and the newest `update` Job's log says why it waits: then accept or reject it as above.
It also fails when it could not look (no database, or another Job holding the volume on another node until its 10 minutes ran out), which its log or its events say: nothing is to be accepted or rejected then.
A run started by hand that is still loading a weekly pull at 12:05 is reported as waiting too.
The alert clears at the next run that succeeds; start one at once with `kubectl -n sharadar create job --from=cronjob/weekly-held weekly-held-now`.
`SharadarWeeklyCheckNotPassed` fires when the CronJob is gone or has not succeeded in 50 hours: a pull held that long, or a check that is suspended, never started, or had its Job deleted before it ended.

## recurring: the checks after each pull

`recurring` (py-ranking-rig `scripts/sharadar_checks/recurring.py`), at 18:00 UTC: the readiness invariants, the comparison of each new pull with the one before, the identifiers, and `closeadj` recomputed against the pull file's (data-estate phase 3zo; storage design, section 9).
The script's docstring says what each counts.
Counts go to `derived.sharadar_checks` and names to `sharadar_findings.check_findings`, by the logins of `reconcile` below.
It mounts the pull files read-only, for `closeadj`.
It fails only when a check could not run; to run it again, `kubectl -n sharadar create job --from=cronjob/recurring recurring-again`.

## daily: our market cap against the vendor's

`daily` (the same script, `recurring.py daily`), Saturdays at 14:00 UTC: our market cap, the close times the newest share count filed by the day, against `daily.marketcap`, by year.
It reads the stored versions and mounts no pull file.
It refuses an unfinished pull; to run it again, `kubectl -n sharadar create job --from=cronjob/daily daily-again`.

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

## picks-check: each month's picks, checked by themselves

`picks-check` (py-ranking-rig `scripts/picks/month.py`, data-estate phase 33) checks the first 20 of each live model once the month's ranking is recorded, and adds one row a stock to `derived.pick_checks` in the market database.
Four starts a day ask whether there is something to do; the log says what it waits for. No start is beside the month's recording or the nightly update; start none by hand while `rig-monthly`, `update` or `update-retry` runs.
Nothing keeps a load started by hand from running beside it: start `update-retry` just after one of its starts (10:30 AM, 12:30, 5:30 and 8:30 PM New York), or suspend it for that time.
It reads Sharadar's rows as `sharadar_rig`, which only reads. It is off (`picksCheck.suspend`) until the operator turns it on.
Of Sharadar's rows one word a stock leaves, `agrees` or `differs`; the table takes no other.
`PicksNotChecked` fires four hours after the month's recording closes (9:30 AM New York on its first weekday, a holiday too) when a ranking is recorded and has no check, from February 2027 on; `PicksDifferFromSecondSource` when 3 or more picks differ at once, which is more likely a fault of one source than of the stocks. One flagged pick is on the private monthly page and sends nothing.

It logs in to the market database as `picks_check` (market migration 081), which can read the ranking and not write it.
Seed the password once, **before** the timescaledb chart syncs the role, for the reason under `reconcile`, with chalupa-infra `scripts/openbao/secret.py`:

```
python3 scripts/openbao/secret.py save secret/schwab-ddowell/timescaledb/picks_check password --generate
```

This namespace's OpenBao role needs `sharadar-picks-check-reader-policy` for it (`ansible/roles/openbao_setup/tasks/platform_setup.yml`).

To check the newest recorded month again, and no older one (`create job --from` alone takes no argument):

```bash
kubectl -n sharadar create job --from=cronjob/picks-check "picks-check-again-$(date +%s)" --dry-run=client -o json \
  | jq '.spec.template.spec.containers[0].command += ["--again"]' \
  | kubectl create -f -
```

## backup: the encrypted copy of the files

`backup` (`files/backup.sh`, platform phase 98b) copies every finished pull but the nightly and weekly ones (the first pulls, `backup.expectPulls`) and every diff to the bucket `sharadar-backup` on MinIO (fw1, whose disk is the NAS), every night at 12:30 UTC. The nightly and weekly pulls are not in it: the diffs rebuild what they brought.
rclone encrypts names and contents in the pod, so neither MinIO nor the NAS holds anything readable.
Sharadar's written yes is for encrypted backups on our own servers, so the bucket is not in the off-site copy.

- `files/check_files.py` first reads every file against its recorded hash (tables by their pull's manifest, diffs by their names) and lists them; if one is damaged, nothing is copied.
- `files/backup.sh` copies what the list names, reads all of it back from MinIO and compares it with the hashes on the list, then stores the list beside the files and reads that back too. A restore fetches what the lists name, so an upload that was stopped halfway cannot spoil it. It never overwrites, and it fails when a file in the backup is gone from the volume or was written with another password.
- `SharadarBackupMissing` fires 50 hours after the last success.
- `backup.expectPulls` in `values.yaml` names the pulls that must be there.
- The digests and results are not in it; they are made again from the pulls.
- The keys are at `secret/sharadar/backup` in OpenBao, seeded from Ansible Vault (`vault_minio_sharadar_backup_secret_key`, `vault_sharadar_backup_crypt_password`, `vault_sharadar_backup_crypt_salt`). A restore after losing OpenBao takes them from Ansible Vault; after losing fw1, any MinIO over the same NAS directory serves the bucket. Losing the volume and the NAS together loses the pulls.

**Prove a restore** (any time; it does not touch the pulls). It reads the start of every stored object to see that it is encrypted, fetches the backup into a scratch volume, checks every file there as above, and the scratch volume goes with the Job a day later. `pull <name>: not there` for a pull added since the last night means only that it is not backed up yet:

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

## copy-files: the move to a smaller volume

`copy-files` (`files/copy_files.py`, data-estate phase 15) runs once: it checks the files on `sharadar-data` against their recorded hashes, copies everything but the first pulls to the claim `sharadar-files` (16 GiB), then reads both sides and compares every file's hash.
The first pulls stay in the encrypted backup on the NAS, which `restore-check` read back whole on January 1, 2027.
It changes and deletes nothing on `sharadar-data` (it holds that volume's lock file while it runs), and no other Job uses `sharadar-files` until a later change points them there.

Start it only after a night on which `update` ran a release that keeps one pull of each kind: before that the files do not fit, and it says so and copies nothing.
Start it when no other Job here runs, and no later than 02:30 UTC (7:30 PM Mountain standard time): it may take two hours and holds the volume's lock, and the `update` of 05:00 UTC fails while it does.

```
kubectl -n sharadar create job --from=cronjob/copy-files copy-files-1
kubectl -n sharadar logs -f job/copy-files-1      # ends COPIED
```

Merge the change that points the Jobs at `sharadar-files` before the next `update`, or start the copy again under another name: what the old volume gains meanwhile is not on the new one. A second copy also removes from the new volume the pulls that `update` has deleted from the old one since.

## db-backup: the encrypted dump of the database

`db-backup` (`files/db-backup.sh`, data-estate phase 15) dumps the database, all but the kept monthly figures, at 12:45 UTC, after the latest `update` can end, to the bucket `sharadar-db-backup` on the same MinIO.
`pg_dump` runs through rclone's encryption inside the pod, so nothing readable leaves it and nothing is written to a disk of the cluster.
The keys are `backup`'s (`secret/sharadar/backup`). The bucket is not in the off-site copy.

- **Kept:** every dump for 35 days (`daily/`), and the first good one of each month for 370 (`monthly/`). MinIO deletes by age (`ansible/roles/minio_server`, `expire_prefixes`); the Job's login cannot delete.
- **The record.** In the same snapshot as the dump, the Job counts and hashes every table, and hashes the columns, indexes, constraints, triggers, functions, views, policies, grants and chunks (of a sequence, only that its next number is new). It reads the dump back from MinIO, compares it with what was sent, and only then writes the record beside it. A dump cut short has no record, and no restore takes it. Nor has one during which a table was compressed or a definition changed: the Job fails and is tried once more.
- **Not in it:** the logins and their passwords, which the database's chart makes; and the rows of `sharadar_figures`, the monthly figures kept for practice runs (phase 3zq), which can be made again and would outlive a purge in a copy. Their tables are in it, empty, and a restore that holds a row of them does not match. After a real recovery the first practice runs make them again.
- `SharadarDatabaseBackupMissing` fires 50 hours after the last success.
- It is a second way back beside `backup`, which keeps the first pulls and every diff.
- It reads the whole database twice (the hashes, then the dump), so a heavy read started at that hour runs slower beside it.

**Last proven: January 1, 2027.** That morning's dump (3.8 GB, 41 tables) restored in 28 minutes, the comparison included, and every line matched its record. Five tables read as they were known on December 28, with the rig's login and its way of reading, gave the same counts and hashes from both databases. The dump itself takes about 23 minutes.

**Prove a restore.** It needs the scratch database, and TimescaleDB of the dump's own version:

```
python3 scripts/sharadar/ops.py scratch-up
sudo -u k8sadmin kubectl --kubeconfig=/Users/k8sadmin/.kube/config -n sharadar create job --from=cronjob/db-restore-check db-restore-check-1
sudo -u k8sadmin kubectl --kubeconfig=/Users/k8sadmin/.kube/config -n sharadar logs -f job/db-restore-check-1      # ends restore: OK
python3 scripts/sharadar/ops.py delete scratch
```

It restores the newest daily dump into a new database, `sharadar_restored`, and compares every line of the record; one that differs is named, and the Job fails.
A dump kept as `rejected` (an identity column would hand out a taken number) is restored only when it is named.
For another dump, add its folder to the container's command, after `restore`: `monthly/<time>`.
A database it could not fill is dropped again. One that is filled and differs stays for a look, closed to every login but the superuser's.
It refuses when `sharadar_restored` exists: after a difference, or a pod killed halfway, start again with `delete scratch`.

**Put the database back** after losing its volume: not yet done for real, so read it through first.

1. Merge a change that sets `suspend: true` for `update`, `recurring`, `daily`, `reconcile` and `dbBackup` in `values.yaml`, so that nothing reads or writes. ArgoCD undoes a suspension made with `kubectl`. (`db-backup` refuses a database with no verified pull.)
2. Let the chart make a new, empty `sharadar-db` with its logins and migrations.
3. Run `db-restore-check` as above with `PGHOST` set to `sharadar-db-rw` and the password from `sharadar-db-superuser`. Before a second try, drop `sharadar_restored` there by hand (`DROP DATABASE sharadar_restored WITH (FORCE)`), and never `sharadar`.
4. As the superuser, with nobody connected, rename the empty database `sharadar` to `sharadar_empty`, then `sharadar_restored` to `sharadar`.
5. Sync the `sharadar-db` application in ArgoCD, and see its migration Job succeed: it applies to the restored database what was merged after the dump.
6. Merge the change back. The next `update` loads the pulls newer than the dump that are still on the files volume.

## rig-task: a ranking-rig trial on the licensed rows

The suspended CronJob `rig-task` is what py-ranking-rig's `rig_job.py` copies into each Job, as it does in the namespace `ranking-rig` (data-estate phase 3v).
Here only the operator can run it, from a checkout of py-ranking-rig at the image's release (`rig.tag` in `values.yaml`, moved by hand; both must be v0.16.0 or later: an earlier wrapper prints a Job's whole log, and an earlier image has no `check-login`).
The wrapper then uses `sudo -u k8sadmin kubectl` and prints ids, counts and statuses, never a row:

```
RIG_NAMESPACE=sharadar python3 rig_job.py check-login
RIG_NAMESPACE=sharadar python3 rig_job.py trial criteria/monthly/<trial>.md
RIG_NAMESPACE=sharadar python3 rig_job.py publish
```

`check-login` passes when it prints `"login": "sharadar_rig"`, `"read": 2`, `"ways": 0` and `"allowed": 0`.
It connects to this namespace's database as `sharadar_rig` (Sharadar migration 005): SELECT on the schema `sharadar` and nothing else.
A practice run (py-ranking-rig `scripts/practice/run.py`) has a second login of this database, `sharadar_figures` (Sharadar migration 007), under `FIGURES_PG*`: it keeps the run's monthly figures in the schema `sharadar_figures` for the next run, and can read and write no other table of ours.
The rig deletes the oldest sets, and `ops.py delete all` deletes them with the database.
A Job here also has the market database's login `rig_reader`, under `FINRA_PG*` (Secret `sharadar-rig-market-db`, `rig.market` in `values.yaml`; data-estate phase 3o).
The rig reads one table with it, FINRA's short interest (py-ranking-rig `rig/short_interest.py`), from the first release that has that file; an earlier image ignores the settings.
The login itself may read all that the rig reads in the namespace `ranking-rig` (prices, listings, security ids, statement values); it was granted SELECT alone, and holds besides what every login of that database does (`k8s/apps/ranking-rig/README.md`, "Known limits"). A leaked password is rotated for both namespaces, by the steps there.
After a change here, `kubectl -n sharadar get externalsecret sharadar-rig-market-db` must say `SecretSynced`: until then a Job that reads short interest stops with the name of the missing setting, and every other Job runs as before. `check-login` does not try this login, and a synced Secret does not prove it: before a trial reads short interest, and after a rotation, count it (`RIG_NAMESPACE=sharadar python3 scripts/sharadar_counts/run.py --main --questions short_interest`, from py-ranking-rig), which reads the table through these settings and prints counts alone.
A trial on free prices still runs in `ranking-rig`, uncounted; the rig refuses a counted one on those prices anyway, and refuses one that joins them with Sharadar's. Carrying Sharadar's prices on with Schwab's is data-estate phase 3zb's.
What a trial may do with the rows is decided by py-ranking-rig's `rig/gates.yaml`, not here. Since 2026-12-22 `cache` is open for the full record of a run, and `export` for summary figures: a trial runs, its ledger line is a stub (ids, hashes and its status), its full record stays on the volume, and no row is kept.
Move `rig.tag` when `main` has criteria files the image does not know: every file of the family goes with a trial, and an older image refuses them all.

The password is seeded once, by hand, **before** the merge that adds the login, for the reason under `reconcile` above:

```
cd ansible && BAO_ADDR=https://openbao.chalupatech.com bash -euo pipefail -c 't=$(ansible-vault view inventory/group_vars/all/vault.yml | sed -n "s/^vault_openbao_root_token: *//p" | tr -d "\042\047 "); [[ -n $t ]]; pw=$(openssl rand -hex 24); [[ $pw =~ ^[0-9a-f]{48}$ ]]; printf %s "$pw" | BAO_TOKEN=$t bao kv put -cas=0 secret/sharadar/db-rig password=-'
```

It takes the admin token from Ansible Vault for that one call: no `bao login` may write under `secret/sharadar/`, so that no session can read it (`ansible/roles/openbao_setup/tasks/platform_setup.yml`).

The volume `sharadar-rig` holds the ledger, the cache and the withheld records, and is in no backup; the ledger's copy is in py-ranking-rig's Git, so publish, commit and push after each counted trial.
`ops.py delete all` deletes this volume too: first let every rig Job here end and start no other, then publish, commit and push, or a line written after the publish is lost.
`rig init-ledger --holdout-boundary 2019-12-31` marks it once as the counted chain.
Two ledgers that count would each miss the other's looks, so the count moves here from the namespace `ranking-rig` in this order:

1. Check that `ranking-rig` runs the release this checkout is at, v0.16.0 or later: an earlier one refuses `uncounted`, and its documents are refused by a later checkout.
2. Wait until none of `ranking-rig`'s Jobs is running or suspended (`kubectl -n ranking-rig get jobs`): a Job keeps the setting it was made with. Start no other than step 3's before step 5, and set a `database` hold until step 4 is done, so that `rig_job.py trial` starts none for another session.
3. Publish its ledger a last time, and merge that to py-ranking-rig's `main`. Once its chart says otherwise, that ledger is refused, and lines not published then can no longer reach Git.
   Then look at every line of that copy: `python3 -c 'import json; print([r["kind"] for r in map(json.loads, open("ledger/trials.jsonl")) if r["kind"] in ("seal", "opening") or r["kind"] == "run" and r.get("counted") is not False])'` must print `[]`.
   Anything else is a look that was spent: such a chain can never be closed, so stop here, with its ledger still in use.
4. Merge the change of its chart from `counted` to `uncounted`, with a new `storage.chainSuffix`, and wait until its live CronJob `rig-task` shows both (`kubectl -n ranking-rig get cronjob rig-task -o yaml`).
   Then list its Jobs again: one with the old setting and the volume that ended after step 3's publish began may have left a line that Git lacks. If there is one, revert this change and go back to step 2, which is allowed until step 6.
5. Run `init-ledger` in `ranking-rig`, and one trial on made-up data: free trials can go on there, uncounted, and the trial shows that this release takes all of `main`'s criteria files before step 6 rests on it.
6. Check that the live `rig-task` here shows `counted` and the release of your checkout (the two charts sync apart), and run `init-ledger` here. In the checkout that will take the copy, move the old chain's `identity.json` and `trials.jsonl` to `ledger/closed/<its id>/` first, and only then publish into it: with the old chain still in `ledger/`, a publish asks for the lines after its last and fails.
   One pull request brings both, since py-ranking-rig refuses the new chain without the closed one (its README, "A closed chain"). Merge it before the first counted trial.

## record-list: the month's list into the permanent record

`record-list` (data-estate phase 22) makes the list of three ideas and writes its ticker symbols and their places, and nothing else of Sharadar's, to the forward log in the market database.
It is suspended until the operator has said yes to it, to the rig's gate (`rig/gates.yaml`, `sharadar: database`) and to a release that holds both (`recordList.tag`).
The schedule fires twice on each of the first three mornings of a month, and the script works on the first weekday alone, before 7:30 AM Mountain; a second run finds the list recorded.
A run prints one line: `recorded`, `held` (this very list was there), `not_due`, or `failed` with the kind of error and counts, and `CronJobFailed` fires on the last.
A month not recorded by then cannot be made up.
Nothing says yet that a month's list is missing when its run ended well or never began: `MonthlyRankingNotRecorded` leaves Sharadar's models out.
So an alert for a missing `sharadar-three-ideas` entry comes before `recordList.suspend: false`.

`rehearse-list` does everything but write, for the last month that has closed: it reads the month's closes and the ids, and asks the rig's gate, as the recording does. It is given no login that could write:

```bash
sudo -u k8sadmin kubectl --kubeconfig=/Users/k8sadmin/.kube/config -n sharadar create job --from=cronjob/rehearse-list rehearse-list-1
```

The writer's password is asked for once `recordList.suspend` is false, and `sharadar-role` may not read it yet.
So before that a change of its own gives the role the policy (`ansible/roles/openbao_setup/tasks/platform_setup.yml`): merging anything under `ansible/` runs the playbook by itself, so that merge is the grant.
Once `record-list` is on, `kubectl -n sharadar get externalsecret sharadar-forward-log-writer` must say `SecretSynced`.
