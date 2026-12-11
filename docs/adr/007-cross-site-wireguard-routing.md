# ADR-007: Cross-Site WireGuard Routing

## Status

Accepted (temporary workaround in place, permanent fix pending)

## Context

The K3s cluster spans three physical sites:

- **site_dustin** (192.168.2.0/24): dpi1, dpi2, dpi3, fw1
- **site_tayven** (192.168.1.0/24): tpi1, tpi2, tpi3
- **site_oracle** (10.0.0.0/24): oracle1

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

A **wg0 site-to-site tunnel** with dpi2 as the hub on port 51821.

**Topology: hub-and-spoke through dpi2**

```
oracle1 ──wg0──► dpi2 ◄──wg0── tpi1
                  │
           (hub forwards between
            oracle1 ↔ tpi1)
```

- **dpi2 ↔ tpi1**: tpi1 initiates outbound to dpi2's public IP (tayven NAT). PersistentKeepalive keeps the mapping alive.
- **dpi2 ↔ oracle1**: oracle1 has a public endpoint; dpi2 initiates.
- **oracle1 ↔ tpi1**: No direct tunnel — both route through dpi2. Direct tunnel fails because tayven router doesn't forward UDP 51821 to tpi1. Will become direct once port forwarding is configured.

Each spoke's AllowedIPs on oracle1/tpi1 are consolidated into the dpi2 peer:

| Node | dpi2 peer AllowedIPs |
|------|---------------------|
| oracle1 | 10.100.0.1/32, 192.168.2.0/24, 10.100.0.2/32, 192.168.1.0/24 |
| tpi1 | 10.100.0.1/32, 192.168.2.0/24, 10.100.0.3/32, 10.0.0.0/24 |

dpi2's config is unchanged — it already has AllowedIPs for both peers.

**Known limitation**: traffic originating from dpi2 itself to tayven pods fails
(WireGuard-over-WireGuard kernel routing issue on the gateway node). All other
nodes route cross-site traffic through dpi2 successfully.

### When to remove the workaround

**Step 1 — When tayven router forwards UDP 51821:**

Revert hub-and-spoke to full mesh (restore direct oracle1↔tpi1 peer):

1. Restore tpi1 peer in `host_vars/oracle1/wireguard.yml` (move `192.168.1.0/24` back)
2. Restore oracle1 peer in `host_vars/tpi1/wireguard.yml` (move `10.0.0.0/24` back)
3. Run `ansible-playbook playbooks/wireguard.yml --limit oracle1,tpi1`
4. Verify: `ping 192.168.1.125` from oracle1 direct (latency should drop from ~75ms to ~40ms)

**Step 2 — When both routers forward UDP 51820 (flannel-wg):**

Remove the wg0 tunnel entirely:

1. Stop wg0: `ansible dpi2,tpi1,oracle1 -m systemd -a "name=wg-quick@wg0 state=stopped enabled=false"`
2. Remove static routes: `ansible site_dustin,site_tayven,site_oracle -m systemd -a "name=wg-static-routes state=stopped enabled=false"`
3. Remove dustin router forward for UDP 51821
4. Restart K3s on servers to reset flannel-wg peer endpoints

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

- Cross-site pod network unreachable from non-gateway nodes (dpi1, dpi3, fw1, tpi3)
- `ip route` on affected nodes shows only default + local subnet — no 192.168.1.0/24, 10.0.0.0/24, 10.100.0.0/24 entries
- wg0 tunnel on gateway nodes (dpi2, tpi1, oracle1) shows healthy handshakes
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
- systemd-networkd (fw1): the drop-in `/etc/systemd/network/10-netplan-eth0.network.d/60-wg-routes.conf`.

`deploy-infra.yml` runs `wireguard.yml` on any change to the role, a playbook or the inventory, one host at a time.
It never restarts wg0 on a gateway as a side effect: a changed `wg0.conf` is written only on a dispatch with `gateways=true`, and otherwise the run fails, naming that dispatch.
The `CrossSiteRouteMissing` alert fires when a Dustin-site client node lacks any of the routes via 192.168.2.24 for 5 minutes.

Quick recovery now:

```bash
nmcli device reapply eth0          # NetworkManager nodes
networkctl reload && networkctl reconfigure eth0   # systemd-networkd nodes (fw1)
ip route get 192.168.1.125         # must go via 192.168.2.24
```

Or re-apply the config through CI: `gh workflow run deploy-infra.yml -f playbook=wireguard -f limit=<node>`.
