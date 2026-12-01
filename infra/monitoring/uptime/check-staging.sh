#!/usr/bin/env bash
# Uptime / smoke check for staging (or any environment). Runbook: docs/runbooks/uptime-checks.md
#
# Usage:  check-staging.sh https://staging.example.com
#         (or set STAGING_URL instead of the argument)
# Exit code: 0 = all checks passed, 1 = at least one check failed, 2 = bad usage
#
# Optional env:
#   MAX_HEALTH_MS  slowest acceptable /health response in ms (default 2000)
#   MIN_TLS_DAYS   warn-as-failure when the certificate expires sooner (default 14)
set -uo pipefail

BASE="${1:-${STAGING_URL:-}}"
BASE="${BASE%/}"
MAX_HEALTH_MS="${MAX_HEALTH_MS:-2000}"
MIN_TLS_DAYS="${MIN_TLS_DAYS:-14}"

if [ -z "$BASE" ]; then
  echo "usage: $0 https://<staging-domain>   (or set STAGING_URL)" >&2
  exit 2
fi
command -v curl >/dev/null || { echo "missing command: curl" >&2; exit 2; }

FAILED=0
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

pass() { echo "PASS  $1"; }
fail() {
  echo "FAIL  $1"
  [ -n "${GITHUB_ACTIONS:-}" ] && echo "::error title=Uptime check failed::$1"
  FAILED=$((FAILED + 1))
}

# GET a URL: prints "<status> <milliseconds>", body goes to $TMP/body
get() {
  rm -f "$TMP/body"
  curl -sS -L --max-redirs 3 -m 15 -o "$TMP/body" -w '%{http_code} %{time_total}' "$1" 2>"$TMP/err" \
    | awk '{ printf "%s %d", $1, $2 * 1000 }'
}

echo "Checking $BASE  ($(date -u +%Y-%m-%dT%H:%M:%SZ))"

# 1. API health through the public ingress (exact /health is routed to the api)
read -r code ms < <(get "$BASE/health")
if [ "$code" != "200" ]; then
  if [ "$code" = "000" ]; then fail "/health: no response ($(head -c 150 "$TMP/err"))"; else fail "/health returned $code"; fi
elif ! grep -q '"status":"ok"' "$TMP/body"; then
  fail "/health returned 200 but not {\"status\":\"ok\"} (is it the web app instead of the api?)"
elif [ "$ms" -gt "$MAX_HEALTH_MS" ]; then
  fail "/health is slow: ${ms} ms (limit ${MAX_HEALTH_MS} ms)"
else
  pass "/health ok in ${ms} ms"
fi

# 2. Web home page
read -r code ms < <(get "$BASE/")
if [ "$code" = "200" ]; then pass "home page 200 in ${ms} ms"; else fail "home page returned $( [ "$code" = "000" ] && echo "no response" || echo "$code")"; fi

# 3. Internal endpoints must not be public (docs/monitoring.md)
read -r code ms < <(get "$BASE/ready")
if [ "$code" = "000" ] || [ ! -f "$TMP/body" ]; then echo "SKIP  /ready check (no response)"
elif grep -q '"checks"' "$TMP/body"; then fail "/ready is public: it shows the api's dependency checks"
else pass "/ready not exposed"; fi
read -r code ms < <(get "$BASE/metrics")
if [ "$code" = "000" ] || [ ! -f "$TMP/body" ]; then echo "SKIP  /metrics check (no response)"
elif grep -q 'http_request_duration_seconds\|process_cpu' "$TMP/body"; then fail "/metrics is public: it shows Prometheus metrics"
else pass "/metrics not exposed"; fi

# 4. TLS certificate expiry (https only)
case "$BASE" in
  https://*)
    expiry="$(curl -sv -o /dev/null -m 15 "$BASE/health" 2>&1 | sed -n 's/^\*[[:space:]]*expire date:[[:space:]]*//p' | head -1)"
    if [ -z "$expiry" ]; then
      fail "could not read the TLS certificate expiry date"
    else
      days=$(( ( $(date -d "$expiry" +%s) - $(date +%s) ) / 86400 ))
      if [ "$days" -lt "$MIN_TLS_DAYS" ]; then
        fail "TLS certificate expires in ${days} days (${expiry}); renew it (cert-manager)"
      else
        pass "TLS certificate valid for ${days} more days"
      fi
    fi ;;
  *) echo "SKIP  TLS check (not https)" ;;
esac

if [ "$FAILED" -gt 0 ]; then
  echo "RESULT: ${FAILED} check(s) failed"
  exit 1
fi
echo "RESULT: all checks passed"
