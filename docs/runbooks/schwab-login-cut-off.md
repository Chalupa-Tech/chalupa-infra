# Cut off a stolen Schwab login

For an order you did not place, or a break-in on any machine that can read the Schwab login.
Work from the top. Everything in steps 1 and 3 works from a phone.

Two things can tell you of an order: our Discord message, which is silent while home is down, and Schwab's own order alerts, which are not. Keep Schwab's on.

What was stolen is the app's login, not your Schwab password.
It can read the account and place orders until it ends: 7 days after it was made, unless something below ends it sooner.
The app's key and secret cannot be changed, so the login itself has to die.

## What is known to end the old login

| Action | Ends the old login? | Measured |
|---|---|---|
| A new login (step 3) | yes | refused when first tried, less than 8 hours after the new login (December 28, 2026); how much sooner it ended is not known |
| Removing the app's access at Schwab | not tried, phase 193 | |
| Waiting | yes, 7 days after it was made | |

A new login does not end an access token already given out: that one works until 30 minutes after it was made.
Measured on the same day: one still worked 24 minutes after the new login.
So whoever has one can still place orders for up to 30 minutes after step 3.

## 1. Schwab, now

1. Sign in at schwab.com or in Schwab's app, typed by hand and not from a message's link.
2. Look at the orders. Cancel every open one you did not place.
3. Call Schwab, on the number its own site or app shows. Say that a connected app's login was stolen and orders are not yours, and ask them to stop trading and transfers on the account.

**Orders still appearing?** Do step 3 at once, then step 2, then step 3 again.

## 2. Close the hole

A new login is stored where the old one was, so whoever can still read that place gets the new one too.

- **An Oracle machine was broken into:** in Oracle's console, open Compute, then Instances, and stop it.
  Then remove it from the cluster: `kubectl delete node <name>`.
  It also knew the token that lets a machine join. That can wait until the login is dead: `k3s token rotate` on a control plane, then every node restarts with the new token ([K3s](https://docs.k3s.io/cli/token)). Keep the old token: older etcd snapshots need it.
- **A pod or the cluster was broken into:** take away the right to read the login.
  `bao delete auth/kubernetes/role/schwab-ddowell-role`
  The feed and every other reader in `schwab-ddowell` stop getting secrets; the login page in step 3 still works, through a role of its own.
  Once the hole is closed, `ansible/playbooks/openbao-only.yml` puts the role back, and only then does the feed take the new login.
- **You cannot tell:** treat it as the cluster.

## 3. Log in to Schwab again

Open <https://schwab-auth.chalupatech.com/auth/start?registration=ddowell-individual> and log in as every week.

The feed takes the new login by itself at its next renewal, within 30 minutes.
To check: `kubectl -n schwab-ddowell logs -l app=go-schwab-feed --since=35m | grep "access token refreshed"`

## 4. Read what happened

At Schwab, not in our database, from the day the break-in could have begun:

- orders, filled and cancelled
- transfers and withdrawals
- linked bank accounts, contact details and alert settings

Tell Schwab about each one that is not yours.

## 5. Check that the old login is dead

`k8s/apps/schwab/go-schwab-auth/jobs/old-login-check.yaml` can try the login stored before the current one, beside the current one, and prints only accepted or refused.
Run it after step 3, from a checkout of this repo, once the role from step 2 is back:

```bash
sed -e 's/name: schwab-old-login-check$/&-previous/' -e 's/value: watch/value: previous/' k8s/apps/schwab/go-schwab-auth/jobs/old-login-check.yaml | kubectl -n schwab-ddowell create -f -
kubectl -n schwab-ddowell logs -f job/schwab-old-login-check-previous
```

- `old login REFUSED` with `new login accepted`: the old login is dead.
- `old login accepted`: it is still alive. Tell Schwab so, and run the check again later.
- `THE NEW LOGIN IS REFUSED`: do step 3 again.

To run it again, first delete the finished Job: `kubectl -n schwab-ddowell delete job schwab-old-login-check-previous`
It knows only the login just before the current one, so after two new logins it no longer tries the stolen one.
