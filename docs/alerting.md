# Alerting rules

- **Owner:** Suvethica (DevOps). Review: Dulieka (cluster), Navod (security alerts)
- **Status:** v2 final for staging (Day 12). k3s ([ADR 0002 v3](decisions/0002-cloud-platform.md)) with **MongoDB Atlas** (ADR 0003). Section 8 shows which alerts are ready and which wait for the staging cluster.
- **Related:** [monitoring.md](monitoring.md), [logging.md](logging.md), [dashboards.md](dashboards.md), [backup runbook](runbooks/backup-restore.md), [uptime checks runbook](runbooks/uptime-checks.md)
- **Rule files:** [`infra/monitoring/alerts/loki-alert-rules.yaml`](../infra/monitoring/alerts/loki-alert-rules.yaml) (log alerts, ready now), [`infra/monitoring/alert-rules.yml`](../infra/monitoring/alert-rules.yml) (Prometheus, after MVP)

## 1. Principles

1. Alert on **what users feel** (site down, errors, slow) and on **data safety** (backups), not on every metric.
2. Every alert has an **owner** and a **first action**. An alert nobody acts on is deleted.
3. Two levels only:

| Severity | Meaning | Who and when |
|---|---|---|
| **critical** | users are affected now, or data is at risk | DevOps on duty, **as soon as seen** (also outside working hours during demo week) |
| **warning** | something is getting worse, no user impact yet | DevOps, **next working day** |

4. Wait before firing (the `for` time) so a short spike does not wake anyone.
5. Staging has **fake data only**, so no alert ever contains real personal data. Alerts show IDs and numbers, never emails or tokens.

## 2. Where alerts go

| Tool (free) | Checks | Sends to |
|---|---|---|
| **UptimeRobot** | public `https://<staging-domain>/health` and the home page, every 5 min (TLS expiry is a paid feature, so not here) | team email + WhatsApp group (via email or mobile app) |
| **Our check script** in GitHub Actions (`uptime.yml`) | everything above, plus `/health` speed, `/ready` and `/metrics` not public, **TLS valid 14+ days**, every 15 min | failed run in Actions + GitHub email |
| **Grafana Cloud alerting** | rules on our logs in Loki: error rate, slow API, login failures, error bursts, failed backup ([rule file](../infra/monitoring/alerts/loki-alert-rules.yaml)) | contact point: team email |
| **healthchecks.io** | `mongo-backup` heartbeat (and later other CronJobs) | team email |
| **MongoDB Atlas** | project alerts (connections, storage, host down) | Atlas project owner email (the lead) -> forward to the group |
| **kubectl** (manual, daily) | pods, restarts, autoscaler, jobs | - (daily check, section 5) |
| **Prometheus** (after MVP) | rules in `infra/monitoring/alert-rules.yml` | later: Alertmanager -> email |

Until Prometheus exists, **cluster** alerts (pods, nodes, memory, disk) are **checked by hand** once a day (section 5). Everything users feel (site down, errors, speed) and the backup are **automatic**.

## 3. Alert rules

### Availability

| Alert | Condition | For | Severity | First action |
|---|---|---|---|---|
| `SiteDown` | `/health` not 200 from UptimeRobot (the ingress sends exact `/health` to the api, PR #18) | 2 checks (10 min) | critical | `kubectl get pods -n remotebpo`, ingress, node status |
| `NodeNotReady` | a node is `NotReady` (staging has only 1-2 free VMs, so a node down = everything down) | 5 min | critical | `kubectl get nodes`, then the Oracle Cloud console (instance stopped or reclaimed?) |
| `WebDown` | home page not 200 | 2 checks | critical | `kubectl logs -n remotebpo -l app=web --tail=100` |
| `ApiNotReady` | an api pod `READY 0/1` (`/ready` fails: MongoDB or Redis down) | 5 min | critical | `kubectl describe pod`, Atlas status and Network Access (cluster IP allowed?), Redis pod |
| `CrashLoop` | a pod restarted > 3 times in 15 min | 15 min | critical | `kubectl logs <pod> --previous` |
| `TlsExpiresSoon` | certificate expires in < 14 days (our check script, `MIN_TLS_DAYS=14`) | - | warning | check cert-manager `kubectl get certificate -A` |
| `OracleIdleReclaim` | Oracle may reclaim Always Free instances that stay idle with very low CPU for a long time; a quiet staging cluster can look idle | - | warning (standing) | watch Oracle Cloud notification emails; check `kubectl get nodes` after quiet periods |

### Errors and speed

Automatic from our logs: Grafana Cloud runs the rules in [`loki-alert-rules.yaml`](../infra/monitoring/alerts/loki-alert-rules.yaml) every minute. They use the same queries as the dashboard, so an alert and its dashboard panel always agree.

| Alert | Condition | For | Severity | First action |
|---|---|---|---|---|
| `HighErrorRate` | > 5% of API requests return 5xx, and at least 20 requests in 5 min (so 1 error out of 2 requests on a quiet site does not page anyone) | 5 min | critical | `kubectl logs ... \| grep '"level":"error"'`, use `requestId` to follow one request |
| `SlowApi` | p95 `durationMs` > 300 ms (SRS D.1) | 10 min | warning | Atlas Performance Advisor / slow queries, check that queries use indexes |
| `LoginFailuresSpike` | > 50 failed logins (`401` on `/api/v1/auth/login`) in 5 min, all users | 5 min | warning | possible brute force: tell Navod, check rate limiting |
| `ErrorLogBurst` | > 20 `level=error` log lines in 5 min from one app (errors that are not HTTP 5xx) | 5 min | warning | Grafana Explore: `{namespace="remotebpo", level="error"}` |

### Capacity

| Alert | Condition | For | Severity | First action |
|---|---|---|---|---|
| `AutoscalerAtMax` | `api` HPA at 4/4 replicas | 15 min | warning | `kubectl top pods`, check for a slow query or a traffic spike |
| `PodNearMemoryLimit` | pod memory > 85% of its limit | 10 min | warning | memory leak? compare with the last deploy |
| `NodeDiskFull` | node disk > 80% | 10 min | warning | old images: `sudo k3s crictl rmi --prune` |
| `DatabaseNearFreeLimit` | Atlas storage > 80% of the free cluster (512 MB) | - | warning | remove test/seed data (`seed --reset`), check unused indexes, ask the lead about a paid tier |
| `DatabaseConnections` | Atlas connections > 80% of the free limit (500) | 10 min | warning | check `maxPoolSize` in `MONGODB_URI` x number of api pods, look for connection leaks |

### Data safety

| Alert | Condition | For | Severity | First action |
|---|---|---|---|---|
| `BackupFailed` | the `mongo-backup` job logged a `level=error` line (Grafana rule), or the Job status is `Failed` | - | critical | `kubectl logs -n remotebpo job/<name>`, [backup runbook section 8](runbooks/backup-restore.md#8-if-something-fails) |
| `BackupMissing` | no healthchecks.io ping for 26 hours (also catches a job that never started) | 26 h | critical | same as above, check the CronJob was not suspended: `kubectl get cronjob mongo-backup -n remotebpo` |
| `RestoreTestOverdue` | last restore test > 35 days ago | - | warning | run [runbook section 6](runbooks/backup-restore.md#6-monthly-restore-test-30-minutes) |
| `AtlasNoBackups` | Atlas free (M0) clusters have **no automatic backups**, so our own backup job is the only copy | - | warning (standing) | check the backup job daily until the cluster has managed backups |

### Security (with Navod)

| Alert | Condition | Severity | First action |
|---|---|---|---|
| `SecretScanFailed` | gitleaks check failed on a PR or push | critical | [secrets.md section 7](secrets.md): rotate first, then remove |
| `InternalEndpointPublic` | our check script finds `/ready` or `/metrics` reachable from the internet | critical | fix the ingress so only exact `/health` and `/api` go to the api ([uptime runbook section 4](runbooks/uptime-checks.md)); tell Navod |
| `DependencyCritical` | critical vulnerability in a dependency scan (Days 9-10) | warning | update the package, tell Navod |

## 4. What an alert message contains

```
[CRITICAL] SiteDown - staging
What: https://<staging-domain>/health returned 503 for 10 minutes
Since: 2026-11-20 14:05 (Sri Lanka time)
First action: kubectl get pods -n remotebpo
Runbook: docs/alerting.md#availability
```

No passwords, tokens, connection strings or personal data in alert messages.

## 5. Daily manual check (until Prometheus, 5 minutes)

```bash
kubectl get nodes                                # all Ready
kubectl get pods -n remotebpo                    # all READY, RESTARTS not growing
kubectl get hpa -n remotebpo                     # replicas below the max
kubectl top pods -n remotebpo                    # memory well below limits
kubectl get cronjob mongo-backup -n remotebpo     # LAST SCHEDULE < 24h ago
kubectl get jobs -n remotebpo -l app=mongo-backup # last backup job 1/1
kubectl get events -n remotebpo --field-selector type=Warning   # failed probes, image pull errors
```

Plus: UptimeRobot dashboard green, last `uptime` run in GitHub Actions green, Grafana **Alerting -> Alert rules** all `Normal`, healthchecks.io green, Atlas metrics (connections, storage).

## 6. When an alert fires

1. **Acknowledge** in the group: "I'm looking at SiteDown".
2. Do the **first action** from the table. Use `requestId` from the logs to follow a failing request.
3. Fix or roll back: `kubectl rollout undo deployment/api -n remotebpo` if it started after a deploy.
   This fixes the cluster now, but the next CI deploy would apply the bad image again: also revert the commit in Git,
   or pin the previous image tag in the staging overlay, until the fix is merged.
4. Post **resolved** with one line: cause and fix.
5. If it was critical: short write-up in `docs/runbooks/` (what, why, how to prevent).

## 7. Setting up the log alerts in Grafana Cloud (one time, 15 minutes)

Needs: the staging cluster sending logs to Grafana Cloud ([centralized logs runbook](runbooks/centralized-logs.md)).

1. **Contact point:** Grafana -> **Alerting -> Contact points -> + Add contact point**. Name `remotebpo-team`, type **Email**, the team email. Click **Test** and check the email arrives.
2. **Notification policy:** Alerting -> Notification policies -> set the default contact point to `remotebpo-team`.
3. **Rules:** for each rule in [`loki-alert-rules.yaml`](../infra/monitoring/alerts/loki-alert-rules.yaml): Alerting -> Alert rules -> **New alert rule** -> data source = the **Logs (Loki)** data source -> paste the `expr` -> set the same **pending period** (`for`), the `severity` label and the `summary` / `first_action` / `runbook` annotations. Folder: `remotebpo`.
   Or upload the whole file with `lokitool` (comes with Loki), using a Grafana Cloud access policy token with `rules:write` only:

   ```bash
   export LOKI_ADDRESS=<Loki URL of the stack> LOKI_TENANT_ID=<Logs user ID> LOKI_API_KEY=<token>   # shell only, never in Git
   lokitool rules lint infra/monitoring/alerts/loki-alert-rules.yaml
   lokitool rules sync infra/monitoring/alerts/loki-alert-rules.yaml
   ```
   (`lokitool rules --help` shows the exact flags for your version.)
4. **Test:** in Grafana, open each rule -> **Preview**: it shows the current value and `Normal`. Then make the API return a few 500s in staging (or wait for real traffic) and check `HighErrorRate` goes `Pending` -> `Firing` and the email arrives.

How the rules were tested (Day 12): local Loki 3.3 with the ruler and the same rule file, fed with log lines shaped exactly like Alloy's output:

| Test logs | Expected | Result |
|---|---|---|
| quiet site: 1 ok + 1 error request (50%, but only 2 requests), backup `info` line | no alert | none firing |
| normal traffic: 100 fast ok requests, 3 wrong passwords | no alert | none firing |
| incident: 30 x 503 at 900 ms, 60 failed logins, 40 slow requests, backup `error` line | all 5 fire | `HighErrorRate`, `SlowApi`, `LoginFailuresSpike`, `ErrorLogBurst`, `BackupFailed` firing |

## 8. Final check: where each alert runs

| Alert | Runs | Status |
|---|---|---|
| `SiteDown`, `WebDown` | UptimeRobot + our check script | ready, needs the staging domain |
| `TlsExpiresSoon`, `InternalEndpointPublic` | our check script (GitHub Actions) | ready (PR #22), needs the `STAGING_URL` variable |
| `HighErrorRate`, `SlowApi`, `LoginFailuresSpike`, `ErrorLogBurst` | Grafana Cloud log rules | ready and tested, load them when logs flow (section 7) |
| `BackupFailed` | Grafana Cloud log rule + Job status | ready and tested, needs the `mongo-backup` CronJob |
| `BackupMissing` | healthchecks.io | needs the account and the CronJob |
| `DatabaseNearFreeLimit`, `DatabaseConnections` | Atlas project alerts | set in Atlas by the project owner (lead) |
| `NodeNotReady`, `ApiNotReady`, `CrashLoop`, `AutoscalerAtMax`, `PodNearMemoryLimit`, `NodeDiskFull` | daily manual check (section 5) | manual until Prometheus (after MVP) |
| `SecretScanFailed` | gitleaks in CI | ready |
| `RestoreTestOverdue`, `OracleIdleReclaim`, `AtlasNoBackups`, `DependencyCritical` | people (monthly / standing) | process, no tool |

## 9. Open items

- [ ] Staging domain known -> create UptimeRobot monitors (Suvethica)
- [ ] healthchecks.io account owned by the company email (lead), backup check created (Suvethica)
- [ ] Decide who receives alerts and who is "on duty" each week (lead)
- [ ] Grafana Cloud: contact point + log alert rules (section 7), once logs flow from staging (Suvethica)
- [ ] After MVP: Prometheus + Alertmanager with the rules in `infra/monitoring/alert-rules.yml` (Suvethica + Dulieka)
