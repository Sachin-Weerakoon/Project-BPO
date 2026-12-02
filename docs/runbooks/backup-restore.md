# Runbook: database backup and restore

- **Owner:** Suvethica (runbook, scripts), Dulieka (cluster setup), Navod (review of encryption and access)
- **Status:** v2 (Day 11). **MongoDB** (ADR 0003, on the `test-vmain` branch), k3s on Oracle Cloud ([ADR 0002](../decisions/0002-cloud-platform.md)). v1 (PostgreSQL) is kept in section 10 until the database decision is final.
- **Scripts:** [`infra/backup/`](../../infra/backup/)

## 1. Strategy

| Question | Answer |
|---|---|
| What is backed up | the MongoDB database `remotebpo` (every collection, its documents and its indexes) |
| Not backed up | Redis (cache and job queue, rebuilt automatically), container images (rebuilt by CI), Kubernetes objects (in Git) |
| Why we need our own backup | **MongoDB Atlas free tier (M0) has no Atlas backups**, and a MongoDB pod in our cluster has none either. On a paid Atlas tier its backups become the main copy and ours the second copy |
| How | `mongodump --archive --gzip` -> encrypted with **age** -> uploaded to object storage **outside** the cluster and outside Atlas |
| When | daily at **02:00 Sri Lanka time** (Kubernetes CronJob) |
| Kept for | **7 daily + 4 weekly** copies (the Sunday backup is also saved as weekly) |
| Where | Oracle Cloud Object Storage (Always Free, S3-compatible), bucket `remotebpo-backups`, private |
| Encryption key | age key pair. Public key in the CronJob. **Private key**: offline with the lead + team password manager. Never in the cluster |
| Recovery point (RPO) | up to **24 hours** of data can be lost (daily backup) |
| Recovery time (RTO) | about **1 hour** for the staging database size |
| Restore test | before staging go-live, then **monthly** (section 6) |

The private key is **not** stored in the cluster on purpose: someone who gets into the cluster can make backups but cannot read them.

`mongodump` is a logical copy taken while the app is running. For our size (small staging data) that is fine. If one day we need a copy that is exact to the second across all collections, we need a replica set and `--oplog`, or Atlas paid backups.

## 2. Files

| File | What |
|---|---|
| `infra/backup/mongo-backup.sh` | dump -> encrypt -> save document counts -> checksum -> upload -> retention -> heartbeat. Exits with an error if any step fails |
| `infra/backup/mongo-restore-test.sh` | download -> verify checksum -> decrypt -> restore into an **empty test database** -> compare document counts with the backup |
| `infra/backup/Dockerfile.mongo` | image for the CronJob (Alpine + `mongodb-tools` + age + aws-cli). Runs as non-root. **Not built yet** (to do when CI can build it) |
| `infra/backup/cronjob-mongo.example.yaml` | example CronJob for Dulieka's `infra/k8s` |

Each backup is **3 files**:

| File | What |
|---|---|
| `remotebpo-<time>.archive.gz.age` | the encrypted, gzipped dump |
| `...archive.gz.age.counts` | the database name and the number of documents in each collection (no data) |
| `...archive.gz.age.sha256` | checksums of the two files above |

Safety built into the scripts:
- the unencrypted dump is **never written to disk** (streamed from `mongodump` into `age`)
- the connection string is given to the Mongo tools in a temporary file only the script can read, **not on the command line**, so the password does not show in `ps`. Error messages print `<uri hidden>` instead of the connection string
- a **sha256 checksum** is saved with every backup and checked before a restore. Editing the counts file is caught too
- the restore goes into a **different database name** (`remotebpo_restore_test`), so it never touches the original
- the restore script refuses a database that is **not empty**, and a server that is **not localhost** unless `RESTORE_ALLOW_REMOTE=yes`

## 3. One-time setup

### 3.1 Encryption key (DevOps + lead)

```bash
age-keygen -o remotebpo-backup.key        # prints: Public key: age1...
```

- `age1...` (public key) -> secret `BACKUP_AGE_RECIPIENT` (it is safe to share, but keep it with the other settings)
- `remotebpo-backup.key` (private key) -> team password manager **and** an offline copy with the lead. Then delete it from your laptop.
- **If the private key is lost, every backup is useless.** Check both copies exist before the first backup.

### 3.2 Read-only database user

Backups do not need write access. Make a separate user only for backups:

- **Atlas:** Database Access -> Add New Database User -> built-in role **"Only read any database"**, or a custom role with `read` on `remotebpo` only. Network Access: allow the cluster's outbound IP only.
- **MongoDB in our cluster:** a user with the `backup` role (on `admin`), or `read` on `remotebpo`.

If the password has special characters (`@ : / ? # %`), URL-encode them in the connection string (for example `@` -> `%40`).

### 3.3 Bucket (Oracle Cloud Object Storage)

1. Create bucket `remotebpo-backups`: **private**, no public access, versioning off.
2. Create a **Customer Secret Key** for a user that can only write to this bucket (S3-compatible access key + secret).
3. S3 endpoint: `https://<namespace>.compat.objectstorage.<region>.oraclecloud.com`
4. Lifecycle rules (retention):
   - prefix `staging/daily/` -> delete after **8 days**
   - prefix `staging/weekly/` -> delete after **29 days**

### 3.4 Kubernetes Secret `backup-secrets` (created by the pipeline, never committed)

| Key | Value |
|---|---|
| `MONGODB_URI` | connection string of the **backup user** from 3.2, ending with `/remotebpo`. Atlas: `mongodb+srv://backup-user:<password>@<cluster>.mongodb.net/remotebpo` |
| `BACKUP_AGE_RECIPIENT` | `age1...` public key |
| `AWS_ACCESS_KEY_ID`, `AWS_SECRET_ACCESS_KEY` | bucket key from 3.3 |
| `AWS_DEFAULT_REGION` | Oracle region, e.g. `ap-mumbai-1` |
| `S3_ENDPOINT` | endpoint from 3.3 |
| `BACKUP_HEARTBEAT_URL` | healthchecks.io ping URL (section 5) |

### 3.5 CronJob

Build the image from `infra/backup/Dockerfile.mongo`, then apply `infra/backup/cronjob-mongo.example.yaml` (Dulieka moves it into `infra/k8s`). It runs as non-root, with a read-only filesystem, max 30 minutes, 2 retries, never two at once.

## 4. Daily checks (2 minutes)

```bash
kubectl get cronjob mongo-backup -n remotebpo              # LAST SCHEDULE should be < 24h ago
kubectl get jobs -n remotebpo -l app=mongo-backup          # COMPLETIONS 1/1
kubectl logs -n remotebpo job/<job-name>                   # "backup finished", bytes and collections
```

Run a backup now (for example before a risky change to the data):

```bash
kubectl create job -n remotebpo --from=cronjob/mongo-backup mongo-backup-manual-$(date +%s)
```

## 5. Alerts

| Alert | How | Severity |
|---|---|---|
| Backup job failed | CronJob Job status `Failed`; heartbeat not received | critical |
| No backup in 26 hours | **healthchecks.io** (free) check with period 1 day, grace 2 hours. The script pings it only after a successful backup | critical |
| Backup much smaller than usual | compare `bytes` and `collections` in the log with the day before (manual for now) | warning |

Full rules: [`docs/alerting.md`](../alerting.md).

## 6. Monthly restore test (30 minutes)

Do this on your laptop, **never** against Atlas or staging.

```bash
# 1. Empty test MongoDB (stop the project's own mongo container first if it uses port 27017)
docker run -d --name restore-test -p 127.0.0.1:27018:27017 \
  -e MONGO_INITDB_ROOT_USERNAME=admin -e MONGO_INITDB_ROOT_PASSWORD=test mongo:7
sleep 5

# 2. Settings (bucket key in your shell only, never in a file you commit)
export BACKUP_DEST=s3://remotebpo-backups/staging S3_ENDPOINT=<endpoint>
export AWS_ACCESS_KEY_ID=<key> AWS_SECRET_ACCESS_KEY=<secret> AWS_DEFAULT_REGION=<region>
export BACKUP_AGE_IDENTITY=~/remotebpo-backup.key          # from the password manager
export RESTORE_MONGODB_URI='mongodb://admin:test@127.0.0.1:27018/?authSource=admin'

# 3. Restore the latest backup and compare the counts
infra/backup/mongo-restore-test.sh

# 4. Clean up: delete the container AND the private key copy
docker rm -f restore-test
rm ~/remotebpo-backup.key
```

Expected: one `PASS` line per collection (backup count = restored count), last line `restore test passed`.
Record the result in the table in section 9.

The laptop needs `mongodump`/`mongorestore` (MongoDB Database Tools) and `age`:

```bash
sudo apt install age
# MongoDB Database Tools: download the .deb for your Ubuntu version from
# https://www.mongodb.com/try/download/database-tools and install it:
sudo apt install ./mongodb-database-tools-*.deb
```

## 7. Real restore (incident)

Use only when staging data is lost or damaged. **Tell the team first.** Navod and the lead must agree.

1. **Stop writes:** `kubectl scale deployment/api -n remotebpo --replicas=0` (the HPA minimum is 2, so also `kubectl patch hpa api -n remotebpo -p '{"spec":{"minReplicas":1}}'` and scale again if it comes back).
2. **Pick the backup:** the last one **before** the problem (`aws s3 ls .../daily/`, or `weekly/` for older).
3. **Test it first:** run section 6 with that file: `mongo-restore-test.sh remotebpo-<stamp>.archive.gz.age`.
4. **Keep the damaged data:** take a fresh backup of the current state first (`kubectl create job ... --from=cronjob/mongo-backup`). Never delete it before the restore is checked.
5. **Restore:** best into a **new, empty** database (for example `remotebpo_restored`) and point `MONGODB_URI` in the app's secret at it:
   `RESTORE_ALLOW_REMOTE=yes RESTORE_DB=remotebpo_restored mongo-restore-test.sh <file>` with `RESTORE_MONGODB_URI` set to the real server and a user that can write.
   To restore under the original name `remotebpo`, it must be empty first (only with the lead's OK): then `RESTORE_DB=remotebpo`.
6. **Start the app:** update the secret, `kubectl scale deployment/api -n remotebpo --replicas=2`, restore the HPA minimum, check `/ready` and log in to the app.
7. **Write it up:** what happened, which backup, how much data was lost (time between backup and incident).

## 8. If something fails

| Error in the log | Fix |
|---|---|
| `missing command: ...` | the image is wrong: rebuild from `infra/backup/Dockerfile.mongo` |
| `MONGODB_URI must end with /<database name>` | add `/remotebpo` before the `?` in the connection string |
| `mongodump or encryption failed` + `Authentication failed` | wrong user or password in `MONGODB_URI`; special characters not URL-encoded |
| `mongodump or encryption failed` + `server selection` / timeout | Atlas Network Access does not allow the cluster's IP; Atlas cluster paused; wrong host |
| `no collections were dumped` | wrong database name, or the user cannot read it |
| `backup file is too small` | the database is empty or the wrong database: check the URI |
| upload error (`AccessDenied`, `NoSuchBucket`) | bucket key, region or endpoint wrong; key expired |
| `checksum does not match` | file damaged or changed: use the previous backup and report it |
| `decrypt failed` | wrong private key, or the backup was made with another public key |
| `test database ... is not empty` | drop the test database, or set `RESTORE_DB` to a new name |
| `FAIL <collection>` in the count table | the restore is incomplete: read the `mongorestore` error above it (duplicate keys, disk full, user without write access) |

## 9. Restore test log

| Date | Backup file | Collections / counts OK | Time taken | By |
|---|---|---|---|---|
| 2026-12-02 | local test backup (5 collections, 243 documents) | 5/5 PASS, indexes restored, data identical | 1 min | Suvethica |

Day 11 test, MongoDB 8.0 and Database Tools 100.13, on a laptop with auth on and a backup user with only the `backup` role:

- backup -> restore into `remotebpo_restore_test`: all counts match, documents identical, unique and compound indexes restored
- database dropped -> restored under the original name `remotebpo`: everything back
- refused correctly: not-empty target, wrong key, damaged file, edited counts file, server not localhost, bad database name, wrong password, URI without database name, empty database
- a count mismatch is reported as `FAIL` and the script exits with an error
- the password (with `@ ' "` characters) never appeared in logs or files

## 10. PostgreSQL (v1, kept until the database decision is final)

`pg-backup.sh`, `pg-restore-test.sh`, `smoke-checks.sql`, `Dockerfile` and `cronjob.example.yaml` are the v1 scripts for Supabase PostgreSQL (Days 5-6, tested on PostgreSQL 16). They work the same way: set `DATABASE_DIRECT_URL` instead of `MONGODB_URI`, and `RESTORE_DATABASE_URL` + `SMOKE_SQL` for the restore test. If the project stays on MongoDB, delete them in a later PR.
