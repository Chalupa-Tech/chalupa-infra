# Runbook: getting into oracle2

`oracle2` accepts nothing from the public internet, SSH included.
There are two private ways in, with no part in common but `oracle2` itself, and a third that is opened on Oracle's website when both are gone.

This repo is public, so no address is written here.
`oracle2`'s private address is `k3s_node_ip` in `ansible/inventory/host_vars/oracle2/k3s.yml`, shown below as `<private>`; its public one is on Oracle's website.

| Way in | Needs | Gone when |
|---|---|---|
| Tailscale | `oracle2` can reach the internet, and Tailscale's service works | Tailscale is down, or its login on `oracle2` is revoked |
| WireGuard, through `oracle1` | `dpi2`, `oracle1` and the tunnel between them | `oracle1` or the home site is down |
| Public SSH, reopened | a login to Oracle's website | nobody can log in there |

## The two private ways

The login is `ubuntu`, as on `oracle1`: it has the SSH key the machine was created with.

Tailscale:

```bash
ssh ubuntu@oracle2.tailbecff0.ts.net
```

WireGuard, from the home network, with `dpi2` as the step in between:

```bash
ssh -J ddowell@<dpi2's home address> ubuntu@<private>
```

With `dpi2`'s Tailscale name in that command, only the second half avoids Tailscale.
Use its home address (`host_vars/dpi2/k3s.yml`) when Tailscale is what is broken.

## Reopen public SSH on Oracle's website

Only when both private ways fail.
The security group `oracle2-ssh` is attached to `oracle2` for this and has no rules: adding one opens SSH, deleting it closes SSH.
Nothing on the machine refuses SSH, so that one rule is enough.
Oracle's rules are code, in `terraform/oracle` of chalupa-fw-infra, and a daily check there fails while a rule added by hand stands: delete the rule and it passes again.

1. Find your own public address: open `https://ifconfig.me` on the machine you will connect from.
2. Sign in to Oracle's website, in the region `oracle2` is in.
3. Menu, **Networking**, **Virtual cloud networks**, then the network that `oracle2` is in.
4. **Network Security Groups**, then `oracle2-ssh`.
5. Add a rule: direction **Ingress**, source type **CIDR**, source `<your address>/32`, protocol **TCP**, destination port **22**.
   Never `0.0.0.0/0`.
6. `ssh ubuntu@<public address>`. The address is on the instance's page, and changes if the machine is made again.

Close it again before the end of the sitting, whether or not a private way works by then; opening it again takes a minute:

1. From the address the rule names, and not over Tailscale, `nc -vz -w 5 <public address> 22` should succeed.
   If it does not, step 3 proves nothing and the website alone shows that it is closed.
2. Delete that rule, whatever step 1 said, from `oracle2-ssh`. Leave the group attached, and read on the website that it has no rules.
3. Run the command of step 1 again from the same place: now it must time out.
   An open SSH session goes on after the rule is gone, so this check is the proof, not the session.

If SSH still does not answer with the rule in place, read the rules again before anything else:

- the group is attached to `oracle2`'s network interface (**Compute**, **Instances**, `oracle2`, **Attached VNICs**);
- the source is the address you connect from now;
- then the machine itself is the problem: use the serial console.

## The serial console

For a machine that no longer answers on any network.

1. **Compute**, **Instances**, `oracle2`, **Console connection**, **Launch Cloud Shell connection**.
2. The machine's output appears at the bottom of the page. Signing in there needs a user **with a password**; an SSH key does not work.
   No user on our machines has one unless somebody set it (`sudo passwd <user>`, kept in a password manager).
3. Leave with `~.`

Without a password it still shows the boot messages, and **Reboot** on the instance's page still works.
If SSH itself is broken and no user has a password, put a new system on the machine: **More actions**, **Replace boot volume**, an Ubuntu 24.04 image, and keep the old volume.
If the website does not let you, as on 2027-01-01, terminate `oracle2`, keeping its boot volume, and create it anew: the same name, shape, subnet and SSH key, Ubuntu 24.04 for ARM, and the private address in `host_vars/oracle2/k3s.yml`.
The free allowance has no room for both, and Oracle may have no free machine at that moment.
A new machine has a new network interface: attach `oracle2-ssh` to it by a change to `terraform/oracle` in chalupa-fw-infra, and read every rule that reaches it.
Then join it again, its old entries in the cluster and in Tailscale taken away first (`docs/adr/007-cross-site-wireguard-routing.md`, "A node behind oracle1").
What exists only on `oracle2` is what it has buffered and home has not copied yet; the old volume still has it.

## Check both private ways

After a change to Tailscale, the tunnels, Oracle's rules or the machine's system.
Keep one SSH session to `oracle2` open throughout.

1. The Tailscale login has no end date. On `oracle2`, this must print `Running None`:

   ```bash
   tailscale status --json | python3 -c 'import json,sys; d=json.load(sys.stdin); print(d["BackendState"], d["Self"].get("KeyExpiry"))'
   ```

   In Tailscale's admin console the machine also says "Expiry disabled".

2. WireGuard alone. On `oracle2`, stop Tailscale with a timer that starts it again after ten minutes:

   ```bash
   sudo systemd-run --on-active=10min --unit=tailscale-back systemctl start tailscaled && sudo systemctl stop tailscaled
   ```

   On `oracle1`, watch the tunnel: `sudo tcpdump -ni wg0 -c 5 "tcp port 22 and host <private>"`.
   On `dpi2`, `ip route get <private>` must say `dev wg0`.
   Then log in with the very command of "The two private ways", `dpi2`'s home address in it.
   On `oracle2`, `echo $SSH_CONNECTION` starts with `dpi2`'s address inside the tunnel, not its home address.
   The capture must show the login. Without it, the login may have gone another way.

3. Reboot `oracle2`, and repeat both logins.

## What keeps it closed

The rules are changed in `terraform/oracle` of chalupa-fw-infra, not on the website.
Oracle lets a packet in when **any** rule of the subnet's security list **or** of the machine's own groups allows it.
`oracle2` shares its subnet with `oracle1`, so a public rule in the subnet's list opens both.

- The subnet's list has no rule with a public source but ICMP type 3 code 4 (a router saying that a packet is too large), which answers nobody.
- `oracle1`'s public rule, for its tunnels, is in a group attached to `oracle1` alone.
- `oracle2` accepts the private networks: its own subnet, the tunnel network and the two homes.
- `oracle2-ssh` is empty.

Check it after every change to these rules, and after a machine is made again:

1. Read every ingress rule that reaches `oracle2`, IPv4 and IPv6: the subnet's security lists, and each group on its network interface.
   Any public source other than the ICMP one is a mistake.
   For UDP this reading is the only proof: WireGuard and Tailscale answer no stranger, so a scan cannot tell an open port from a closed one.
2. Scan it from a machine outside all our networks and not on Tailscale: `nmap -Pn -p- <public address>` must show no open port, and the same with `-sU -p 111,41641,51820,51821` (it needs `sudo`) none that is `open`; `open|filtered` means no answer.
   If the machine has a public IPv6 address, scan that too, with `-6`.
