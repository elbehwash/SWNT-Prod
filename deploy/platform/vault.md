# Secrets in Vault

The Helm chart (with `externalSecrets.enabled`, on in `values-prod.yaml`) asks External Secrets for four entries.
Nothing secret is ever in Git, in the chart or in a values file.

| Vault path (KV v2, mount `secret`) | Keys | Used for |
|---|---|---|
| `swntq/prod/backend` | `JWT_SECRET`, `DATA_KEY`, `LOOKUP_PEPPER`, `EGYPT_POST_HMAC_SECRET`, `CONFIG_KEY`, `REDIS_PASSWORD` | sign-in tokens, encryption of national IDs and integration keys, lookups, Egypt Post signatures |
| `swntq/prod/db-runtime` | `password` | the app's database role `swntq_app` |
| `swntq/prod/backup-s3` | `ACCESS_KEY_ID`, `ACCESS_SECRET_KEY` | database backups to the S3 store |
| `swntq/prod/console-bootstrap` | `CONSOLE_BOOTSTRAP_EMAIL`, `CONSOLE_BOOTSTRAP_PASSWORD` | the first console admin (delete once real staff exist) |

## One-time setup (run by two people, from an admin workstation)

```bash
export VAULT_ADDR=https://vault.swntq.internal:8200
vault secrets enable -path=secret kv-v2

# What External Secrets may read: SWNTQ's entries, nothing else.
vault policy write swntq-read - <<'POLICY'
path "secret/data/swntq/*" { capabilities = ["read"] }
POLICY
vault auth enable kubernetes
vault write auth/kubernetes/config kubernetes_host=https://<kubernetes API address>:6443
vault write auth/kubernetes/role/external-secrets \
  bound_service_account_names=external-secrets bound_service_account_namespaces=external-secrets \
  policies=swntq-read ttl=1h

# Generate the keys here; nobody needs to see them.
vault kv put secret/swntq/prod/backend \
  JWT_SECRET="$(openssl rand -base64 48)" DATA_KEY="$(openssl rand -base64 32)" \
  LOOKUP_PEPPER="$(openssl rand -base64 48)" EGYPT_POST_HMAC_SECRET="$(openssl rand -base64 48)" \
  CONFIG_KEY="$(openssl rand -base64 32)" REDIS_PASSWORD="$(openssl rand -base64 32)"
vault kv put secret/swntq/prod/db-runtime password="$(openssl rand -base64 32)"
vault kv put secret/swntq/prod/backup-s3 ACCESS_KEY_ID=<from the S3 store> ACCESS_SECRET_KEY=<from the S3 store>
vault kv put secret/swntq/prod/console-bootstrap CONSOLE_BOOTSTRAP_EMAIL=<first admin> CONSOLE_BOOTSTRAP_PASSWORD="$(openssl rand -base64 18)"
kubectl apply -f deploy/platform/vault.yaml
```

## Rules

- `DATA_KEY`, `CONFIG_KEY` and `LOOKUP_PEPPER` protect data already stored: **never rotate them by overwriting**.
  Losing them makes national IDs, integration keys and authenticator seeds unreadable. Back up Vault (Raft
  snapshots, encrypted, kept off-site) and keep the unseal keys split between two people.
- `JWT_SECRET` can be rotated at any time: everyone signs in again.
- The second site (`values-dr.yaml`) reads the same entries, so data encrypted at the primary site stays readable.
- Egypt Post's partner keys and the ETA credentials are not here: staff enter them in the console, which encrypts
  them with `CONFIG_KEY` and needs a second admin to approve.
