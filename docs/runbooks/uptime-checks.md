# Runbook: uptime checks (staging)

- **Owner:** Suvethica (DevOps, Day 10). Review: Dulieka (ingress), Dumidu (CI)
- **Status:** v1. Ready to switch on as soon as staging has a domain.
- **Files:** [`infra/monitoring/uptime/check-staging.sh`](../../infra/monitoring/uptime/check-staging.sh),
  [`.github/workflows/uptime.yml`](../../.github/workflows/uptime.yml)

Two layers, both free:

| Layer | Checks | How often | Who gets told |
|---|---|---|---|
| **UptimeRobot** (main) | `/health` returns `"status":"ok"`, home page loads | every 5 minutes | team email (and the UptimeRobot mobile app) |
| **Our check script** (GitHub Actions + after each deploy) | everything above, plus: `/health` under 2 s, `/ready` and `/metrics` not public, TLS certificate valid for 14+ days | every 15 minutes, and on demand | the failed run shows in **Actions**; GitHub emails whoever last changed the workflow's schedule |

Why both: UptimeRobot's free plan has 50 monitors with 5-minute checks and keyword checks, but SSL certificate
monitoring is only in paid plans ([UptimeRobot pricing](https://uptimerobot.com/pricing/)). The script covers the
certificate and the "internal endpoints stay internal" rule, and runs after every deploy as a smoke test.

The ingress sends exact `/health` to the **api** (PR #18), so these checks really test the API, not only the website.

## 1. UptimeRobot (one-time, when staging has a domain)

1. Create the account with the **company email** (the lead owns it), free plan.
2. **Alert contacts:** add the team's email addresses (or a group address).
3. **Add New Monitor** → **Keyword**:
   - URL: `https://<staging-domain>/health`
   - Keyword: `"status":"ok"`, alert when **not** found
   - Interval: 5 minutes
   - Name: `staging api /health`
4. **Add New Monitor** → **HTTP(S)**:
   - URL: `https://<staging-domain>/`
   - Name: `staging web home`
5. In each monitor's alert settings, alert after **2 failed checks** (10 minutes), as in `SiteDown` ([alerting.md](../alerting.md)).

## 2. The check script

Run it from any laptop or server with `curl`:

```bash
infra/monitoring/uptime/check-staging.sh https://<staging-domain>
```

Example of a healthy result:

```
PASS  /health ok in 84 ms
PASS  home page 200 in 210 ms
PASS  /ready not exposed
PASS  /metrics not exposed
PASS  TLS certificate valid for 61 more days
RESULT: all checks passed
```

It exits with `0` when everything passes and `1` when any check fails, so it can stop a pipeline.
Limits can be changed: `MAX_HEALTH_MS=1000 MIN_TLS_DAYS=21 infra/monitoring/uptime/check-staging.sh ...`

**After each deploy** (Dumidu's deploy job), run it as the last step:

```yaml
- name: Smoke test staging
  run: bash infra/monitoring/uptime/check-staging.sh "${{ vars.STAGING_URL }}"
```

## 3. Scheduled check in GitHub Actions

The workflow `.github/workflows/uptime.yml` runs the script every 15 minutes. It is **skipped** until the repository
variable `STAGING_URL` exists, so it does nothing before staging is live.

To switch it on: **Settings → Secrets and variables → Actions → Variables → New repository variable**:
`STAGING_URL` = `https://<staging-domain>` (a variable, not a secret: the URL is not secret).

To run it now: **Actions → Uptime check (staging) → Run workflow**.

Notes:
- GitHub can start scheduled runs a few minutes late, which is why UptimeRobot is the main alert.
- GitHub turns off scheduled workflows in a public repository after 60 days without any repository activity. Re-enable it in the Actions tab if that happens.

## 4. When a check fails

| Failed check | First action |
|---|---|
| `/health: no response` | site or ingress down: `kubectl get pods -n remotebpo`, `kubectl get nodes`, Traefik pod |
| `/health returned 5xx` | api up but unhealthy: `kubectl logs -n remotebpo deploy/api --tail=100`, then the [dashboard](../dashboards.md) |
| `/health returned 200 but not {"status":"ok"}` | `/health` reaches the **web** app: the ingress `/health` rule is missing or wrong |
| `/health is slow` | dashboard: response time and slow requests; check the database |
| `home page returned ...` | `kubectl logs -n remotebpo deploy/web --tail=100` |
| `/ready is public` or `/metrics is public` | **security issue**: fix the ingress so only exact `/health` and `/api` go to the api; tell Navod |
| `TLS certificate expires in N days` | `kubectl get certificate -A` and the cert-manager logs; the certificate should renew by itself 30 days before expiry |

Then follow [alerting.md section 6](../alerting.md) (acknowledge, act, post resolved).

## 5. How it was tested

Tested on 1 Dec 2026 against a local test site that copies the staging routing (exact `/health` to the api's real
health handler, everything else to the web app):

| Situation | Result |
|---|---|
| Healthy | all checks pass, exit 0 |
| `/health` takes 2.5 s | fails: "/health is slow", exit 1 |
| `/health` 503, home 500, `/ready` and `/metrics` public | all 4 fail, exit 1 |
| `/health` answered by the web app | fails: "200 but not {"status":"ok"}", exit 1 |
| Site down | `/health` and home fail with "no response", internal checks skipped, exit 1 |
| No URL given | usage message, exit 2 |

The TLS check was tested on a real HTTPS site (expiry date read and the day limit applied). `uptime.yml` passes
`actionlint`.
