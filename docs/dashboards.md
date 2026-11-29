# Monitoring dashboard (basic metrics)

- **Owner:** Suvethica (DevOps, Day 9). Review: Dulieka (cluster)
- **Status:** v1. Built on the logs from [centralized logs](runbooks/centralized-logs.md) (Grafana Cloud Logs / Loki).
- **File:** [`infra/monitoring/dashboards/remotebpo-api.json`](../infra/monitoring/dashboards/remotebpo-api.json)

The dashboard turns the API's JSON request logs into basic metrics, so we get charts **without running Prometheus**.
It works as soon as staging logs reach Grafana Cloud.

## 1. Import it (2 minutes)

1. Grafana Cloud → **Dashboards** → **New** → **Import**.
2. **Upload dashboard JSON file**: `infra/monitoring/dashboards/remotebpo-api.json`.
3. Pick the Loki data source (in Grafana Cloud it is called `grafanacloud-<stack>-logs`) → **Import**.
4. The dashboard opens as **RemoteBPO Hub: API overview**. Keep the JSON in Git as the source of truth: after changing panels in Grafana,
   use **Export → Export as JSON** and commit the file.

At the top: **Logs data source** (pick Loki) and **Namespace** (`remotebpo`). The time picker controls every panel.

## 2. What each panel shows

| Section | Panel | Shows | Good / bad |
|---|---|---|---|
| Overview | Requests | API requests in the selected time | for context |
| Overview | Server error rate | % of requests with 5xx | green < 1%, yellow 1-5%, **red ≥ 5%** (alert `HighErrorRate`) |
| Overview | p95 response time | 95% of requests are faster than this | green < 300 ms (SRS D.1), yellow 300-1000 ms, **red > 1 s** (alert `SlowApi`) |
| Overview | Error log lines | lines at level `error` | **red if any** |
| Traffic and errors | Requests per minute | traffic over time | sudden drop to 0 = API or ingress down |
| Traffic and errors | Server error rate (5xx %) | error rate over time, dashed line at 5% | above the line = incident |
| Traffic and errors | Responses by status code | 2xx green, 4xx orange, 5xx red | many 404 = broken links; 5xx = bugs or database down |
| Traffic and errors | Response time (p50 and p95) | median and p95, dashed line at 300 ms | p95 up but p50 flat = a few slow routes |
| Traffic and errors | Log lines by level | info / warn / error from all pods | a jump in error lines is often the first sign |
| Traffic and errors | Failed logins | 401s from `/api/v1/auth/login` | a spike = possible brute force (alert `LoginFailuresSpike`, tell Navod) |
| Where to look | Busiest routes | top 10 routes (IDs grouped as `:id`) | where load comes from |
| Where to look | Errors by route | top 10 route + status pairs with 4xx/5xx | which route to fix first |
| Where to look | Recent errors | newest error lines | open one → copy `requestId` → search it ([runbook](runbooks/centralized-logs.md#3-searching-logs-grafana--explore--loki)) |
| Where to look | Slow requests | requests over 1 second | check that route's database query and indexes |

## 3. Limits

- Health checks (`/health`, `/ready`) are debug logs and are dropped before Loki, so they are **not** counted.
- Metrics come from log lines: if the API stops logging (crash before start), the charts go flat. The **uptime check** (Day 10) covers that.
- Memory, CPU and pod restarts are not in logs: use `kubectl top pods` and `kubectl get pods` until Prometheus is added.
- `route` grouping replaces numeric IDs and 24-character MongoDB IDs with `:id`; other IDs (slugs) still show one row each.

## 4. How it was tested

Tested on 30 Nov 2026 with Loki 3.3.2 and Alloy 1.5.1, using the same Alloy processing as staging
(`infra/k8s/logging/test/config.test.alloy`) and one hour of realistic API logs (1,505 lines: 200/401/404/500,
a slow period and database errors):

- all **15 queries** in the dashboard file (with `$namespace`, `$__auto` and `$__range` filled in) run on Loki without errors and return data
- results match the sample: about 1,470 requests, 2.6% 5xx, p95 about 220 ms, p95 rising to about 625 ms during the slow period
- panel layout checked: unique panel IDs, no overlapping panels, every panel uses the `datasource` variable

Not tested here: the look of the panels in Grafana itself (Grafana could not be installed in the test environment).
Check it once after the first import.
