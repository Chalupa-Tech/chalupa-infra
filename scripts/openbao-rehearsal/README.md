# OpenBao upgrade rehearsal

A throwaway copy of OpenBao, restored from a Raft snapshot, taken through the upgrade before production is (chalupa-brain platform phase-135; the path and the risks are in `workstreams/platform/briefs/2026-12-openbao-2-7-upgrade.md` there).

The copy is release `openbao-rh` in namespace `openbao-rehearsal`, from the same chart and version as `k8s/platform/openbao`, with production's server config and the addresses renamed (`values.yaml`).
It has no ingress, no UI and no agent injector.
It holds a copy of every production secret while it runs, so it comes down at the end of the rehearsal, whatever the result.

`rehearse.sh` runs one phase at a time; every phase that writes to the cluster is the operator's to run, or the session's with the operator's yes.
Unsealing needs production's unseal key, so it is always the operator's, with the unseal playbook.
Nothing in the script reads or prints a production key or token.

## Before

- No other session is restarting a shared stateful piece (the database, its operator, K3s, OpenBao, Longhorn, NATS).
- `bin/brain health` shows nothing critical.
- Expect `KubePodNotReady` for `openbao-rehearsal` while its members are sealed; nothing pages for OpenBao's own metrics.

## Steps

Each command runs from the chalupa-infra checkout that holds this directory.

1. **Up.** `scripts/openbao-rehearsal/rehearse.sh up`
   Three members on 2.3.1, uninitialized and sealed.
2. **Restore.** `scripts/openbao-rehearsal/rehearse.sh restore`
   The newest snapshot in MinIO (`openbao-snapshots`) goes into `openbao-rh-0`; the log names it, and the rollback drill (step 7) reuses that name.
   If the snapshot key cannot list or read the bucket, run it again with `SOURCE=live`, which takes a fresh snapshot of production instead.
3. **Unseal (operator).** From `ansible/`:
   `ansible-playbook playbooks/openbao-unseal.yml -e openbao_namespace=openbao-rehearsal -e openbao_release=openbao-rh --ask-vault-pass`
   It unseals `openbao-rh-0` and joins and unseals the other two.
   Then confirm the copy issues no leases to anything outside it: through `kubectl -n openbao-rehearsal port-forward svc/openbao-rh 18200:8200`, `BAO_ADDR=http://127.0.0.1:18200 bao login -method=userpass username=ddowell` and `BAO_ADDR=http://127.0.0.1:18200 bao secrets list`.
   Only `kv` mounts (and the built-in `cubbyhole`, `identity`, `sys`) are expected; any engine that issues credentials elsewhere (database, cloud, PKI) means stop and run `down`.
4. **Baseline on 2.3.1.** `scripts/openbao-rehearsal/rehearse.sh checks service`
   Must print `checks (service): PASS`.
5. **Roll the standbys, one at a time.** `scripts/openbao-rehearsal/rehearse.sh status` names the active member; for each standby in turn:
   - `scripts/openbao-rehearsal/rehearse.sh roll openbao-rh-1 2.7.3@sha256:ba4b133eb9586630024e71a617e66f37f29cc3534cdd46a6233e098ceded8dc9` (the member named by status)
   - unseal (operator), as in step 3;
   - `scripts/openbao-rehearsal/rehearse.sh checks openbao-rh-1`: login, write and read through a 2.7.3 standby while the active member is 2.3.1, the mixed-version forwarding the brief grades low.
   Do not run `checks service` while a member is sealed: the chart publishes not-ready addresses, so the Service still sends requests to a sealed member.
6. **Roll the active member last.** The same `roll`, unseal and `checks service`; `roll` refuses the active member while a standby is on another image.
   `status` must then show `version=2.7.3` on all three, one of them active.
7. **Rollback drill.** Going back is a restore onto the old version, not an image change (brief, C2):
   `scripts/openbao-rehearsal/rehearse.sh down`, `scripts/openbao-rehearsal/rehearse.sh up`, `SNAPSHOT=<the name from step 2> scripts/openbao-rehearsal/rehearse.sh restore`, unseal, `checks service`.
   Time it from `down` to PASS: it is the production plan's way back.
8. **Down.** `scripts/openbao-rehearsal/rehearse.sh down`
   Deletes the namespace with its volumes, the ClusterRoleBinding, the check objects in `schwab-ddowell` and the restore Jobs in `openbao`.

## What passes

Every `checks` run prints PASS, at 2.3.1, in the mixed state through each upgraded standby, and at 2.7.3; the rollback drill ends in PASS.
Any FAIL stops the rehearsal, and production is not upgraded (phase-135's stop conditions).

## What `checks` covers

- go-schwab-auth's path: a Kubernetes login as `go-schwab-auth` with `schwab-ddowell-auth-role`, the refresh-token record's version, and a write and read back of `secret/schwab-ddowell/rehearsal-check` (on the copy only).
- An app's read path: a login as `schwab-ddowell`'s `default` account with `schwab-ddowell-role`, reading the marker and the app's own secret path.
- External Secrets: a SecretStore and ExternalSecret in `schwab-ddowell` against the target, synced to a Secret that must hold the marker.
- The OIDC provider: its discovery document and keys.
  A full browser login is not covered: the copy's OIDC config names production's hostname.
