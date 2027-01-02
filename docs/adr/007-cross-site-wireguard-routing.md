# ADR-007: Cross-Site WireGuard Routing

## Status

Accepted (temporary workaround in place, permanent fix pending)

## Context

The K3s cluster spans three physical sites:

- **site_dustin** (192.168.2.0/24): dpi1, dpi2, dpi3, fw1
- **site_tayven** (192.168.1.0/24): tpi1, tpi2, tpi3
- **site_oracle** (10.0.0.0/24): oracle1, oracle2

After migrating from Tailscale CNI to flannel with `wireguard-native` backend (phase 7),
flannel-wg auto-detects each node's physical LAN IP for WireGuard peer endpoints. These
IPs are only routable within a single site — cross-site flannel-wg handshakes fail because
the routers don't forward UDP 51820.

## Decision

### Permanent fix (pending router access)

Forward **UDP 51820** at both site routers:

- **Dustin router** → 192.168.2.24 (dpi2)
- **Tayven router** → 192.168.1.125 (tpi1)

This lets flannel-wg's per-node WireGuard tunnels work directly across sites.
No gateway, no double encapsulation, no additional software.

### Temporary workaround (current)

**wg0 site-to-site tunnels** between the gateway nodes, on port 51821 (dpi3: 51823).

**Topology: one direct tunnel per pair of sites, and dpi3 with its own (fw-infra phase 13)**

```
        oracle1 ◄────────wg0────────► tpi1
         ▲   ▲                        ▲  ▲
         │   └────────────┐  ┌────────┘  │
         │ wg0            │  │       wg0 │
         ▼                ▼  ▼           ▼
        dpi3              dpi2  ◄── LAN ── dpi1, fw1
     (itself only)    (the site's gateway)
```

| From, to | dpi2 peer | dpi3 peer | oracle1 peer | tpi1 peer |
|------|------|------|------|------|
| dpi2 | | LAN | 10.100.0.3/32, 10.0.0.0/24 | 10.100.0.2/32, 192.168.1.0/24 |
| dpi3 | LAN | | 10.100.0.3/32, 10.0.0.0/24 | 10.100.0.2/32, 192.168.1.0/24 |
| oracle1 | 10.100.0.1/32, 192.168.2.0/24 | 10.100.0.4/32, 192.168.2.250/32 | | 10.100.0.2/32, 192.168.1.0/24 |
| tpi1 | 10.100.0.1/32, 192.168.2.0/24 | 10.100.0.4/32, 192.168.2.250/32 | 10.100.0.3/32, 10.0.0.0/24 | |

- **Why dpi3 has its own.** etcd votes on dpi2, dpi3 and oracle1, and OpenBao on dpi2, dpi3 and tpi1.
  With every tunnel on dpi2, losing that one machine also cut dpi3 off from the third vote, so both lost quorum.
- **How.** WireGuard picks the peer with the longest matching AllowedIPs, so dpi3's `/32`s win over dpi2's `/24` on oracle1 and tpi1.
  On dpi3, wg0's routes (metric 0) win over the ones via dpi2 (metric 100).
- **Endpoints.** The Dustin router forwards UDP 51821 to dpi2 and UDP 51823 to dpi3, each to the same port on the node.
  The numbers must match (`tests/test_mesh.py` checks it): with both gateways listening on 51821, the router rewrote the port of one of them, and the far end followed to a port that leads nowhere (2026-12-21 and 2026-12-23).
  oracle1 has a public address, and a security group of its own admits UDP 51821 from any source.
  Not the security list of its subnet, which would open the port on oracle2 too (`docs/runbooks/oracle2-ssh-access.md`).
  Any source, because the tayven address changes; WireGuard answers no one without a listed key.
  tpi1 is behind the tayven router, which forwards no port to wg0, so it initiates all three of its tunnels; PersistentKeepalive keeps the NAT mappings open.
- **Certificates.** etcd refuses a peer whose address is not in its certificate, and dpi3 reaches oracle1 from 10.100.0.4.
  `k3s_config` adds `wg_tunnel_ip` to `tls-san`; K3s must restart on a new gateway that is a server before its wg0 comes up, and the role refuses to apply until the certificate lists the address.

**A node behind oracle1 (oracle2, fw-infra phase 17)**

oracle2 has no tunnel: like dpi1 at home, it sends the other sites' traffic to its site's gateway, oracle1 (10.0.0.229), and every gateway already sends 10.0.0.0/24 to oracle1.
It adds no site: losing oracle1 cuts oracle2 off.
Oracle's network stands between the two, unlike the switch at home, and needs three things on its website:

1. On oracle1's network interface, the source/destination check is off. With it on, Oracle drops every packet that oracle1 forwards.
2. In the subnet's route table, 192.168.1.0/24, 192.168.2.0/24 and 10.100.0.0/24 lead to oracle1's private address.
   This table is enough by itself: on 2027-01-01 oracle2 reached both homes with no route of its own, and also with the routes step 1 below puts on it.
3. Security rules that admit those three networks and 10.0.0.0/24 to oracle2, and 10.0.0.0/24 to oracle1. They apply between two machines of one subnet too.

Two checks first:

- **Oracle's rules.** Read every rule that reaches oracle2, in the subnet's list and in the machine's groups.
  The next step takes the host firewall's REJECT rules away, and from then on Oracle's rules alone decide what gets in, so no public source may be allowed but SSH for the join itself, and that from your own address alone (`<address>/32`, TCP 22, in the group `oracle2-ssh`).
- **The machine's identity.** `ansible.cfg` accepts any SSH host key, and the join sends a Tailscale key and the cluster's token.
  A new machine prints its key fingerprints to the console ("SSH HOST KEY FINGERPRINTS", in the console history on Oracle's website).
  Log in once by hand, compare before typing `yes`, and run the playbooks with `ANSIBLE_HOST_KEY_CHECKING=True`.

Then, with the public address while there is no other (`-e ansible_host=<public>`), from `ansible/`:

1. `ansible-playbook playbooks/wireguard.yml --limit oracle2`: the routes, `ping` (Oracle's small image has none), and Oracle's own REJECT rules out of the host firewall.
2. From oracle2, one address behind each tunnel and in each network must answer: `for a in 10.100.0.3 10.100.0.1 192.168.2.24 192.168.2.250 192.168.2.6 192.168.1.125; do ping -c 2 -W 3 $a >/dev/null && echo "$a ok" || echo "$a FAILS"; done`.
   Then one packet as large as the tunnel carries, to each home: `ping -M do -s 1392 -c 2 192.168.2.24` and the same to 192.168.1.125.
   With `-s 1472` oracle1 must answer `Frag needed and DF set (mtu = 1420)`: without that answer, a large transfer hangs while small ones work.
   Do not go on while one fails. This is the path of pods and nodes; the join itself goes over Tailscale, and the next step checks that before it installs K3s.
3. For a machine made again, first take its old entries away: `kubectl delete node oracle2` (K3s refuses the new one's password otherwise), and the old `oracle2` in Tailscale's admin console.
   Then `ansible-playbook playbooks/prepare-oracle-agent.yml --limit oracle2` (the hostname, the users, Tailscale, and a check that the cluster's name answers), then `ansible-playbook playbooks/bootstrap.yml --limit oracle2` (K3s).
   Run that second one over the Tailscale name, with `ansible_host` set to it and `ansible_ssh_common_args` to `-o HostKeyAlias=<public>`, so that the key you compared still counts: the first try on 2027-01-01 lost its connection when the home line dropped, and a connection over Tailscale outlives a switch of the line.
   Tailscale's sign-in needs a key in the environment variable `TS_JOIN_KEY`, made for this join in the admin console (Settings, Keys, "Generate auth key"): not reusable, 1 day, not ephemeral, with the tag `tag:k3-node`.
   Read it without echo, `read -rs TS_JOIN_KEY && export TS_JOIN_KEY`, run the first playbook, then `unset TS_JOIN_KEY`. Keep it nowhere: a saved key lives 90 days at most.
   Ansible's API client cannot make one, because Tailscale lets a client give only its own tags or tags that those own (tried 2027-01-01).
4. `kubectl wait --for=condition=Ready node/oracle2 --timeout=5m`: it has found the cluster by its Tailscale name.
   Ready says nothing about pod traffic, and `MeshPathDown` is blind to a path that never worked.
   So every other node must be listed, both ways, by `sum by (source_node, target_node) (increase(telemetry_mesh_probe_total{result="success", source_node="oracle2"}[5m])) > 0` and the same with `target_node="oracle2"`.
5. Close public SSH: prove both private ways in, a reboot between them included, then take the rule out of `oracle2-ssh` and check from that address that port 22 no longer answers.
   Read every rule that reaches oracle2 once more, and scan it from outside.
   `docs/runbooks/oracle2-ssh-access.md` has each step. If either private way fails, stop, and leave the rule while you mend it; if the sitting ends first, take it out, since the website opens it again in a minute.
6. Check what CI will need, since CI itself can only try from `main`: over the Tailscale name, `ci` has its key and may use sudo, and the machine carries the tag of the other nodes.
   `ssh ubuntu@oracle2.tailbecff0.ts.net "sudo cat /home/ci/.ssh/authorized_keys; sudo -u ci sudo -n true && echo sudo-ok; tailscale status --json --peers=false | grep -A2 Tags"`; compare the key with `ansible/ssh_keys/ci.pub`, and the tag must be `tag:k3-node`.
7. Merge the inventory only then, and watch the deploy run it starts: from that moment the nightly run, and every push that changes something Ansible applies to the nodes, include oracle2.
   That run is the first login by CI itself. As with any node, a failure on oracle2 leaves the other nodes done but skips docker1: mend it and run the workflow again.

Oracle's interfaces carry packets of 9000 bytes, so flannel takes 8920 there and 1420 elsewhere; TCP agrees on the smaller by itself.

**Adding a gateway or moving a path to another tunnel**

Run these in `ansible/`, over Tailscale, with every node Ready and etcd healthy.
"The gateways" are the new one and every one whose `wg_peers` changed; for dpi3 they were dpi3, oracle1 and tpi1.

1. On a new gateway that is a K3s server: `ansible-playbook playbooks/k3s-rolling-restart.yml --limit <node> -e k3s_restart_drain=false -e k3s_restart_reboot=false`.
2. Check from outside that each new endpoint's port reaches its gateway (the site router's forward, the OCI security list): send UDP from another site while something on the gateway listens, or tcpdump does.
3. `ansible-playbook playbooks/wireguard.yml --limit <the gateways> -e wg_gateway_apply=true -e wg_serial=<how many>`.
   All of them at once: while only one end has the new AllowedIPs the path is dead.
   Even so the moved paths, and everything else through a restarting wg0, are cut for some seconds, and for longer if the run fails half way.
   etcd and OpenBao keep their majority through that on dpi2 and dpi3, which reach each other over the LAN, so both must be up before the run, and neither may be restarted until it has passed.
   The run checks that for etcd; for OpenBao check that `openbao-0` and `openbao-2` are Ready (a sealed member is not).
   If one machine fails while the configs are written, none is started, but the others now hold a config that a reboot would start: run it again soon, or go back as in step 4, and reboot none of them before that.
   If one fails later, all stay reachable over Tailscale: run it again, or go back as in step 4.
   If the run then refuses because a gateway's wg0 is down, add every gateway it names (for oracle1 or tpi1 that includes dpi2) to `--limit` and raise `wg_serial` to match; one whose config is already right is not restarted.
   The majority is checked once, at the start. The writes take about a minute, and a server lost in that minute is not noticed before the tunnels restart.
   A dry run (`--check`) first needs `wireguard-tools` on a new gateway: `ansible <node> -b -m apt -a name=wireguard-tools`.
   Nothing is written unless every one of them is reachable and ready, and the run fails unless every peer answers through wg0, has shaken hands, and (between servers) serves etcd to the other.
4. To go back: on a gateway that had no wg0, `ansible <node> -m systemd -a "name=wg-quick@wg0 state=stopped enabled=false"`.
   On the others, from the commit before the change: `ansible-playbook playbooks/wireguard.yml --limit <those gateways> -e wg_gateway_apply=true`.
   Keep the limit: without it the run stops at the first node that is down, with some gateways on the old tunnels and some on the new.
   If one of those gateways is itself unreachable, leave it out of the limit and do it when it is back.
   Before this change the playbook did one host at a time, so the moved paths stay down until the last one is done.
   Then revert the change in the repo. Until that merges, a deploy stops at the gateway whose wg0 is down and does not start it.
   The old playbook also reported failed pings without failing, so check by hand: from dpi3, oracle1 and tpi1, `ping` the others' node addresses, and `kubectl get --raw /readyz/etcd` on each server.

**Changing a gateway's port or an endpoint**

`wg0` is reloaded, not restarted, when nothing but a `ListenPort`, an `Endpoint` or a `PersistentKeepalive` changed, so the tunnels keep running.
The other ends learn a new port from the gateway's next packet, 25 seconds at the latest.
For dpi3's move from 51821 behind forward 51822 to 51823:

1. On the router, add the forward UDP 51823 to 192.168.2.250 port 51823. Keep the old one.
   Check that it works before anything moves: `sudo tcpdump -ni any -c 1 udp dst port 51823` on dpi3 while oracle1 sends `echo x | nc -u -w1 73.95.229.48 51823`.
2. No other tunnel may be away from its endpoint: `wireguard_peer_endpoint_as_configured` is 1 everywhere but on the pair that moves, and `wireguard_check_last_run_timestamp_seconds` is under a minute old, or the first says nothing.
   A reload sets every endpoint of the file again, so on a gateway where a second tunnel has drifted it moves that one too.
3. dpi3 and tpi1 in one batch: `ansible-playbook playbooks/wireguard.yml --limit dpi3,tpi1 -e wg_gateway_apply=true -e wg_serial=2`.
   tpi1 is behind a NAT that lets in only the port it has sent to, so from dpi3's reload until tpi1's own the tunnel between them is dead; a run with one of them alone is refused.
   Before going on, `sudo wg show wg0` on dpi3 must show oracle1 and tpi1 with a handshake under two minutes old.
4. oracle1, which has a public address and follows dpi3 by itself: the same with `--limit oracle1` and no `wg_serial`.
   Right before it, `sudo wg show wg0 endpoints` on oracle1 must show dpi2 at 73.95.229.48:51821 and dpi3 at 73.95.229.48:51823.
   If either is at another address (the site is on its backup line), the run refuses: the reload would set both back at once, and oracle1 would lose both servers until their next packets.
   Wait until it is back, which is safe, since step 3 leaves every tunnel working.
5. A day later, remove the forward for 51822.

To go back at any step, put the old values back in the checkout (`git checkout <commit before the change> -- ansible/inventory/host_vars`) and run the same commands: a reload again, and the old forward still works.
oracle1 then sees dpi3 at port 51822 again before its own turn.
After step 5, first put that forward back (UDP 51822 to 192.168.2.250 port 51821).
This also brings back the port that two gateways share, so a tunnel can drift again until dpi3 moves; `wg-tunnel-check` repairs one that dies of it.
Going back is done when `wg show wg0` on tpi1 and oracle1 shows a handshake with dpi3 under two minutes old.
Do not run the whole commit from before the change: its role knows no reload and restarts wg0.

If only one of dpi3 and tpi1 took the change, run step 3 again with both: the one that is already right is left alone.
If the run ends with an address that "does not leave through wg0", a route is missing, which a reload does not put back: `sudo systemctl restart wg-quick@wg0` on that gateway.

**A server that is not advertised**

oracle1 votes in etcd but is not in the `kubernetes` endpoints (`k3s_api_advertised: false`), so no agent uses its API server.
When oracle1 loses the other two, its API server stays up and answers nothing, and K3s's agents only leave a server whose connection closes: on 2026-12-21 tpi1 stayed with it for 8 minutes and dropped out of the cluster.
`kubectl logs` and `exec` through `chalupa-oracle1` reach only oracle1's own pods; every other address leads to dpi2 or dpi3.
It takes effect when K3s restarts there: `ansible-playbook playbooks/k3s-rolling-restart.yml --limit oracle1 -e k3s_restart_drain=false -e k3s_restart_reboot=false`.

**A tunnel that repairs itself (fw-infra phase 19)**

WireGuard sends to the address a peer's last valid packet came from, so a port rewritten by the router between them sticks.
On 2026-12-21 `dpi2` ended up sending to `oracle1` at port 2451, and on 2026-12-23 `tpi1` to `dpi3` at `dpi2`'s port; both stayed dead until someone ran `wg set` by hand.

`wg-tunnel-check` runs on every gateway every 30 seconds.
When a peer with an `Endpoint` in `/etc/wireguard/wg0.conf` has had no handshake for 180 seconds, it sets that endpoint again.
180 seconds is WireGuard's own limit for using a session, so a tunnel that still works is never touched, whatever address it runs at.
It reads the file on the host, not the repo, sets nothing while that file is newer than the running `wg0`, and never starts an interface.
`journalctl -u wg-tunnel-check` shows each repair; the alerts are `WireGuardTunnelDown`, `WireGuardTunnelRepaired`, `WireGuardTunnelElsewhere` and `WireGuardCheckStopped`.
`WireGuardTunnelRepaired` is not sent to Discord; `bin/brain health` shows it.
To stop it while working on a tunnel by hand: `sudo systemctl stop wg-tunnel-check.timer wg-tunnel-check.service`, and `start` the timer afterwards.

CI cannot reach `tpi1`, so a change to the check needs a run by hand there: `ansible-playbook playbooks/wireguard.yml --limit tpi1`.

**A tunnel stuck on a site's backup internet line**

The Dustin router fails over to a second line, and a tunnel that moved there does not come back by itself: its keepalive every 25 s keeps the router's record of the connection alive (seen 2026-12-18, unplugging the second line for two minutes did not clear it).
`WireGuardTunnelElsewhere` fires after 30 minutes there.
On oracle1, `sudo wg show wg0 endpoints` shows which address each peer comes from.
To move it back, let oracle1 call the main address from another port, wait ten minutes for the router to forget the old record, and return; nothing is written to disk.
For those ten minutes oracle1 has no tunnel to tpi1, which dials the usual port from behind a NAT:

```bash
sudo wg set wg0 listen-port 51831 && sudo wg set wg0 peer '<dpi2 public key>' endpoint 73.95.229.48:51821
# ten minutes later
sudo wg set wg0 listen-port 51821 && sudo wg set wg0 peer '<dpi2 public key>' endpoint 73.95.229.48:51821
```

### When to remove the workaround

**Step 1, the direct oracle1 to tpi1 tunnel:** done in fw-infra phase 13, without a port forward at tayven, since tpi1 initiates.

**Step 2 — When both routers forward UDP 51820 (flannel-wg):**

Remove the wg0 tunnel entirely.
First move oracle1 off it: its node address, and so its etcd peer address, is 10.100.0.3 (`host_vars/oracle1/k3s.yml`), which exists only on wg0.
Stopping wg0 before oracle1 has rejoined under another address takes it out of the cluster and leaves etcd with two of three votes.

1. Stop wg0: `ansible wg_gateways -m systemd -a "name=wg-quick@wg0 state=stopped enabled=false"`
2. Remove the cross-site routes that `client.yml` put in NetworkManager or systemd-networkd on every node that is not its site's gateway
3. Remove the dustin router forwards for UDP 51821 and 51823
4. Restart K3s on the servers, one at a time, to reset flannel-wg peer endpoints: `ansible-playbook playbooks/k3s-rolling-restart.yml --limit <node> -e k3s_restart_drain=false -e k3s_restart_reboot=false`, and the next only when etcd has all three members again

## Alternatives considered

- **flannel-iface: tailscale0** — Forces flannel-wg to use Tailscale IPs. Works without
  router changes but creates WireGuard-over-WireGuard for ALL traffic (same-site included).
  Rejected as permanent overhead for a routing problem.

- **Kilo CNI** — Purpose-built for multi-site K8s with WireGuard NAT traversal. Would
  require another CNI migration. Rejected as unnecessary — flannel-wg works once ports
  are forwarded.

- **Tailscale subnet routing** — Advertise site subnets via Tailscale. Still routes
  through Tailscale's WireGuard. Same overhead concern as flannel-iface.

## Troubleshooting: Non-gateway routes missing

### Symptoms

- Cross-site pod network unreachable from nodes that use their site's gateway (dpi1, fw1)
- `ip route` on affected nodes shows only default + local subnet — no 192.168.1.0/24, 10.0.0.0/24, 10.100.0.0/24 entries
- wg0 tunnel on gateway nodes (dpi2, dpi3, tpi1, oracle1) shows healthy handshakes
- Pods on affected nodes can't reach pods on the other site (openbao raft join fails, NATS JetStream unavailable, etc.)

### Diagnosis

```bash
# From affected node (or via kubectl debug pod with hostNetwork + nsenter):
systemctl status wg-static-routes.service
journalctl -u wg-static-routes.service --no-pager
ip route | grep -E '192\.168\.1|10\.0\.0|10\.100\.0'
ping -c2 -W2 <wg_local_gateway>   # 192.168.2.24 for site_dustin, 192.168.1.125 for site_tayven
```

### Root cause (2026-04-10 incident)

Both dpi1 and dpi3 rebooted on 2026-04-10 ~05:25 UTC. The `wg-static-routes.service` runs `After=network-online.target`, but NetworkManager's DHCP takes ~40s to assign an IP. At service start, `eth0` had no address → the gateway wasn't in any connected subnet → `ip route replace` failed with `Error: Nexthop has invalid gateway`. The `Type=oneshot` service had no retry mechanism, so routes were permanently absent until manually restarted ~43 hours later.

### Fix applied

1. **Gateway-reachability wait loop** added to `wg-static-routes.sh.j2` — script waits up to 120s for the gateway to become routable before installing routes.
2. **`Restart=on-failure` + `RestartSec=30`** added to the systemd unit — if the script still fails (e.g., gateway never comes up), systemd retries every 30s.

### Quick recovery

If routes are missing and the service is failed:
```bash
systemctl restart wg-static-routes.service
ip route   # verify routes appeared
```

Or re-run Ansible:
```bash
ansible-playbook playbooks/wireguard.yml --limit <affected_nodes>
```

### Superseded: the uplink's manager owns the routes (2026-12-11, fw-infra phase 16)

The 2026-04-10 fix never reached the nodes: no CI path ran `wireguard.yml`, so the wait loop and `Restart=on-failure` above stayed in the repo only.
On 2026-11-24 a 72 s carrier loss on dpi1, dpi2 and dpi3 flushed every route through `eth0`; NetworkManager restored its own, and the cross-site routes, installed once at boot, stayed gone for 17.5 hours.

`wg-static-routes` is removed from every client node. The routes now belong to whatever manages the uplink, so a link change restores them:

- NetworkManager (dpi1, dpi3): `ipv4.routes` on the uplink connection (`Wired connection 1`).
- systemd-networkd (fw1, oracle2): the drop-in `60-wg-routes.conf` in `/etc/systemd/network/10-netplan-<uplink>.network.d/`.

`deploy-infra.yml` runs `wireguard.yml` on any change to the role, a playbook or the inventory, one host at a time.
It also runs it nightly (09:23 UTC) on the nodes behind a site gateway (dpi1, dpi3, fw1 and oracle2), their routes only (`wg_routes_only`), so routes that a failed post-merge run left out are put in by the next night's (the host firewall and the tunnels wait for the next push or a dispatch); GitHub emails a failed scheduled run to whoever last changed the cron line.
It never restarts wg0 on a gateway as a side effect: a changed `wg0.conf` is written only on a dispatch with `gateways=true`, and otherwise the run fails, naming that dispatch.
The `CrossSiteRouteMissing` alert fires when such a node lacks any of the routes via its gateway (192.168.2.24 on eth0, 10.0.0.229 on enp0s6) for 5 minutes.

Quick recovery now:

```bash
nmcli device reapply eth0          # NetworkManager nodes
networkctl reload && networkctl reconfigure eth0   # systemd-networkd nodes (fw1; on oracle2 the uplink is enp0s6)
ip route get 192.168.1.125         # must go via 192.168.2.24 (on oracle2, via 10.0.0.229)
```

Or re-apply the config through CI: `gh workflow run deploy-infra.yml -f playbook=wireguard -f limit=<node>`.
