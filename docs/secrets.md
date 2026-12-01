# Secrets management

- **Owner:** Suvethica (with Navod for security review, Dumindu for CI, Dulieka for cloud)
- **Status:** v5 (Day 10). Staging: **k3s (Kubernetes) on Oracle Cloud free VMs** ([ADR 0002](decisions/0002-cloud-platform.md)) with **MongoDB Atlas**, matching what is merged (Docker Compose, Kubernetes config, ADR 0003). The final database choice is still open with the lead: if it changes, update sections 2, 4 and 8. Earlier options are kept in section 10.

## 1. Rules

1. Real secrets are **never** committed, written in code, put in Docker images, or printed in logs.
2. `.env.example` is the only env file in Git: every variable name with **placeholder** values.
3. Anything starting with `NEXT_PUBLIC_` is built into the browser bundle. It must **never** hold a secret.
4. Every environment has **its own** values. Dev, staging and production never share a JWT secret, a database user or an access key.
5. Least privilege: each service and each pipeline can read **only** the secrets it needs.
6. A leaked secret is **rotated first**, then removed from code (see section 7).

## 2. Secret inventory

| Variable | Used by | Secret? | Local (dev) | Staging (k3s) |
|---|---|---|---|---|
| `NODE_ENV` | api, web | no | `.env` | ConfigMap `api-config` (`production`) |
| `API_PORT` | api | no | `.env` | ConfigMap `api-config` |
| `APP_URL` | api | no | `.env` | ConfigMap `api-config` |
| `CORS_ORIGIN` | api | no | `.env` | ConfigMap `api-config` |
| `LOG_LEVEL` | api | no | `.env` | ConfigMap `api-config` |
| `MONGODB_URI` | api, seed script | **yes** (DB password) | `.env`: local MongoDB from Docker Compose (`admin` / `devpassword`, local only) | Secret `api-secrets`: Atlas URI `mongodb+srv://...?maxPoolSize=10` |
| `MONGO_USERNAME`, `MONGO_PASSWORD` | local `mongodb` container (Docker Compose) | dev only | `.env` (must match `MONGODB_URI`) | not used (Atlas) |
| `REDIS_URL` | api | **yes** if it has a password | `.env` (local Redis) | Secret `api-secrets` (in-cluster `redis://redis:6379`) |
| `JWT_ACCESS_SECRET` | api | **yes** | `.env` (generate your own) | Secret `api-secrets` |
| `JWT_REFRESH_SECRET` | api | **yes** | `.env` (generate your own) | Secret `api-secrets` |
| `JWT_ACCESS_EXPIRES_IN`, `JWT_REFRESH_EXPIRES_IN` | api | no | `.env` | ConfigMap `api-config` |
| `SMTP_HOST`, `SMTP_PORT`, `MAIL_FROM` | api | no | `.env` | ConfigMap `api-config` |
| `SMTP_USER`, `SMTP_PASS` | api | **yes** | `.env` (test inbox, e.g. Mailpit) | Secret `api-secrets` |
| `S3_BUCKET`, `S3_REGION`, `S3_ENDPOINT` | api | no | `.env` | ConfigMap `api-config` |
| `AWS_ACCESS_KEY_ID`, `AWS_SECRET_ACCESS_KEY` | api | **yes** | `.env` (local MinIO only) | Secret `api-secrets` (object storage keys) |
| `NEXT_PUBLIC_API_URL` | web (browser) | no | `.env` | build argument per environment |

Adding a variable: add it to `.env.example` and to this table **in the same PR**, and say in the PR whether it is a secret.

## 3. Local development

```bash
cp .env.example .env
openssl rand -hex 32   # use the output for JWT_ACCESS_SECRET
openssl rand -hex 32   # and a different one for JWT_REFRESH_SECRET
```

- Docker Compose reads `.env` (`env_file: .env`). Nothing is copied into images.
- Check `.env` is ignored before your first commit: `git check-ignore .env` must print `.env`.
- Never share your `.env` file in chat. Share only variable **names**.

## 4. Staging (Kubernetes Secrets on k3s)

**Store:** Kubernetes Secret **`api-secrets`** in namespace `remotebpo`. Non-secret settings are in ConfigMap `api-config` (`infra/k8s/base/api-config.yaml`).
The API Deployment loads both with `envFrom` (already in `infra/k8s/base/api.yaml`).

| Rule | How |
|---|---|
| Not in Git or images | `api-secrets` is **created by the deploy pipeline** from GitHub Actions secrets. No Secret YAML with real values is ever committed |
| Encrypted on disk | k3s started with `--secrets-encryption` (Secrets are only base64 in YAML, not encrypted, without it) |
| Only who needs it can read it | the CI service account can manage Secrets in `remotebpo` only. Team members do not need `get secrets`. Pods outside `api` do not mount `api-secrets` |
| Not shown by mistake | never run `kubectl get secret api-secrets -o yaml` while sharing a screen. Check names only: `kubectl get secrets -n remotebpo` |
| Not lost if the cluster is lost | the real values live in GitHub Actions secrets (source of truth). A rebuilt cluster gets them on the next deploy |
| Separate from local | staging has its **own** JWT secrets and its **own** Atlas database user and password |

**How the pipeline creates it** (Dumindu's deploy job):

```bash
kubectl -n remotebpo create secret generic api-secrets \
  --from-literal=MONGODB_URI="$MONGODB_URI" \
  --from-literal=JWT_ACCESS_SECRET="$JWT_ACCESS_SECRET" \
  --from-literal=JWT_REFRESH_SECRET="$JWT_REFRESH_SECRET" \
  --from-literal=REDIS_URL="$REDIS_URL" \
  --from-literal=SMTP_USER="$SMTP_USER" --from-literal=SMTP_PASS="$SMTP_PASS" \
  --dry-run=client -o yaml | kubectl apply -f -
```

`--dry-run=client -o yaml | kubectl apply` creates it the first time and updates it after. The YAML only goes through the pipe, never into a file or the log.

**Updating a secret:** change it in GitHub (**Settings → Environments → staging**), re-run the deploy, then
`kubectl -n remotebpo rollout restart deployment/api` (pods read env variables only at start-up).

**MongoDB Atlas:**
- One **database user per environment** (staging has its own), with `readWrite` on the `remotebpo` database only, not an Atlas admin user.
- `MONGODB_URI` ends with `maxPoolSize=10`, so 4 api pods stay well within the free cluster's connection limit (PR #10).
- **Network Access** allows only the cluster's outgoing IP, never `0.0.0.0/0` (temporary rules must have an expiry date).
- Atlas always uses TLS for `mongodb+srv://` connections. Use a long generated password.

**`NEXT_PUBLIC_*` values** are not secrets. They are passed as build arguments when the web image is built.

## 5. CI/CD (GitHub Actions)

- GitHub Actions **environment** `staging` holds the app secrets above and `KUBECONFIG_STAGING`:
  a kubeconfig for a **deploy-only service account** limited to the `remotebpo` namespace (not the k3s admin kubeconfig).
- The workflow writes the kubeconfig to a temporary file with permissions `600` and deletes it at the end.
- Workflows print no secrets (`::add-mask::` for anything sensitive, never `echo` a secret, no `set -x` in deploy steps).
- Pull requests from forks do not get secrets (GitHub default; keep it that way).
- Only the `main` branch can deploy to `staging` (environment protection rule).

## 6. Secret scanning

- **CI:** `.github/workflows/secret-scan.yml` runs [gitleaks](https://github.com/gitleaks/gitleaks) on every push and pull request, over the full history. A finding fails the check.
- **Optional, before you commit:** `gitleaks protect --staged` (install gitleaks locally) catches a secret before it ever reaches GitHub.
- Test values that look like secrets (in tests or docs) must be clearly fake, e.g. `change_me`.

## 7. If a secret leaks

1. **Rotate it now**: create a new value (new JWT secret, new Atlas database user password, new SMTP password), update it in GitHub Actions secrets (or your local `.env`).
2. Re-run the deploy and `kubectl rollout restart deployment/api` so pods use the new value. (A new JWT secret signs everyone out: expected.)
3. Remove it from the code in a PR. It stays in Git history, which is why step 1 comes first.
4. Tell the team channel and Navod: what leaked, when, and what was rotated.
5. Check logs for misuse while it was exposed.

## 8. Rotation schedule (staging)

| Secret | Rotate |
|---|---|
| JWT secrets | on any suspected leak, and before production launch |
| Atlas database user password | every 90 days, or when someone leaves the project (Atlas: Database Access → Edit → Edit Password) |
| `KUBECONFIG_STAGING` service account token | when someone leaves the DevOps team |
| SMTP password | when the provider or a team member changes |

## 9. Open items

- [ ] Lead confirms the database (MongoDB Atlas) and ADR 0002 (k3s). If either changes, update sections 2, 4, 5 and 8.
- [ ] Dulieka: k3s installed with `--secrets-encryption`, deploy-only service account for CI.
- [ ] Dumindu: deploy job creates `api-secrets` (section 4) and uses the `staging` environment.
- [ ] Navod reviews this document, the Kubernetes Secret access (RBAC) and the Atlas user permissions.

## 10. Earlier options (kept for reference)

- **Single VM + Docker Compose (ADR v2):** secrets in `/opt/remotebpo/.env` on the VM, owner `deploy`, permissions `600`, SSH key-only access.
- **Supabase PostgreSQL (ADR 0002 v3):** `DATABASE_URL` (pooler, port 6543) for the app and `DATABASE_DIRECT_URL` for migrations, both in `api-secrets`; `SUPABASE_SERVICE_ROLE_KEY` server-only. See this file's Git history.
- **AWS (ADR option E):** AWS SSM Parameter Store (SecureString) per secret, injected by the ECS task definition (`valueFrom`), GitHub Actions deploys with OIDC.
