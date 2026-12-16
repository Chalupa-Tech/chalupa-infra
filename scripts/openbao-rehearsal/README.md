# OpenBao upgrade rehearsal

A throwaway copy of OpenBao, restored from a Raft snapshot, taken through the upgrade before production is (chalupa-brain platform phase-135; the path and the risks are in `workstreams/platform/briefs/2026-12-openbao-2-7-upgrade.md` there).

The copy is release `openbao-rh` in namespace `openbao-rehearsal`, from the same chart and version as `k8s/platform/openbao`, with production's server config and the addresses renamed (the chart values are inside `rehearse.sh`).
It has no ingress, no UI and no agent injector.
It holds a copy of every production secret while it runs, so it comes down at the end of the rehearsal, whatever the result.

`rehearse.sh` runs one phase at a time; every phase that writes to the cluster is the operator's to run, or the session's with the operator's yes.
Unsealing needs production's unseal key, so `unseal` is always the operator's: it reads the key once from the terminal without echo and sends it on stdin to each member's own unseal endpoint through a port-forward.
The key is on no command line, in no file and never printed.
The other production credentials the kit uses are the restore Job's (it logs in to production as the off-site copy, or the snapshot account, and reads a MinIO key) and the service-account tokens `checks` sends to the copy (Known limits).

`rehearse.sh` is one file and needs no checkout: copy it anywhere and run it with `kubectl` (pointed at the cluster), `helm`, `curl` and `python3`.
It uses `kubectl`'s current context and pins none: check it names the cluster before `up`.

## Before

- No other session is restarting a shared stateful piece (the database, its operator, K3s, OpenBao, Longhorn, NATS).
- `bin/brain health` shows nothing critical.
- Expect `KubePodNotReady` for `openbao-rehearsal` while its members are sealed; nothing pages for OpenBao's own metrics.

## Steps

The commands below call it `rehearse.sh`; use its path wherever you put it.

1. **Up.** `rehearse.sh up`
   Three members on 2.3.1, uninitialized and sealed.
2. **Restore.** `rehearse.sh restore`
   The newest snapshot in MinIO (`openbao-snapshots`) goes into `openbao-rh-0`; the log names it, and the rollback drill (step 7) reuses that name.
   It reads MinIO with the off-site copy's key, which lists and reads the backup buckets and writes nothing (the snapshot CronJob's own key can only upload).
   If MinIO cannot be read, run it again with `SOURCE=live`, which takes a fresh snapshot of production as the snapshot CronJob's account instead.
   The Job fails unless the restore took: the throwaway root token it initialised with must be gone afterwards.
   It reads the whole bucket listing first and refuses one cut at a page; then name a snapshot with `SNAPSHOT=`.
   Only its login container holds the account's token, for ten minutes.
3. **Unseal (operator).** `rehearse.sh unseal`, and paste production's unseal key at the prompt.
   It unseals `openbao-rh-0`, joins the other two to it, unseals them, and fails unless all three end unsealed.
   Then confirm the copy issues no leases to anything outside it.
   Check that nothing already answers on 127.0.0.1:18200 (`curl -q -s --noproxy '*' 127.0.0.1:18200 || echo free` prints `free`), then in one terminal `kubectl -n openbao-rehearsal port-forward --address 127.0.0.1 svc/openbao-rh 18200:8200`; in another, the login and listing below.
   The copy holds production's userpass accounts, so the password typed here is production's, sent to the copy only.
   Better, list production's mounts, auth methods and audit devices (`bao secrets list`, `bao auth list`, `bao audit list` against production) before the restore: a recent snapshot's mounts are production's, and the copy cannot act on a credential engine it never had.
   Once unsealed, the copy starts its lease timers at once, and NetworkPolicy is not enforced on this cluster, so nothing would stop it revoking through a restored database or cloud engine before a listing after unseal.
   They clear every token and address the shell may hold, so a production token is never sent to the copy, and `-no-store` leaves `~/.vault-token` as it was:

   ```bash
   bash -c 'set -euo pipefail
   unset BAO_TOKEN VAULT_TOKEN BAO_AGENT_ADDR VAULT_AGENT_ADDR VAULT_ADDR BAO_HTTP_PROXY VAULT_HTTP_PROXY BAO_PROXY_ADDR VAULT_PROXY_ADDR HTTP_PROXY HTTPS_PROXY http_proxy https_proxy
   export BAO_ADDR=http://127.0.0.1:18200
   t=$(bao login -no-store -token-only -method=userpass username=ddowell)
   BAO_TOKEN="$t" bao secrets list'
   ```

   Only `kv` mounts (and the built-in `cubbyhole`, `identity`, `sys`) are expected; any engine that issues credentials elsewhere (database, cloud, PKI) means stop and run `down`.
4. **Baseline on 2.3.1.** `rehearse.sh checks service`
   Must print `checks (service): PASS`.
5. **Roll the standbys, one at a time.** `rehearse.sh status` names the active member; for each standby in turn:
   - `rehearse.sh roll openbao-rh-1 2.7.3@sha256:ba4b133eb9586630024e71a617e66f37f29cc3534cdd46a6233e098ceded8dc9` (the member named by status)
   - `rehearse.sh unseal` (operator), as in step 3;
   - `rehearse.sh checks openbao-rh-1`: login, write and read through a 2.7.3 standby while the active member is 2.3.1, the mixed-version forwarding the brief grades low.
   Do not run `checks service` while a member is sealed: the chart publishes not-ready addresses, so the Service still sends requests to a sealed member.
   `roll` takes only a version pinned by digest, refuses unless all three members read in full (image, running digest, version) as initialized and unsealed with exactly one active, and fails unless a new pod of that name runs that digest.
   If the delete is refused, it puts the old image back; if the delete may have gone through, it leaves the new image and says to run `status`.
6. **Roll the active member last.** The same `roll`, unseal and `checks service`; `roll` refuses the active member until both standbys report the new version on the new image.
   `status` must then show `version=2.7.3` on all three, one of them active.
7. **Rollback drill.** Going back is a restore onto the old version, not an image change (brief, C2):
   `rehearse.sh down`, `rehearse.sh up`, `SNAPSHOT=<the name from step 2> rehearse.sh restore`, unseal, `checks service`.
   If step 2 used `SOURCE=live`, there is no name to reuse: run the restore with `SOURCE=live` again, which takes a newer snapshot; the drill still times the way back.
   Time it from `down` to PASS: it is the production plan's way back.
8. **Down.** `rehearse.sh down`
   It reads first and refuses, deleting nothing, if `openbao-rehearsal` exists without this script's label or if either read fails.
   Otherwise it deletes the objects carrying that label in `schwab-ddowell` (each check Secret goes with its ExternalSecret) and in `openbao` (the restore Jobs), the ClusterRoleBinding only if its one subject is `openbao-rehearsal/openbao-rh`, and the namespace with its volumes.

## What passes

Every `checks` run prints PASS, at 2.3.1, in the mixed state through each upgraded standby, and at 2.7.3; the rollback drill ends in PASS.
Any FAIL stops the rehearsal, and production is not upgraded (phase-135's stop conditions).

## What `checks` covers

- go-schwab-auth's path: a Kubernetes login as `go-schwab-auth` with `schwab-ddowell-auth-role`, the refresh-token record's version, and a write and read back of `secret/schwab-ddowell/rehearsal-check` (on the copy only).
- An app's read path: a login as `schwab-ddowell`'s `default` account with `schwab-ddowell-role`, reading the marker and the app's own secret path.
- External Secrets: a SecretStore and ExternalSecret in `schwab-ddowell`, named for this run alone, against the target, synced to a Secret that must hold the marker; an earlier run's store cannot deliver it.
  Every object a phase makes is created, never applied, so a name already taken fails the phase.
- The OIDC provider: its discovery document and keys.
  A full browser login is not covered: the copy's OIDC config names production's hostname.

## Known limits

These were raised in review and left as they are, each for the reason given.

- **Plain HTTP inside the cluster.** The restore Job's login, its snapshot fetch from MinIO and the throwaway keys it sends to `openbao-rh-0` all travel unencrypted on the pod network.
  So does every client of production today: its listener has TLS off and every SecretStore names an `http://` address.
  Encrypting the rehearsal alone would not change what an observer on the pod network can already see.
- **The unseal key over plain HTTP.** `unseal` sends the key through a `kubectl port-forward`, which the API server carries to the pod, and from there over the pod's own loopback; the member's listener has TLS off, as production's does.
  The production unseal playbook instead passes the key to `bao operator unseal` on the command line; this kit does not use the playbook.
- **Wider read than the restore needs.** With the default source, the restore Job logs in as the off-site copy, whose policy also reads the B2 and encryption fields at `platform/offsite-copy`.
  The Job reads only the two MinIO fields; a narrower role would need a new MinIO user and policy for one rehearsal.
- **One operator, one roll at a time.** `roll` reads the members, then sets the image and deletes a pod.
  Two `roll`s at once, or a leader election between the read and the delete, could restart a member just elected; on three members with one restarting, the other two keep quorum, and the copy holds nothing that is not also in production.
  Run `roll` from one terminal and wait for its unseal before the next.
- **The image is shared by every member.** `roll` changes the StatefulSet's image, so any member that restarts for another reason (eviction, node drain) comes back on the new image, out of order.
  That is how an `OnDelete` StatefulSet works, production's included; `status` shows which member runs what, and the production plan names the same risk.
- **Service-account tokens go to the copy.** `checks` logs in to the copy as `go-schwab-auth` and as `schwab-ddowell`'s `default` account, and External Secrets does the same through its SecretStore.
  That is the path being rehearsed; the copy is production's own data and auth config, run inside the cluster.
- **The snapshot on a node's disk.** The restore Job keeps the snapshot in a disk-backed `emptyDir` until the Job's pod is removed.
  It is encrypted by OpenBao's barrier, the same as the copy in MinIO; a memory-backed volume would count against the restore container's 128Mi limit.
- **What the test can show.** `scripts/ci-tests/openbao-rehearsal-test.sh` runs the script against a fake `kubectl`: it proves what the script applies, refuses and deletes, not that the Jobs' shell bodies work against a real OpenBao.
  The rehearsal itself is that evidence.
- **Names and labels stand for ownership.** The kit takes the `openbao-rehearsal` namespace with its label as its own, and `unseal` acts on the members `openbao-rh-0` to `-2` in it.
  A look-alike would need someone with rights to create namespaces and StatefulSets, who already holds more than the kit could protect; on this cluster that is the operator or a co-admin.
- **`down` deletes the whole namespace.** Anything someone else put in `openbao-rehearsal` goes with it; the namespace exists only for the rehearsal.
- **The restore's proof.** The restore Job's check (its own root token gone) shows the store was replaced, not by what.
  That the snapshot is production's is shown after unseal: production's key opens it, and `checks` reads the refresh-token record that only production holds.
- **Endpoint names.** The script trusts the Services and DNS inside `openbao-rehearsal`; it checks the namespace carries its label, not each Service's selector.
  Anyone able to change Services there can already change the pods.
