# Cut off a stolen Schwab login

For an order you did not place, or a break-in on any machine or pod that can read the Schwab login.
Work from the top. Step 1 needs only a phone.

Two things can tell you of an order: our Discord message, which is silent while home is down, and Schwab's own order alerts, which are not. Keep Schwab's on.

What was stolen is the app's login, not your Schwab password.
It can read the account and place orders until it ends: 7 days after it was made, unless something below ends it sooner.
The app's key and secret cannot be changed, so the login itself has to die.

## 1. Schwab, now

1. Call Schwab, on the number its own site or app shows. Say that a connected app's login was stolen and is placing orders that are not yours.
   Ask them to stop trading and transfers on the account, and to end the connected app's access.
2. While you wait, sign in at schwab.com or in Schwab's app, typed by hand and not from a message's link. Cancel every open order you did not place.
3. Do not hang up before they say that the stop is in place. Keep it until step 5 (case B) or step 2 (case A) says that it can end.

## 2. What was broken into?

A new login is stored where the old one was. Whoever can still read that place gets the new one too, so find the place first.

**Only one pod in `schwab-ddowell`, and it is not `go-schwab-auth` or `token-expiration-watcher`: go to B.**

**Anything else, or you cannot tell: go to A.** That is any machine of the cluster, at home or at Oracle, those two pods, a pod anywhere else, and your own computer.
Every machine holds the token that joins machines to the cluster, and that token gives full control of it ([K3s](https://docs.k3s.io/cli/token)). Those two pods may write the login, so they can read a new one too.

### A. The whole cluster

1. **Do not log in to Schwab again.** They could read the new login as well.
2. Keep Schwab's stop on trading. It is what protects the account now.
3. At Schwab, look for Third Party Access and remove our app if it is listed. Not tried: we do not know that it ends the login. The feed stops, which does not matter now.
4. Turn off the machine that was broken into. An Oracle one: in Oracle's console, Compute, then Instances, then stop.
5. Rebuild the cluster before you log in again: new machines from clean images, and every secret changed, the join token (`vault_k3s_token`) included. Changing the secrets alone is not enough, because whatever was left running reads the new ones.
   The setup playbooks show OpenBao's new admin token on the screen and give each new account a first password that is no secret. So before you log in to Schwab: clear that output, then change every OpenBao account's password with `python3 scripts/openbao/secret.py password <account>`, run once for each name under `managed_users` in `ansible/inventory/group_vars/all/vars.yml`.
   Each run must end with `ALL DONE`. It also ends every person's sign-in to OpenBao itself, so sign in again only after the last account. For `ci`, add `--generate`: nobody signs in to OpenBao with it.
   Five minutes after the last one, run it once more for any of them: a browser sign-in that was under way can finish until then.
6. The stop can end when Schwab confirms that the app's access is gone, or 7 days after the last login was made; in both cases wait 30 minutes more, for the access tokens it gave out. Do not go by step 5 in this case, before the rebuild or after it: a broken-into cluster can answer anything, and a rebuilt one no longer knows the stolen login.

### B. One pod

1. Stop it for good. In its chart, set its replicas to 0, or `suspend: true` for a scheduled job, and merge.
   Then look until no pod of it is listed. A scheduled job leaves finished pods behind, and their keys work while they are listed: delete its Jobs, the finished ones too.

   ```bash
   kubectl -n schwab-ddowell get pods,jobs,cronjobs
   ```

2. Take away the right to read the login, and end every OpenBao token already given out: a thief can stretch a stolen one to weeks.
   This asks for the Ansible vault password, and passes OpenBao's admin token on without showing it.
   It needs a kubeconfig that may run commands in `openbao`, and runs from a checkout of this repo:

   ```bash
   ansible-vault view ansible/inventory/group_vars/all/vault.yml | sed -n 's/^vault_openbao_root_token: *//p' | tr -d "\"'" | kubectl -n openbao exec -i openbao-0 -- sh -c 'read -r BAO_TOKEN; export BAO_TOKEN; bao delete auth/kubernetes/role/schwab-ddowell-role && bao token revoke -mode=path auth/kubernetes && echo BOTH DONE'
   ```

   **Go on only when it ends with `BOTH DONE`.** With any other answer a thief can still read the login: do not log in, and run it again. If it keeps failing, go to A.
   Our services log in to OpenBao again by themselves when a token is refused, except the feed and the other readers in `schwab-ddowell`, which stop getting secrets. The login page still works, through a role of its own.
3. Look once more that no pod of it is listed, running or finished. If it came back, or you are not sure, go to A.
4. Do step 3 now, which ends the stolen login.
5. Put the role back with `ansible/playbooks/openbao-only.yml`. The feed takes the new login at its next renewal.
   If the feed was the pod you stopped, start it again only from a release you trust.

## 3. Log in to Schwab again

Not in case A until the cluster is rebuilt.

Open <https://schwab-auth.chalupatech.com/auth/start?registration=ddowell-individual> and log in as every week.
Check that it was stored; both lines must have the time of your login, in UTC:

```bash
kubectl -n schwab-ddowell logs -l app=go-schwab-auth --tail=-1 --since=1h | grep -E "new token received|token written to vault"
```

If a line is missing or older, the new login was not stored, although the page may have said it worked. Look for `failed to write token to vault` in the same log, and log in again once OpenBao answers.

Once the role is there, the feed takes the new login by itself within 30 minutes. Again both lines, with a time after your login:

```bash
kubectl -n schwab-ddowell logs -l app=go-schwab-feed --tail=-1 --since=35m | grep -E "read refresh token from vault|access token refreshed"
```

If the first is missing after 35 minutes, the feed cannot read the new login: check that the role from step 2 is back. The account is not less safe for it.

## 4. Read what happened

At Schwab, not in our database, from the day the break-in could have begun:

- orders, filled and cancelled
- transfers and withdrawals
- linked bank accounts, contact details and alert settings

Tell Schwab about each one that is not yours.

## 5. Check that the old login is dead

`k8s/apps/schwab/go-schwab-auth/jobs/old-login-check.yaml` tries every other login stored in the last 8 days, beside the current one. It never prints a login.
Only for case B. Run it after the last new login, from a checkout of this repo. It needs the role from step 2, so put that back first.

```bash
sed -e 's/name: schwab-old-login-check$/&-previous/' -e 's/value: watch/value: previous/' k8s/apps/schwab/go-schwab-auth/jobs/old-login-check.yaml | kubectl -n schwab-ddowell create -f -
kubectl -n schwab-ddowell logs -f job/schwab-old-login-check-previous
```

It takes about 3 minutes. Read its last line; the `RESULT` lines above it say why, one login at a time.

- **`VERDICT: ALL DEAD but the current login, first stored at ...`:** that time, in UTC, must be your last step 3.
  If it is, wait 30 more minutes, for the access tokens the old logins gave out, and then Schwab's stop can end.
  If it is older, the current login may be the stolen one: keep the stop, do step 3 again, and then this again.
- **`THE NEW LOGIN IS REFUSED`:** do step 3 again, and then this again.
- **Anything else, or no `VERDICT` line at all:** count the old login as alive. Keep the stop, tell Schwab if a login is `STILL ALIVE`, and run it again later.
  If this goes on, the stop can end 7 days and 30 minutes after the last login that could have been stolen was made.

To run it again, first delete the finished Job: `kubectl -n schwab-ddowell delete job schwab-old-login-check-previous`

## What we measured

| Action | Ends the old login? | How we know |
|---|---|---|
| A new login | yes | tried once, on December 28, 2026: refused 3 times out of 3, less than 8 hours after the new login, while the new one was accepted. How much sooner it ended is not known |
| Removing the app's access at Schwab | not tried (phase 193) | |
| Waiting | yes, after 7 days | Schwab's limit for a login |

A new login does not end an access token the old one already gave out. Schwab makes those for 30 minutes; one still worked 24 minutes after the new login.
