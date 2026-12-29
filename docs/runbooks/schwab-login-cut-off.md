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
3. Do not hang up before they say that the stop is in place. Keep it until step 5 says that the old login is dead.

## 2. What was broken into?

A new login is stored where the old one was. Whoever can still read that place gets the new one too, so find the place first.

**A machine of the cluster, the `go-schwab-auth` pod, or you cannot tell: go to A.**
Every machine, at home or at Oracle, holds the token that joins machines to the cluster, and that token gives full control of it ([K3s](https://docs.k3s.io/cli/token)).

**One other pod in `schwab-ddowell`, and nothing else: go to B.**

### A. The whole cluster

1. **Do not log in to Schwab again.** They could read the new login as well.
2. Keep Schwab's stop on trading. It is what protects the account now.
3. At Schwab, look for Third Party Access and remove our app if it is listed. Not tried: we do not know that it ends the login. The feed stops, which does not matter now.
4. Turn off the machine that was broken into. An Oracle one: in Oracle's console, Compute, then Instances, then stop.
5. The old login ends by itself 7 days after it was made. Log in again only on a cluster you trust: rebuilt, or with every secret on it changed, the join token (`vault_k3s_token`) included.

### B. One pod

1. Stop the pod for good: set its replicas to 0 in its chart, and merge.
2. Take away the right to read the login. This asks for the Ansible vault password, and passes OpenBao's admin token on without showing it.
   It needs a kubeconfig that may run commands in `openbao`, and runs from a checkout of this repo:

   ```bash
   ansible-vault view ansible/inventory/group_vars/all/vault.yml | sed -n 's/^vault_openbao_root_token: *//p' | tr -d "\"'" | kubectl -n openbao exec -i openbao-0 -- sh -c 'read -r BAO_TOKEN; export BAO_TOKEN; bao delete auth/kubernetes/role/schwab-ddowell-role'
   ```

   The feed and every other reader in `schwab-ddowell` stop getting secrets. The login page still works, through a role of its own.
3. Do step 3 now, which ends the stolen login.
4. **Do step 3 again an hour later.** An OpenBao token the thief already holds can read for up to that hour, and cannot be renewed after the role is gone.
5. Only then put the role back, with `ansible/playbooks/openbao-only.yml`. The feed takes the new login at its next renewal.

## 3. Log in to Schwab again

Not in case A.

Open <https://schwab-auth.chalupatech.com/auth/start?registration=ddowell-individual> and log in as every week.
Check that it was stored; both lines must have the time of your login, in UTC:

```bash
kubectl -n schwab-ddowell logs -l app=go-schwab-auth --tail=-1 --since=1h | grep -E "new token received|token written to vault"
```

Once the role is there, the feed takes the new login by itself within 30 minutes. Again both lines, with a time after your login:

```bash
kubectl -n schwab-ddowell logs -l app=go-schwab-feed --tail=-1 --since=35m | grep -E "read refresh token from vault|access token refreshed"
```

## 4. Read what happened

At Schwab, not in our database, from the day the break-in could have begun:

- orders, filled and cancelled
- transfers and withdrawals
- linked bank accounts, contact details and alert settings

Tell Schwab about each one that is not yours.

## 5. Check that the old login is dead

`k8s/apps/schwab/go-schwab-auth/jobs/old-login-check.yaml` tries every earlier login that has not run out, beside the current one. It never prints a login.
Run it after the last new login, from a checkout of this repo. It needs the role from step 2, so in case B put that back first.

```bash
sed -e 's/name: schwab-old-login-check$/&-previous/' -e 's/value: watch/value: previous/' k8s/apps/schwab/go-schwab-auth/jobs/old-login-check.yaml | kubectl -n schwab-ddowell create -f -
kubectl -n schwab-ddowell logs -f job/schwab-old-login-check-previous
```

It takes about 3 minutes. Read the lines that start with `RESULT`; the lines above them say when each login was made, in UTC.

- **Every earlier login `is DEAD`:** wait 30 more minutes, for the access tokens they gave out, and then Schwab's stop can end.
- **One `is STILL ALIVE`:** tell Schwab, keep the stop, and run it again later.
- **`NO VERDICT` or `NOT COMPLETE`:** not every login was tried. Count the old one as alive, and run it again.
- **`THE NEW LOGIN IS REFUSED`:** do step 3 again.

To run it again, first delete the finished Job: `kubectl -n schwab-ddowell delete job schwab-old-login-check-previous`

## What we measured

| Action | Ends the old login? | How we know |
|---|---|---|
| A new login | yes | tried once, on December 28, 2026: refused 3 times out of 3, less than 8 hours after the new login, while the new one was accepted. How much sooner it ended is not known |
| Removing the app's access at Schwab | not tried (phase 193) | |
| Waiting | yes, after 7 days | Schwab's limit for a login |

A new login does not end an access token the old one already gave out. Schwab makes those for 30 minutes; one still worked 24 minutes after the new login.
