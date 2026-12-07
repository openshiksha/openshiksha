# Postgres major upgrade runbook (15 → 18)

Production's database is a single-replica `StatefulSet` (`k8s/base/postgres.yaml`)
whose data lives on a 10Gi PVC. **A major upgrade is a data migration, not a tag
bump.** A new major refuses to start on the old major's data directory, so
merging an image change on its own would leave the database down on the next
deploy, because every push to `qa` deploys.

This runbook moves the data into a fresh `pgdata18` directory on the same PVC.
The 15 data stays untouched beside it, so rolling back is a single patch. **The
PR that changes the manifests is merged at step 8, after the data is moved.**
At that point it matches what's already running, so the deploy is a no-op for
Postgres.

**Downtime:** the app is stopped from step 1 to step 6, which takes a few
minutes at the current database size. Avoid 02:00 UTC, when the nightly backup
runs.

## Why 18, and why now

| | 15 (before) | **18 (target)** | 19 |
|---|---|---|---|
| Latest release | 15.20 | **18.7** | 19.0 |
| Supported until | Nov 11, 2027 | **Nov 14, 2030** | Nov 19, 2031 |

- **The backup image is already on 18** (Dependabot #495, June 2026), so
  backups need no change. Every backup taken since then restores cleanly into
  18. Restored into 15, they report an error, as covered below.
- **19** was released on Nov 19, 2026 and has had no bug-fix release yet. Move
  to it later, calmly, with this same runbook.
- Django 6.0 supports PostgreSQL 14 and higher. The app uses no Postgres
  extensions or `django.contrib.postgres` features.

## Rehearsed

[CI run 47729131722](https://github.com/openshiksha/openshiksha/actions/runs/47729131722)
ran these steps on the real schema (`migrate` + `seed_demo_data`), using the
same Postgres images and client flags as the scripts:

- `pg_dump` 18.7 of a Postgres 15 database, restored into Postgres 18 with
  `pg_restore --clean --if-exists --no-owner`: **exit 0, no errors**. Row counts
  were **identical across all 78 tables**, `manage.py migrate --check` was
  clean, and the demo accounts were present.
- The same dump restored into **Postgres 15** exited 1 on
  `unrecognized configuration parameter "transaction_timeout"`, with the data
  complete. That's what today's backups would do in a real restore: succeed, but
  report failure.

## Steps

**Automated:** [`scripts/ops/pg-major-upgrade.sh`](../../scripts/ops/pg-major-upgrade.sh)
runs steps 1–7 below on the droplet. `preflight` is read-only and stops on any
blocker: wrong current version, an existing `pgdata18`, too little disk, a
backup in progress, or the site already unhealthy. `CONFIRM=1 … upgrade` pulls
the new image before any downtime, then runs the steps and verifies each one.
On any failure it switches back to the old major on its untouched data and
restarts the app. `status` and `CONFIRM=1 … rollback` cover afterwards. Every
path was exercised against a mock cluster: success, failure in each phase, each
blocker and a re-run. Each ended with the app running and backups resumed.

```bash
scp scripts/ops/pg-major-upgrade.sh openshiksha:pg-upgrade/   # or pipe it over ssh
ssh openshiksha 'bash pg-upgrade/pg-major-upgrade.sh preflight'
ssh openshiksha 'CONFIRM=1 bash pg-upgrade/pg-major-upgrade.sh upgrade'
```

The manual steps, which the script follows, run on the droplet
(`ssh openshiksha`).

```bash
NS=openshiksha-prod
DB=$(kubectl -n $NS get cm openshiksha-config -o jsonpath='{.data.POSTGRES_DB}')
U=$(kubectl -n $NS get cm openshiksha-config -o jsonpath='{.data.POSTGRES_USER}')
COUNTS="SELECT table_name || '=' || (xpath('/row/c/text()', query_to_xml(format('select count(*) as c from public.%I', table_name), false, true, '')))[1]::text FROM information_schema.tables WHERE table_schema='public' AND table_type='BASE TABLE' ORDER BY table_name;"

kubectl -n $NS exec postgres-0 -- postgres --version      # expect 15.x
```

**1. Stop writes and the nightly backup.** Note the replica counts first, so
step 6 can restore them.

```bash
kubectl -n $NS get deploy backend celery-worker celery-beat -o custom-columns=NAME:.metadata.name,REPLICAS:.spec.replicas
kubectl -n $NS patch cronjob postgres-backup -p '{"spec":{"suspend":true}}'
kubectl -n $NS scale deploy/backend deploy/celery-worker deploy/celery-beat --replicas=0
kubectl -n $NS get pods      # wait until no backend / celery pods remain
```

**2. Take two independent copies of the data, and record row counts.**

```bash
# a) To the PVC, next to the data (survives the switch, read back in step 4).
kubectl -n $NS exec postgres-0 -- pg_dump -U $U -d $DB --format=custom --no-owner --no-privileges \
  -f /var/lib/postgresql/data/pre-upgrade-15.dump
# b) Off the box, to S3, through the normal backup job.
kubectl -n $NS create job --from=cronjob/postgres-backup pg-pre-upgrade
kubectl -n $NS wait --for=condition=complete job/pg-pre-upgrade --timeout=600s
# Row counts on 15, for step 5.
kubectl -n $NS exec postgres-0 -- psql -U $U -d $DB -At -c "$COUNTS" > counts-15.txt
wc -l counts-15.txt
```

**3. Switch the server to 18 on a fresh data directory.** Use one patch, so the
pod never starts 18 on the 15 directory.

```bash
kubectl -n $NS patch statefulset postgres --type=strategic -p '{"spec":{"template":{"spec":{"containers":[{"name":"postgres","image":"postgres:18-alpine","env":[{"name":"PGDATA","value":"/var/lib/postgresql/data/pgdata18"}]}]}}}}'
kubectl -n $NS rollout status statefulset/postgres --timeout=300s
kubectl -n $NS exec postgres-0 -- postgres --version      # expect 18.x
```

The empty 18 cluster is initialised with the same database, user and password,
taken from `openshiksha-config` and `openshiksha-secrets`.

**4. Restore.** This uses `pg_restore` 18 and the same flags as
`scripts/backup/pg_restore.sh`, which is what was rehearsed.

```bash
kubectl -n $NS exec postgres-0 -- pg_restore --clean --if-exists --no-owner -U $U -d $DB \
  /var/lib/postgresql/data/pre-upgrade-15.dump
echo "exit=$?"     # expect 0
```

**5. Verify the data.**

```bash
kubectl -n $NS exec postgres-0 -- psql -U $U -d $DB -At -c "$COUNTS" > counts-18.txt
diff counts-15.txt counts-18.txt && echo "ROW COUNTS IDENTICAL"
```

If anything differs, stop and roll back (below).

**6. Bring the app back, using the replica counts from step 1.** The backend's
`migrate` initContainer runs on start and should report nothing to apply.

```bash
kubectl -n $NS scale deploy/backend --replicas=1
kubectl -n $NS scale deploy/celery-worker deploy/celery-beat --replicas=1
kubectl -n $NS logs deploy/backend -c migrate | tail -3
curl -fsS https://openshiksha.org/healthz/ && echo OK
```

Then sign in to the site and check a page with real data.

**7. Resume backups, and take a first 18-on-18 backup.**

```bash
kubectl -n $NS patch cronjob postgres-backup -p '{"spec":{"suspend":false}}'
kubectl -n $NS create job --from=cronjob/postgres-backup pg-post-upgrade
kubectl -n $NS wait --for=condition=complete job/pg-post-upgrade --timeout=600s
```

**8. Merge the PR.** Its manifests now match the running cluster
(`postgres:18-alpine`, `PGDATA=.../pgdata18`), so the deploy changes nothing
about Postgres.

**9. Clean up after a week of good nightly backups.**

```bash
kubectl -n $NS exec postgres-0 -- rm -rf /var/lib/postgresql/data/pgdata /var/lib/postgresql/data/pre-upgrade-15.dump
kubectl -n $NS delete job pg-pre-upgrade pg-post-upgrade
```

## Rollback (any time before step 9)

```bash
kubectl -n $NS scale deploy/backend deploy/celery-worker deploy/celery-beat --replicas=0
kubectl -n $NS patch statefulset postgres --type=strategic -p '{"spec":{"template":{"spec":{"containers":[{"name":"postgres","image":"postgres:15-alpine","env":[{"name":"PGDATA","value":"/var/lib/postgresql/data/pgdata"}]}]}}}}'
kubectl -n $NS rollout status statefulset/postgres --timeout=300s
kubectl -n $NS scale deploy/backend --replicas=1 && kubectl -n $NS scale deploy/celery-worker deploy/celery-beat --replicas=1
```

15 comes back on its untouched data directory. Anything written while on 18 is
not carried back, so roll back within the maintenance window, or re-dump from
18 first. Don't merge the PR if you roll back.

## Other environments

- **`openshiksha-qa`:** the same manifests apply. If that namespace holds data
  you care about, run this runbook there first with `NS=openshiksha-qa`; it
  makes a good dress rehearsal. Otherwise its next deploy starts with an empty
  18 database.
- **Local development:** `docker-compose.yml` uses a new `postgres18_data`
  volume, and the old 15 volume is left alone. Reseed with
  `docker compose exec backend python manage.py seed_demo_data`.

## Next major (19 and later)

The same steps apply, with the new major and a new `pgdataNN` directory. Move
`backend/Dockerfile.backup` and `docker-compose.yml` in the same PR:
`test_postgres_version_parity` fails CI if the three disagree, and Dependabot
ignores postgres majors for the backup image so it can't drift on its own.
