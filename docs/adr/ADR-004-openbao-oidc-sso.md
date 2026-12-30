# ADR-004: OpenBao OIDC SSO for Gitea, Grafana, and ArgoCD

**Status:** Accepted
**Date:** 2026-03-15
**Deciders:** ddowell, tbigelow

---

## Context

All three internal services (Gitea, Grafana, ArgoCD) originally had separate credential stores. We needed to centralize authentication so human operators only manage one identity: their OpenBao entity. OpenBao (the open-source Vault fork) is already deployed as the secrets backend, making it a natural OIDC provider.

---

## Decision

Use **OpenBao as the OIDC identity provider** for all three services. Operators maintain a single OpenBao userpass credential; all service logins flow through OpenBao OIDC.

---

## Architecture

```
Browser                OpenBao (k3s)            Gitea / Grafana / ArgoCD
   │                       │                              │
   │─── click SSO btn ────▶│                              │
   │                       │◀─── redirect from service ───│
   │──── login (userpass) ─▶│                              │
   │                       │─── auth code ──────────────▶ │
   │                       │◀─── token exchange ─────────  │
   │◀──────────────────────┼──── logged in ───────────────│
```

OpenBao issues ID tokens with the following claims (from the `user` scope):

| Claim | Source |
|---|---|
| `preferred_username` | `identity.entity.name` (OpenBao entity name) |
| `email` | `identity.entity.metadata.email` (stored per entity) |
| `groups` | `identity.entity.groups.names` |

---

## Key Design Choices

### OIDC Scope Template Format

OpenBao's Go template engine **auto-JSON-quotes string values**. Do NOT add manual `"..."` around string placeholders:

```json
// ✅ CORRECT — preferred_username renders as "ddowell" (already quoted)
{"preferred_username":{{identity.entity.name}},"email":{{identity.entity.metadata.email}},"groups":{{identity.entity.groups.names}}}

// ❌ WRONG — creates double-quoted "\"ddowell\"" → invalid JSON, 400 error
{"preferred_username":"{{identity.entity.name}}","email":"..."}
```

### Email Storage

Email addresses are stored as **entity metadata** in OpenBao (not as a computed field), because the template engine cannot concatenate strings to build computed email addresses. Each user's email is set in `managed_users[].email` in `vars.yml` and applied to the entity on every playbook run (idempotent upsert).

### OIDC Assignment: `allow_all`

All OIDC clients (gitea, grafana, argocd, cli) use the `allow_all` built-in assignment. This means **any authenticated OpenBao entity** can use SSO into any of the three services.

> **Future improvement:** Replace `allow_all` with a named group assignment (e.g., `sso-users` group) to more explicitly control which entities can access services. This is low-urgency for a small team but is better practice for auditability.

### Gitea Auto-Provisioning

Gitea's `[oauth2_client]` section (environment variables) controls OIDC behavior:

```ini
[oauth2_client]
ENABLE_AUTO_REGISTRATION = true   # auto-create Gitea user on first OIDC login
ACCOUNT_LINKING = auto            # auto-link to existing account by email
USERNAME = preferred_username     # use OIDC preferred_username as Gitea username
OPENID_CONNECT_SCOPES = openid profile email user  # 'user' = our custom scope
```

`DISABLE_REGISTRATION = true` (in `[service]`) remains set to block direct form-based registration. The `[oauth2_client]` settings operate independently.

### OpenBao Default Policy

The built-in `default` policy is extended to allow all authenticated tokens to use the OIDC authorize endpoint.
Ansible writes it from `ansible/roles/openbao_setup/templates/policy-default.hcl.j2`; the OIDC path is the provider's authorize endpoint alone:

```hcl
path "identity/oidc/provider/default/authorize" { capabilities = ["read", "update"] }
path "sys/capabilities-self" { capabilities = ["update"] }
path "sys/internal/ui/mounts" { capabilities = ["read"] }
```

The access token the provider issues at the token endpoint carries its own grant on `identity/oidc/provider/default/userinfo`, which this policy does not need to give.
A Raft snapshot restore brings back the `default` policy of the snapshot: run the full `openbao_setup` role (`bootstrap.yml`) after one, since the backup-only entry points do not write it.

Amended 2026-12-14: this was `identity/oidc/*`, set by hand. Every token carries `default`, workload logins included, and `identity/oidc/*` also reads the OIDC clients' secrets and rewrites the claims template, assignments and provider that decide Grafana and ArgoCD roles.

### CLI OIDC Self-Service

The `auth/oidc` method is enabled and configured to consume tokens from OpenBao's own OIDC provider (self-referencing). This allows CLI access via `bao login -method=oidc`:

1. CLI starts a local listener on `localhost:8250`
2. Browser opens to OpenBao's OIDC authorize endpoint
3. If an active browser session exists (token in `localStorage`), consent is automatic
4. Browser redirects to `localhost:8250/oidc/callback` with the auth code
5. CLI receives a token (24h TTL) with the user's entity policies attached

The `cli` OIDC client in `vars.yml` uses `http://localhost:8250/oidc/callback` as its redirect URI. The default OIDC auth role maps the `preferred_username` claim to the existing identity entity, so OIDC tokens inherit the same policies as userpass tokens.

**Tenant write policies**: The user policy template (`policy-user.hcl.j2`) dynamically grants write access to `secret/data/<app>/*` for any `managed_apps` entry matching the `*-<username>` convention. This lets users seed their own tenant secrets without the root token.

```bash
export BAO_ADDR=https://openbao.chalupatech.com
bao login -method=oidc -no-print
python3 scripts/openbao/secret.py save secret/schwab-ddowell/schwab api_key api_secret   # asks for each value
```

---

## Adding a New User

1. Add entry to `managed_users` in `vars.yml`:
   ```yaml
   - name: newuser
     email: newuser@example.com
     pubkey_file: "{{ playbook_dir }}/../ssh_keys/newuser.pub"
     argocd_admin: false
   ```

2. Create OpenBao userpass credential:
   ```bash
   bao write auth/userpass/users/newuser password=<initial-password>
   ```

3. Run `openbao-only.yml` → entity + alias + email metadata created automatically.

4. On first login: user navigates to any service → clicks **Sign in with OpenBao** → logs in with userpass → Gitea/Grafana/ArgoCD account auto-created.

---

## Stale Browser Session Warning

The OpenBao UI stores the user's token in `localStorage` for `pi-k3s.chalupatech.com`. Stale tokens manifest as two different symptoms depending on the service:

| Symptom | Service | Cause |
|---|---|---|
| `state token mismatch` | Gitea | Stale token → permission denied → no OIDC code returned |
| Redirect loop (login → OpenBao → login → ...) | ArgoCD, Grafana | Browser cached OIDC session fighting the new token |

**Resolution (same fix for both):**
1. Open an **incognito/private browser window**, OR
2. Clear **site data** for `pi-k3s.chalupatech.com` in your browser (this clears `localStorage` where the OpenBao token lives), then re-login

> Simply logging out of the service (Gitea/ArgoCD/Grafana) does **not** clear the OpenBao session.

---

## References

- [OpenBao OIDC Provider Docs](https://openbao.org/docs/secrets/identity/oidc-provider/)
- [Gitea OAuth2 Client Config](https://docs.gitea.com/administration/config-cheat-sheet#oauth2-client-oauth2_client)
- `ansible/roles/openbao_setup/tasks/oidc_setup.yml` — OIDC setup automation
- `ansible/roles/gitea_setup/tasks/main.yml` — Gitea OIDC client config
- `ansible/inventory/group_vars/all/vars.yml` — scope template + managed users
