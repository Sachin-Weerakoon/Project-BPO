#!/usr/bin/env bash
# Restore test: take a MongoDB backup, check it, decrypt it, restore it into an EMPTY test
# database, and check every collection has the same number of documents as at backup time.
# Runbook: docs/runbooks/backup-restore.md
#
# Usage: mongo-restore-test.sh [backup file name or path]   (default: latest in BACKUP_DEST/daily)
#
# Required env:
#   RESTORE_MONGODB_URI   a TEST MongoDB server (never staging or production), without a database
#                         name, e.g. mongodb://admin:devpassword@127.0.0.1:27017/?authSource=admin
#   BACKUP_AGE_IDENTITY   path to the age private key file
#   BACKUP_DEST           s3://bucket/prefix  or  /local/dir
# Optional env:
#   RESTORE_DB            database to restore into (default: remotebpo_restore_test). Must be empty
#   S3_ENDPOINT           S3-compatible endpoint
#   RESTORE_ALLOW_REMOTE  set to "yes" to allow a target that is not localhost
set -euo pipefail
umask 077

log() { printf '{"time":"%s","level":"%s","service":"restore-test","msg":"%s"%s}\n' \
  "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$1" "$2" "${3:-}"; }
fail() { log error "$1"; exit 1; }

: "${RESTORE_MONGODB_URI:?RESTORE_MONGODB_URI is required}"
: "${BACKUP_AGE_IDENTITY:?BACKUP_AGE_IDENTITY is required}"
: "${BACKUP_DEST:?BACKUP_DEST is required}"
RESTORE_DB="${RESTORE_DB:-remotebpo_restore_test}"
[ -r "$BACKUP_AGE_IDENTITY" ] || fail "cannot read BACKUP_AGE_IDENTITY file"
for cmd in mongorestore mongodump age sha256sum; do command -v "$cmd" >/dev/null || fail "missing command: $cmd"; done
case "$RESTORE_DB" in ''|*[!A-Za-z0-9_-]*) fail "RESTORE_DB may only use letters, numbers, _ and -";; esac

# Safety: only restore into a local test server unless told otherwise
case "$RESTORE_MONGODB_URI" in
  mongodb://localhost[:/]*|mongodb://127.0.0.1[:/]*|mongodb://localhost|mongodb://127.0.0.1) ;;
  mongodb://*@localhost[:/]*|mongodb://*@127.0.0.1[:/]*|mongodb://*@localhost|mongodb://*@127.0.0.1) ;;
  *) [ "${RESTORE_ALLOW_REMOTE:-}" = "yes" ] || fail "target is not localhost; set RESTORE_ALLOW_REMOTE=yes if you are sure" ;;
esac

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
# Password stays in a mode-600 config file, not on the command line
printf "uri: '%s'\n" "${RESTORE_MONGODB_URI//\'/\'\'}" > "$WORK/mongo.yaml"
hide_uri() { sed -E 's#mongodb(\+srv)?://[^ ]*#<uri hidden>#g'; }

# The target database must be empty: dump it to nowhere and count the collections it finds
mongodump --config="$WORK/mongo.yaml" --db="$RESTORE_DB" --archive=/dev/null 2> "$WORK/check.log" \
  || { hide_uri < "$WORK/check.log" | tail -3 >&2; fail "cannot connect to the test server"; }
if grep -q "done dumping" "$WORK/check.log"; then
  fail "test database $RESTORE_DB is not empty. Drop it first or set RESTORE_DB to a new name"
fi

EP=(); [ -n "${S3_ENDPOINT:-}" ] && EP=(--endpoint-url "$S3_ENDPOINT")

# 1. Find the backup
FILE="${1:-}"
case "$BACKUP_DEST" in
  s3://*)
    command -v aws >/dev/null || fail "missing command: aws"
    folder=daily; case "$FILE" in weekly/*) folder=weekly;; esac
    if [ -z "$FILE" ]; then
      FILE=$(aws "${EP[@]}" s3 ls "${BACKUP_DEST%/}/daily/" | awk '{print $4}' | grep '\.archive\.gz\.age$' | sort | tail -1 || true)
    fi
    FILE="$(basename "$FILE")"
    [ -n "$FILE" ] || fail "no backup found"
    for f in "$FILE" "$FILE.counts" "$FILE.sha256"; do
      aws "${EP[@]}" s3 cp --only-show-errors "${BACKUP_DEST%/}/$folder/$f" "$WORK/$f"
    done ;;
  *)
    if [ -z "$FILE" ]; then
      FILE=$(find "$BACKUP_DEST/daily" -maxdepth 1 -name '*.archive.gz.age' -printf '%f\n' 2>/dev/null | sort | tail -1 || true)
      [ -n "$FILE" ] || fail "no backup found"
      FILE="$BACKUP_DEST/daily/$FILE"
    elif [ ! -f "$FILE" ]; then
      FILE="$BACKUP_DEST/$FILE"
    fi
    [ -f "$FILE" ] || fail "backup file not found"
    for f in "$FILE.counts" "$FILE.sha256"; do [ -f "$f" ] || fail "missing $(basename "$f") next to the backup"; done
    cp "$FILE" "$FILE.counts" "$FILE.sha256" "$WORK/"
    FILE="$(basename "$FILE")" ;;
esac
log info "restore test started" ",\"file\":\"$FILE\",\"into\":\"$RESTORE_DB\""

# 2. Check the files were not changed or cut short
(cd "$WORK" && sha256sum --check --quiet "$FILE.sha256") || fail "checksum does not match"
SRC_DB=$(sed -n 's/^database //p' "$WORK/$FILE.counts")
[ -n "$SRC_DB" ] || fail "counts file has no database name"

# 3. Decrypt and restore into RESTORE_DB (stream, no plain dump on disk).
#    --nsFrom/--nsTo rename remotebpo.* to remotebpo_restore_test.*, so the original name is never touched.
age --decrypt --identity "$BACKUP_AGE_IDENTITY" "$WORK/$FILE" > /dev/null 2> "$WORK/age.log" \
  || fail "decrypt failed (wrong key or damaged file)"
if ! age --decrypt --identity "$BACKUP_AGE_IDENTITY" "$WORK/$FILE" \
     | mongorestore --config="$WORK/mongo.yaml" --archive --gzip \
         --nsInclude="${SRC_DB}.*" --nsFrom="${SRC_DB}.*" --nsTo="${RESTORE_DB}.*" \
         2> "$WORK/restore.log"; then
  hide_uri < "$WORK/restore.log" | tail -5 >&2
  fail "restore failed"
fi

# 4. Compare document counts with the counts saved at backup time.
#    mongorestore logs e.g. "finished restoring remotebpo_restore_test.users (12 documents, 0 failures)"
sed -nE 's/.*finished restoring ([^ ]+) \(([0-9]+) documents?, ([0-9]+) failures?\).*/\1 \2 \3/p' \
  "$WORK/restore.log" | sort > "$WORK/restored"

FAILED=0; COLLECTIONS=0
echo "Collection                       backup  restored"
while read -r ns expected; do
  [ "$ns" = "database" ] && continue
  coll="${ns#"$SRC_DB".}"
  got=$(awk -v n="${RESTORE_DB}.${coll}" '$1==n {print $2; exit}' "$WORK/restored")
  bad=$(awk -v n="${RESTORE_DB}.${coll}" '$1==n {print $3; exit}' "$WORK/restored")
  COLLECTIONS=$((COLLECTIONS+1))
  if [ "${got:-x}" = "$expected" ] && [ "${bad:-0}" = "0" ]; then
    printf '  PASS  %-26s %6s  %8s\n' "$coll" "$expected" "$got"
  else
    printf '  FAIL  %-26s %6s  %8s  (failures: %s)\n' "$coll" "$expected" "${got:-missing}" "${bad:-?}"
    FAILED=$((FAILED+1))
  fi
done < "$WORK/$FILE.counts"

[ "$COLLECTIONS" -gt 0 ] || fail "counts file lists no collections"
[ "$FAILED" -eq 0 ] || fail "$FAILED collection(s) do not match the backup"

# Indexes are restored too: mongorestore prints one line per collection it builds indexes for
IDX=$(grep -c "restoring indexes for collection" "$WORK/restore.log" || true)
log info "restore test passed" ",\"file\":\"$FILE\",\"collections\":$COLLECTIONS,\"collections_with_indexes\":$IDX,\"into\":\"$RESTORE_DB\""
if [ "$RESTORE_DB" = "$SRC_DB" ]; then
  echo "Done. $RESTORE_DB is restored. Start the API and check the app works."
else
  echo "Done. Look at the data in $RESTORE_DB if you want, then drop it: it is only a test copy."
fi
