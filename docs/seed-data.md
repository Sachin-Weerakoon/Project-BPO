# Seed data (fake data for local and staging)

- **Owner:** Suvethica (DevOps, Days 5-6), with Sathsarani (models)
- **Status:** v1. For the MongoDB + Mongoose baseline (ADR 0003).
- **Code:** [`apps/api/src/seed/`](../apps/api/src/seed/)

## 1. Rules

1. **Fake data only.** No real candidates, employers, emails, phone numbers or CVs, in any environment (SRS: staging uses synthetic data).
2. All seed emails end with **`@seed.remotebpo.test`** (`.test` can never be a real domain).
3. **Never** run the seed against production. The script refuses when:
   - `NODE_ENV=production` (unless `SEED_ENV=staging` is set on purpose)
   - the database is not local (any `mongodb+srv://` / Atlas URI) unless `SEED_ALLOW_REMOTE=yes`
4. The seed is **repeatable**: the same `SEED` number always gives the same data and the same ids,
   so running it twice updates the same documents instead of creating duplicates.
5. `--reset` deletes **only** the seed documents (by their ids). Real documents are never touched.
6. No passwords in seed data. When login exists, the seed sets one shared **local dev password** from an env variable, hashed by the same code as real users.

## 2. What it creates (default)

| Collection | Count | Notes |
|---|---|---|
| `users` | 36 | 1 admin, 5 employers, 30 candidates |
| `companies` | 5 | 3 verified, 2 pending (admin queue) |
| `jobs` | 20 | mostly published; some draft, paused, closed. BPO process types, languages, shifts, tools, salary |
| `candidateprofiles` | 30 | languages + proficiency, tools, typing speed, remote setup |
| `applications` | about 40 | only to published jobs, one per candidate per job (FR-104), all pipeline statuses |

Change the amounts with `SEED_CANDIDATES`, `SEED_EMPLOYERS`, `SEED_JOBS_PER_COMPANY`, and the data with `SEED`.

## 3. How to run (in `apps/api`)

```bash
node src/seed/run.js            # add or update the seed data
node src/seed/run.js --reset    # remove the seed data
SEED=7 SEED_CANDIDATES=100 node src/seed/run.js
```

It reads `MONGODB_URI` from the root `.env`. Suggested `package.json` scripts: `"seed": "node src/seed/run.js"`, `"seed:reset": "node src/seed/run.js --reset"`.

## 4. Loading seed data, step by step

### 4.1 Your laptop (Docker Compose)

```bash
cp .env.example .env                  # once; MONGODB_URI already matches the compose MongoDB user
docker compose up -d mongodb          # wait until `docker compose ps` shows "healthy"
cd apps/api && npm install            # once
node src/seed/run.js                  # 36 users, 5 companies, 20 jobs, 30 profiles, about 40 applications
```

Check it worked:

```bash
docker compose exec mongodb mongosh -u admin -p devpassword --authenticationDatabase admin remotebpo \
  --quiet --eval 'db.users.countDocuments({ email: /@seed\.remotebpo\.test$/ })'    # 36
```

An error ending in `requires authentication` (e.g. `Command update requires authentication`) means `MONGODB_URI` in your `.env` has no user:
copy it again from `.env.example` (local MongoDB has a password since Docker Compose was added).

### 4.2 Local Kubernetes (Docker Desktop, `infra/k8s/overlays/local`)

Run the seed inside the running api pod, so it uses the same image and `MONGODB_URI`:

```bash
kubectl -n remotebpo exec deploy/api -- env SEED_ENV=staging node src/seed/run.js
```

`SEED_ENV=staging` is needed because the cluster runs with `NODE_ENV=production`. The local MongoDB (`mongo`) counts as local, so no other flag is needed.

### 4.3 Staging (MongoDB Atlas), only with the team's OK

Fake data only, and say in the team channel before and after.

```bash
kubectl -n remotebpo exec deploy/api -- env SEED_ENV=staging SEED_ALLOW_REMOTE=yes node src/seed/run.js
kubectl -n remotebpo exec deploy/api -- env SEED_ENV=staging SEED_ALLOW_REMOTE=yes node src/seed/run.js --reset   # remove it again
```

- The api image must include `src/seed` (copy the whole `src` folder in the Dockerfile).
- Atlas free storage is small: check the size in Atlas after seeding, and use `--reset` when the data is no longer needed.
- The seed command does not print `MONGODB_URI` or any secret.

## 5. For the models (Sathsarani)

- Collection names follow Mongoose defaults for the planned models (`User` -> `users`, `CandidateProfile` -> `candidateprofiles` ...).
  If a model uses another name or field, change `COLLECTIONS` in `run.js` or the field in `fakeData.js`.
- Field names are camelCase and ids are ObjectIds (`ownerId`, `companyId`, `userId`, `jobId`, `candidateId`), dates are real `Date` values.
- The seed writes with the MongoDB driver (no model validation), so after the models exist, add a test that loads
  every seed document into its model and calls `validate()`. That keeps seed data and models in step.

## 6. Tests

```bash
node --test src/seed/seed.test.js                                                   # data + safety rules
MONGODB_URI_TEST=mongodb://127.0.0.1:27017/seed_test node --test src/seed/seed.test.js   # + real database test
```

Checks: same seed = same data, only fake emails, unique emails/slugs/ids, no duplicate applications,
applications only to published jobs, links between documents, the safety guard, running twice does not
duplicate, and `--reset` keeps real documents. Tested on MongoDB 8.
