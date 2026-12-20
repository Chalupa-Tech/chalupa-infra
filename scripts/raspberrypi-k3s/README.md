# Raspberry Pi K3s with Tailscale

This directory contains scripts to deploy a **High Availability (HA) K3s cluster** on Raspberry Pis, utilizing **Tailscale** for secure, distributed networking.

This setup allows your nodes to be on different physical networks (e.g., home, office, cloud) while behaving as a single local cluster.

## Prerequisites

1.  **Raspberry Pi OS** (64-bit recommended) installed on all nodes.
2.  **Tailscale Account**: You need a valid [Tailscale Auth Key](https://login.tailscale.com/admin/settings/keys).
    *   *Recommended:* Create a **Reusable** and **Ephemeral** key for ease of setup.
    *   *Required:* Ensure your Tailscale ACLs allow the K3s pod CIDR (default `10.42.0.0/16`) if running strict ACLs.
3.  **Root Access**: The script must be run with `sudo`.

## Files

*   `install.sh`: The main automated installer.

## Usage

### Option 1: Ansible (Recommended)

Ansible provides a more automated and idempotent way to manage multiple nodes, including user setup and pre-flight checks.

1.  **Configure Inventory**: Edit `ansible/inventory/hosts.yml` to add your nodes.
2.  **Ansible Vault**: Ensure secrets are configured in `ansible/inventory/group_vars/all/vault.yml`.
3.  **Run Playbook**:
    ```bash
    cd ansible
    # Run with vault password prompt
    ansible-playbook playbooks/site.yml --ask-vault-pass
    ```

### Option 2: Manual Script (install.sh)

On **every node**, you need to export the following variables before running the script.

```bash
# Required: Your Tailscale Auth Key
export TS_AUTHKEY="tskey-auth-..."

# Required for HA/Cluster Joining: A shared secret for your cluster.
# Pick a strong password. It must be the same on ALL nodes.
export K3S_TOKEN="my-secure-cluster-token"
```

### 2. First Node (Cluster Initialization)
Run this on the **first** Raspberry Pi. This initializes the cluster.

```bash
# Run as root. 'server' mode without an IP initializes the cluster.
sudo -E bash install.sh server
```
*The `-E` flag preserves your environment variables (`TS_AUTHKEY`, `K3S_TOKEN`) for the sudo session.*

Once complete, this node will display its **Tailscale IP**. Note this IP.

### 3. Additional Server Nodes (HA Control Plane)
To add more masters (control plane nodes) for High Availability (minimum 3 total recommended for etcd):

```bash
# Replace <FIRST-NODE-IP> with the Tailscale IP of the first node
sudo -E bash install.sh server <FIRST-NODE-IP>
```

### 4. Agent Nodes (Workers)
To add worker nodes that only run workloads:

```bash
# Replace <FIRST-NODE-IP> with the Tailscale IP of any server node
sudo -E bash install.sh agent <FIRST-NODE-IP>
```

## What the Script Does

1.  **System Prep (Raspberry Pi specific):**
    *   Checks `/boot/cmdline.txt` (or `/boot/firmware/cmdline.txt`) for `cgroup_enable=memory cgroup_memory=1`.
    *   **Auto-fix:** If missing, it appends them and prompts for a **reboot**.
    *   Checks for legacy `iptables` support (info only).
2.  **Tailscale Setup:**
    *   Installs Tailscale if missing.
    *   Authenticates using `$TS_AUTHKEY`.
    *   Retrieves the node's Tailscale IP.
3.  **K3s Installation:**
    *   Installs K3s using the official script.
    *   Configures `--vpn-auth` to use Tailscale for node authentication.
    *   Sets `--node-external-ip` to the Tailscale IP.
    *   Sets `--flannel-iface=tailscale0` so pod traffic goes over VPN.

## Troubleshooting

*   **"Missing cgroup_enable=memory"**: The script will tell you if this happens. Reboot the Pi (`sudo reboot`) and run the script again.
*   **"Job for k3s.service failed"**: Check logs with `journalctl -u k3s -f`.
    *   Common issue: `cgroups` not active (did you reboot?).
    *   Common issue: `duplicate node name` if you re-imaged a Pi without clearing it from Tailscale/K3s.
*   **Networking Issues**: Ensure `10.42.0.0/16` (Pod CIDR) and `10.43.0.0/16` (Service CIDR) are not blocked by your Tailscale ACLs.

## Verification

On any server node, check the nodes:
```bash
sudo kubectl get nodes -o wide
```
You should see all nodes using their **Tailscale IPs** as their InternalIP.

## Accessing the Cluster from your Local Machine

To manage the cluster from your laptop/desktop (e.g., using OpenLens or local `kubectl`), use the provided helper script located in `scripts/fetch-kubeconfig.sh`.

This script fetches the kubeconfig from a remote node via SSH/Tailscale, replaces the server IP with the node's Tailscale IP, and safely merges it into your local `~/.kube/config`.

```bash
# Run from the repository root or scripts directory
# Usage: ./scripts/fetch-kubeconfig.sh <user>@<TAILSCALE-IP>

./scripts/fetch-kubeconfig.sh pi@100.x.y.z
```

Once run, you can switch contexts:
```bash
kubectl config use-context chalupa-k3s
```

### Which address kubectl uses

The address to use is `k8s.chalupatech.com`, a Cloudflare name with dpi2 and dpi3 behind it (`k8s/platform/external-dns/templates/kube-api-dnsendpoint.yaml`).
Set it with `scripts/kubeconfig-api-address.sh switch`; it also adds a context per server, which `add` does alone.
kubectl tries the other server by itself: at once when one refuses (K3s stopped), after about 15 seconds when one is gone (measured 2026-12-19).

If the name does not resolve, use one server directly: `kubectl --context chalupa-dpi2 get nodes` (or `chalupa-dpi3`, `chalupa-oracle1`).

`chalupa-k3s.tailbecff0.ts.net` stays the address the nodes join through.
