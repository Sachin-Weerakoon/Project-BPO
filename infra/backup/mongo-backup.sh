#!/usr/bin/env bash
# Daily MongoDB backup: mongodump -> encrypt with age -> upload. Runbook: docs/runbooks/backup-restore.md
#
# Required env:
#   MONGODB_URI           connection string WITH the database name, e.g.
#                         mongodb+srv://backup-user:...@cluster0.xxxx.mongodb.net/remotebpo
#                         (use a read-only user: role "backup" or "read" on the database)
#   BACKUP_AGE_RECIPIENT  age public key (age1...). Only the matching private key can decrypt
#   BACKUP_DEST           s3://bucket/prefix  or  /local/dir
# Optional env:
#   S3_ENDPOINT           S3-compatible endpoint (Oracle Object Storage, MinIO ...)
#   BACKUP_HEARTBEAT_URL  pinged after a successful backup (e.g. healthchecks.io)
#   BACKUP_KEEP_DAILY / BACKUP_KEEP_WEEKLY  local dest only: days to keep (default 7 / 28)
#
# Output (3 files per backup):
#   remotebpo-<time>.archive.gz.age   the encrypted, gzipped mongodump archive
#   ...archive.gz.age.counts          database name + document count per collection (no data)
#   ...archive.gz.age.sha256          checksums of the two files above
set -euo pipefail
umask 077

log() { printf '{"time":"%s","level":"%s","service":"backup","msg":"%s"%s}\n' \
  "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$1" "$2" "${3:-}"; }
fail() { log error "$1"; exit 1; }

: "${MONGODB_URI:?MONGODB_URI is required}"
: "${BACKUP_AGE_RECIPIENT:?BACKUP_AGE_RECIPIENT is required}"
: "${BACKUP_DEST:?BACKUP_DEST is required}"

for cmd in mongodump age sha256sum; do command -v "$cmd" >/dev/null || fail "missing command: $cmd"; done
case "$BACKUP_DEST" in s3://*) command -v aws >/dev/null || fail "missing command: aws";; esac

# Database name = the path part of the URI (between the host and "?")
DB="${MONGODB_URI#*://}"; DB="${DB#*/}"; DB="${DB%%\?*}"
case "$DB" in ''|*/*|*@*|*:*) fail "MONGODB_URI must end with /<database name> (e.g. .../remotebpo)";; esac

STAMP="$(date -u +%Y%m%dT%H%M%SZ)"
NAME="remotebpo-${STAMP}.archive.gz.age"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

# The URI has the password: give it to mongodump in a config file (mode 600), not on the
# command line, so it never shows in "ps" or in logs
printf "uri: '%s'\n" "${MONGODB_URI//\'/\'\'}" > "$WORK/mongo.yaml"

log info "backup started" ",\"file\":\"$NAME\",\"database\":\"$DB\""

# Stream: the unencrypted dump is never written to disk
if ! mongodump --config="$WORK/mongo.yaml" --db="$DB" --archive --gzip 2> "$WORK/dump.log" \
     | age --encrypt --recipient "$BACKUP_AGE_RECIPIENT" > "$WORK/$NAME"; then
  sed -E 's#mongodb(\+srv)?://[^ ]*#<uri hidden>#g' "$WORK/dump.log" | tail -5 >&2
  fail "mongodump or encryption failed"
fi
rm -f "$WORK/mongo.yaml"

# Document counts from mongodump's own log, e.g. "done dumping remotebpo.users (12 documents)".
# The restore test compares against this file.
{
  echo "database $DB"
  sed -nE 's/.*done dumping ([^ ]+) \(([0-9]+) documents?\).*/\1 \2/p' "$WORK/dump.log" | sort
} > "$WORK/$NAME.counts"
COLLECTIONS=$(($(wc -l < "$WORK/$NAME.counts") - 1))
[ "$COLLECTIONS" -gt 0 ] || fail "no collections were dumped (wrong database name or empty database?)"

SIZE=$(wc -c < "$WORK/$NAME")
[ "$SIZE" -gt 200 ] || fail "backup file is too small ($SIZE bytes)"
(cd "$WORK" && sha256sum "$NAME" "$NAME.counts" > "$NAME.sha256")

upload() { # $1 = folder (daily|weekly)
  local f
  case "$BACKUP_DEST" in
    s3://*)
      local ep=(); [ -n "${S3_ENDPOINT:-}" ] && ep=(--endpoint-url "$S3_ENDPOINT")
      for f in "$NAME" "$NAME.counts" "$NAME.sha256"; do
        aws "${ep[@]}" s3 cp --only-show-errors "$WORK/$f" "${BACKUP_DEST%/}/$1/$f"
      done ;;
    *)
      mkdir -p "$BACKUP_DEST/$1"
      cp "$WORK/$NAME" "$WORK/$NAME.counts" "$WORK/$NAME.sha256" "$BACKUP_DEST/$1/" ;;
  esac
}

upload daily
[ "$(date -u +%u)" = "7" ] && upload weekly   # Sunday copy, kept longer

# Retention. S3: bucket lifecycle rules (see runbook). Local: delete old files here.
case "$BACKUP_DEST" in
  s3://*) ;;
  *)
    find "$BACKUP_DEST/daily"  -name 'remotebpo-*' -mtime +"${BACKUP_KEEP_DAILY:-7}"  -delete
    [ -d "$BACKUP_DEST/weekly" ] && find "$BACKUP_DEST/weekly" -name 'remotebpo-*' -mtime +"${BACKUP_KEEP_WEEKLY:-28}" -delete ;;
esac

log info "backup finished" ",\"file\":\"$NAME\",\"bytes\":$SIZE,\"collections\":$COLLECTIONS"

if [ -n "${BACKUP_HEARTBEAT_URL:-}" ]; then
  if ! command -v curl >/dev/null || ! curl -fsS -m 10 --retry 3 "$BACKUP_HEARTBEAT_URL" >/dev/null; then
    log warn "heartbeat ping failed"
  fi
fi
