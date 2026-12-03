# Monitoring

Plan: [docs/monitoring.md](../../docs/monitoring.md). Staging: **k3s (Kubernetes) on Oracle Cloud + MongoDB Atlas** ([ADR 0002 v3](../../docs/decisions/0002-cloud-platform.md), ADR 0003).
Alerts: [docs/alerting.md](../../docs/alerting.md).

| File | What |
|---|---|
| `prometheus.yml` | (after MVP) finds api pods with Kubernetes service discovery and scrapes `/metrics` (inside the cluster only) |
| `alerts/loki-alert-rules.yaml` | **log alerts used now** (Grafana Cloud): 5xx rate, slow API, login failures, error bursts, failed backup. Tested |
| `dashboards/remotebpo-api.json` | Grafana dashboard for the API ([dashboards.md](../../docs/dashboards.md)) |
| `alert-rules.yml` | Prometheus alerts, placeholder for after the MVP |
| `docker-compose.monitoring.yml` | optional Prometheus for **local** testing only (profile `monitoring`, localhost port) |

**Free options for staging now (no Prometheus needed):**

| What | Tool |
|---|---|
| Site up | UptimeRobot on the public `/health` |
| Pods and nodes | `kubectl top pods` / `kubectl top nodes` (k3s metrics-server), `kubectl get pods` for restarts |
| Database | Atlas dashboard and project alerts: connections, slow queries, storage |
| Servers | Oracle Cloud monitoring: CPU, memory, disk |

**CloudWatch option:** only if we move to AWS (ADR 0002 option E). Then send container logs to CloudWatch and use CloudWatch alarms for the same rules.
