# chalupa-infra — Claude CLI Project Instructions

## What This Is

GitOps infrastructure-as-code repository managing a K3s cluster of Raspberry Pi 5s, one VM and two cloud nodes, at three sites. Two-stage lifecycle: Ansible bootstraps nodes and core services, then ArgoCD manages ongoing application delivery.

## Architecture Overview

- **K3s HA Cluster**: 3 control planes, each an etcd voter (`dpi2`, `dpi3`, `oracle1`), and 4 workers (`dpi1`, `fw1`, `tpi1`, `oracle2`)
  - `site-dpi` (Dustin's home): `dpi1` (8 GB), `dpi2` and `dpi3` (16 GB) are Raspberry Pi 5s; `fw1` (16 GB, amd64) is a VM on the Framework host, tainted `workload`, and runs MinIO
  - `site-tpi` (Tayven's home): `tpi1` (Raspberry Pi 5, 16 GB)
  - `site-oci` (Oracle Cloud): `oracle1` (1 CPU, 6 GB), tainted as the etcd tiebreaker, so it takes no ordinary workloads; `oracle2` (1 CPU, 6 GB), a worker tainted `workload=feeds` for the market data feed, closed to the public internet (`docs/runbooks/oracle2-ssh-access.md`)
  - `tpi2` and `tpi3` are not in the cluster: both hung, and `tpi3` did not come back from a power cycle. They are still in the Ansible inventory, and CI excludes them
  - The sites are joined by WireGuard (`docs/adr/007-cross-site-wireguard-routing.md`); a round trip between the two homes costs about 22 ms
- **Gitea**: Docker-hosted on docker1 (15.204.88.41), serves as Git server + container/package registry
- **ArgoCD**: GitOps CD — watches `main` branch, syncs ApplicationSets
- **OpenBao**: HA secret management (Vault fork), 3-node Raft cluster
- **External Secrets Operator**: Bridges OpenBao secrets into k8s Secrets
- **Tailscale**: VPN overlay connecting all nodes (tailbecff0.ts.net domain)
- **Observability**: Kube Prometheus Stack (Prometheus + Grafana + Alertmanager)
- **cert-manager**: TLS via Cloudflare DNS validation

## Project Layout

```
ansible/                        # Ansible orchestration
  inventory/                    # Hosts, group_vars (vars.yml + vault.yml)
  playbooks/                    # bootstrap.yml (main), wireguard.yml, docker-node.yml, openbao-only.yml, ...
  roles/                        # Modular: k3s_install, argocd_setup, openbao_setup,
                                #   gitea_setup, tailscale_install, user_setup, pi_prepare
k8s/
  bootstrap/                    # ApplicationSets: core-apps, user-apps, sharadar
  platform/                     # Core infrastructure charts and manifests (not all listed)
    argocd/                     # ArgoCD install manifests
    cert-manager/               # Helm chart wrapper
    external-secrets/           # External Secrets Operator
    observability/              # Kube Prometheus Stack
    openbao/                    # OpenBao HA Helm chart
    management-proxy/           # Nginx reverse proxy
    tailscale-operator/         # Unused leftovers: the operator was removed in PR #162
  apps/                         # End-user application manifests
    schwab/                     # Schwab service group (base + per-service charts)
scripts/                        # Deploy scripts, local utilities
.github/workflows/              # CI (validate-infra.yml) + CD (deploy-infra.yml)
docs/                           # Architecture guides, implementation docs
```

## Key Commands

```bash
# Bootstrap cluster (requires vault password)
cd ansible && ansible-playbook playbooks/bootstrap.yml --ask-vault-pass

# Deploy only Docker node (Gitea)
cd ansible && ansible-playbook playbooks/docker-node.yml --ask-vault-pass

# Point a kubeconfig at the API's shared name (k8s.chalupatech.com), or add a context per server
bash scripts/kubeconfig-api-address.sh switch   # or: add

# Fetch local kubeconfig
bash scripts/raspberrypi-k3s/local/kube-config/fetch-kubeconfig.sh

# Bootstrap observability CRDs (if ArgoCD sync fails on large CRDs)
bash scripts/raspberrypi-k3s/local/observability/bootstrap_observability_crds.sh

# Apply the ApplicationSets to ArgoCD (first bootstrap only; ArgoCD manages them after)
bash scripts/bootstrap-appsets.sh
```

## Secret Management (Two-Tier)

1. **Ansible Vault** (Tier 1 — bootstrap): `ansible/inventory/group_vars/all/vault.yml`. Used for core infrastructure secrets (Tailscale authkey, Cloudflare API key, OpenBao root token). Core platform apps MUST NOT depend on OpenBao for bootstrap.
2. **OpenBao** (Tier 2 — runtime): All application secrets. Accessed via External Secrets Operator. Per-namespace access control via Kubernetes auth roles.

## Conventions

- **GitOps**: All changes via PRs to `main`. ArgoCD auto-syncs on merge.
- **No changelog**: the pull request says what changed and why. `docs/changelog-entries.md` is about the repositories released with this one's workflows.
- **ApplicationSets**: Use App-of-Apps pattern. Platform services in `k8s/bootstrap/core-apps-appset.yaml`, user apps in `k8s/bootstrap/user-apps-appset.yaml`.
- **A service that needs a migration**: it says so in `deploy/needs.yaml` in its own repo, and its deploy waits until the migration is merged and has run (go-market-store so far). See `docs/deploy-needs.md`.
- **Linting**: yamllint, ansible-lint (production profile), shellcheck. CI runs on all PRs.
- **Secrets**: Vault variables prefixed with `vault_`, mapped to plaintext names in `vars.yml`.
- **Resource limits**: Raspberry Pi nodes have 8 or 16 GB RAM. All deployments must specify resource requests/limits.
- **Dashboards as code**: Grafana dashboards under `k8s/apps/schwab/go-paper-trader/files/` are generated artifacts produced from `scripts/dashboards/` (Go, grafana-foundation-sdk). Do not hand-edit the JSON. See `docs/dashboards-as-code.md` for the workflow, CI gate contract, version-pin runbook, and migration plan for the other custom dashboards.

## Networking

| Service | URL |
|---------|-----|
| Gitea | `https://gitea.tailbecff0.ts.net` |
| ArgoCD | `https://argocd.chalupatech.com` |
| Grafana | `https://grafana.chalupatech.com` |
| OpenBao | `https://openbao.chalupatech.com` |

All services accessible via `*.chalupatech.com` domains (cert-manager + Cloudflare DNS).

## TimescaleDB schema changes

Add a numbered `migrations/NNN_name.sql` to `k8s/apps/schwab/timescaledb/`; an ArgoCD PostSync Job applies each file once and records it in `migrations.schema_migrations`. Never edit an applied file, and do not `kubectl exec` schema changes. See `docs/timescaledb-migrations.md`.

## Known Limitations

- **hostPort does not work on K3s with flannel VXLAN** — the portmap CNI plugin is not included. Use `status.hostIP` downward API to inject the node IP, then target the DaemonSet pod via ClusterIP or direct node IP. This affects any service needing DaemonSet-local connectivity (e.g., OTel Collector sidecar-less pattern).

## Current State

- Platform services deployed and operational (go-schwab-auth, go-notify, go-telemetry-mesh)
- OTel Collector DaemonSet forwarding traces to VictoriaTraces
- Reusable CI/CD workflows: `build-push-reusable.yml` and `release-reusable.yml`
- GitHub Actions CI/CD operational (Tailscale join pattern for VPN access)
