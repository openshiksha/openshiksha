#!/usr/bin/env bash
# Postgres major upgrade for the production StatefulSet: the runbook in
# docs/ops/postgres-major-upgrade.md, as one script. Runs ON the droplet.
#
#   pg-major-upgrade.sh preflight          read-only; exits non-zero on any blocker
#   CONFIRM=1 pg-major-upgrade.sh upgrade  steps 1-7; rolls back on any failure
#   pg-major-upgrade.sh status             read-only snapshot
#   CONFIRM=1 pg-major-upgrade.sh rollback back to FROM_IMAGE on FROM_PGDATA
#
# Never leaves production half-migrated. A failure before the database switch
# brings the app straight back. A failure after it switches Postgres back to
# FROM_IMAGE on its untouched data directory (TO_PGDATA is a new, separate
# directory) and then brings the app back. Everything is logged under $WORK.
set -Eeuo pipefail

NS="${NS:-openshiksha-prod}"
FROM_IMAGE="${FROM_IMAGE:-postgres:15-alpine}"
FROM_PGDATA="${FROM_PGDATA:-/var/lib/postgresql/data/pgdata}"
TO_IMAGE="${TO_IMAGE:-postgres:18-alpine}"
TO_PGDATA="${TO_PGDATA:-/var/lib/postgresql/data/pgdata18}"
FROM_MAJOR="${FROM_MAJOR:-15}"
TO_MAJOR="${TO_MAJOR:-18}"
APPS=(backend celery-worker celery-beat)
WORK="${WORK:-$HOME/pg-upgrade}"
SITE="${SITE:-https://openshiksha.org/healthz/}"
DUMP_ON_PVC="/var/lib/postgresql/data/pre-upgrade-${FROM_MAJOR}.dump"
CLIENT_POD="pg-upgrade-client"
CLIENT_DUMP="/dump/pre-upgrade.dump"

mkdir -p "$WORK"
if [ -n "${KUBECTL:-}" ]; then read -r -a K <<<"$KUBECTL"
elif command -v kubectl >/dev/null 2>&1; then K=(kubectl)
else K=(sudo k3s kubectl); fi
k() { "${K[@]}" -n "$NS" "$@"; }
log() { printf '%s  %s\n' "$(date -u +%H:%M:%S)" "$*"; }
fail() { log "ERROR: $*"; return 1; }

DB="$(k get cm openshiksha-config -o jsonpath='{.data.POSTGRES_DB}')"
U="$(k get cm openshiksha-config -o jsonpath='{.data.POSTGRES_USER}')"
[ -n "$DB" ] && [ -n "$U" ] || { log "ERROR: POSTGRES_DB / POSTGRES_USER missing from openshiksha-config"; exit 1; }

# One "table=count" line per table in the public schema, sorted.
COUNTS_SQL="SELECT table_name || '=' || (xpath('/row/c/text()', query_to_xml(format('select count(*) as c from public.%I', table_name), false, true, '')))[1]::text FROM information_schema.tables WHERE table_schema='public' AND table_type='BASE TABLE' ORDER BY table_name;"

sql() { k exec postgres-0 -- psql -U "$U" -d "$DB" -At -v ON_ERROR_STOP=1 -c "$1"; }
live_image() { k get sts postgres -o jsonpath='{.spec.template.spec.containers[?(@.name=="postgres")].image}'; }
live_pgdata() { k get sts postgres -o jsonpath='{.spec.template.spec.containers[?(@.name=="postgres")].env[?(@.name=="PGDATA")].value}'; }
server_major() { sql 'show server_version_num' | cut -c1-2; }

wait_db_ready() {
  local i
  for i in $(seq 1 100); do
    k exec postgres-0 -- pg_isready -U "$U" -d "$DB" >/dev/null 2>&1 && return 0
    sleep 3
  done
  fail "postgres-0 did not become ready"
}

# Point the StatefulSet at an image + data directory in ONE patch, so the pod
# never starts one major on the other's directory.
patch_db() {
  log "postgres -> $1 on $2"
  k patch statefulset postgres --type=strategic -p \
    "{\"spec\":{\"template\":{\"spec\":{\"containers\":[{\"name\":\"postgres\",\"image\":\"$1\",\"env\":[{\"name\":\"PGDATA\",\"value\":\"$2\"}]}]}}}}" \
    && k rollout status statefulset/postgres --timeout=420s \
    && wait_db_ready
}

record_replicas() {
  local d
  for d in "${APPS[@]}"; do echo "$d=$(k get deploy "$d" -o jsonpath='{.spec.replicas}')"; done > "$WORK/replicas.env"
}

app_connections() {
  sql "select count(*) from pg_stat_activity where datname = current_database() and pid <> pg_backend_pid() and backend_type = 'client backend'"
}

scale_down() {
  log "stopping ${APPS[*]}"
  k scale deploy "${APPS[@]}" --replicas=0
  local i d n r
  for i in $(seq 1 100); do
    n=0
    for d in "${APPS[@]}"; do r="$(k get deploy "$d" -o jsonpath='{.status.replicas}')"; n=$((n + ${r:-0})); done
    if [ "$n" -eq 0 ] && [ "$(app_connections)" -eq 0 ]; then log "app stopped, no database sessions left"; return 0; fi
    sleep 3
  done
  fail "app pods or database sessions did not drain"
}

scale_up() {
  log "starting the app again ($(tr '\n' ' ' < "$WORK/replicas.env"))"
  local d r
  while IFS='=' read -r d r; do k scale deploy "$d" --replicas="${r:-1}"; done < "$WORK/replicas.env"
  for d in "${APPS[@]}"; do k rollout status deploy/"$d" --timeout=420s; done
}

suspend_backups() { k patch cronjob postgres-backup -p '{"spec":{"suspend":true}}' >/dev/null; log "nightly backup suspended"; }
resume_backups() { k patch cronjob postgres-backup -p '{"spec":{"suspend":false}}' >/dev/null; log "nightly backup resumed"; }
# A backup that is actually dumping right now: a Running pod of a backup job.
# (Counting active Jobs is not enough: a Job whose pod never started, e.g. one
# stuck in ImagePullBackOff, stays "active" forever without touching the DB.)
active_backup_jobs() {
  k get pods --field-selector=status.phase=Running -o jsonpath='{range .items[*]}{.metadata.labels.job-name}{"\n"}{end}' \
    | grep -cE '^(postgres-backup|pg-pre-upgrade|pg-post-upgrade)' || true
}
s3_configured() { [ "$(k get secret openshiksha-secrets -o jsonpath='{.data.S3_ENDPOINT}' | wc -c)" -gt 0 ]; }

start_client_pod() {
  k delete pod "$CLIENT_POD" --ignore-not-found --wait=true >/dev/null
  cat <<EOF | k apply -f - >/dev/null
apiVersion: v1
kind: Pod
metadata:
  name: $CLIENT_POD
spec:
  restartPolicy: Never
  containers:
    - name: c
      image: $TO_IMAGE
      command: ["sleep", "7200"]
      env:
        - name: PGPASSWORD
          valueFrom:
            secretKeyRef: {name: openshiksha-secrets, key: POSTGRES_PASSWORD}
      volumeMounts:
        - {name: dump, mountPath: /dump}
  volumes:
    - {name: dump, emptyDir: {}}
EOF
  k wait --for=condition=Ready "pod/$CLIENT_POD" --timeout=300s >/dev/null
}

run_backup_job() {
  local name="$1"
  if ! s3_configured; then log "S3 not configured: skipping the off-site copy ($name)"; return 0; fi
  # Explicit checks: this also runs under `||`, where set -e does not apply.
  k delete job "$name" --ignore-not-found >/dev/null || return 1
  k create job --from=cronjob/postgres-backup "$name" >/dev/null || return 1
  k wait --for=condition=complete "job/$name" --timeout=900s >/dev/null || { log "backup job $name did not complete"; return 1; }
  log "off-site backup job $name completed"
}

site_ok() { curl -fsS -m 20 -H "X-Forwarded-Proto: https" "$SITE" >/dev/null; }

cmd_preflight() {
  local blockers=0 img pgd major size_b free_kb need_kb work_free_kb
  log "== preflight (read-only) - namespace $NS"
  img="$(live_image)"; pgd="$(live_pgdata)"; major="$(server_major)"
  log "postgres: image=$img PGDATA=$pgd server major=$major ($(sql 'show server_version'))"
  if [ "$major" = "$TO_MAJOR" ] && [ "$img" = "$TO_IMAGE" ]; then log "already on $TO_MAJOR - nothing to do"; ALREADY=1; return 0; fi
  [ "$img" = "$FROM_IMAGE" ] && [ "$pgd" = "$FROM_PGDATA" ] && [ "$major" = "$FROM_MAJOR" ] \
    || { log "BLOCKER: expected $FROM_IMAGE on $FROM_PGDATA (major $FROM_MAJOR)"; blockers=$((blockers + 1)); }
  # A cluster of the target major already in TO_PGDATA was left by an earlier
  # attempt that rolled back: reuse it (pg_restore --clean replaces its
  # contents, and the row-count check still guards the result) rather than
  # deleting anything beside the live data. Any other version is a blocker.
  local leftover
  leftover="$(k exec postgres-0 -- cat "$TO_PGDATA/PG_VERSION" 2>/dev/null || true)"
  if [ -n "$leftover" ]; then
    if [ "$leftover" = "$TO_MAJOR" ]; then
      log "note: $TO_PGDATA holds a Postgres $TO_MAJOR cluster from an earlier attempt; it will be reused"
    else
      log "BLOCKER: $TO_PGDATA holds a Postgres $leftover cluster"; blockers=$((blockers + 1))
    fi
  fi

  size_b="$(sql 'select pg_database_size(current_database())')"
  free_kb="$(k exec postgres-0 -- df -Pk /var/lib/postgresql/data | awk 'NR==2 {print $4}')"
  need_kb=$(( size_b * 4 / 1024 + 204800 ))
  log "database $(sql 'select pg_size_pretty(pg_database_size(current_database()))'); PVC free $((free_kb / 1024)) MB (need >= $((need_kb / 1024)) MB)"
  [ "$free_kb" -ge "$need_kb" ] || { log "BLOCKER: not enough free space on the PVC"; blockers=$((blockers + 1)); }
  work_free_kb="$(df -Pk "$WORK" | awk 'NR==2 {print $4}')"
  [ "$work_free_kb" -ge $(( size_b * 2 / 1024 + 102400 )) ] || { log "BLOCKER: not enough free space in $WORK"; blockers=$((blockers + 1)); }

  sql "$COUNTS_SQL" > "$WORK/preflight-counts.txt"
  log "tables: $(wc -l < "$WORK/preflight-counts.txt"), rows: $(awk -F= '{s += $2} END {print s + 0}' "$WORK/preflight-counts.txt")"
  local d
  for d in "${APPS[@]}"; do
    log "deploy/$d replicas=$(k get deploy "$d" -o jsonpath='{.spec.replicas}') ready=$(k get deploy "$d" -o jsonpath='{.status.readyReplicas}')"
  done
  [ "$(k get secret openshiksha-secrets -o jsonpath='{.data.POSTGRES_PASSWORD}' | wc -c)" -gt 0 ] \
    || { log "BLOCKER: POSTGRES_PASSWORD missing from openshiksha-secrets"; blockers=$((blockers + 1)); }
  log "backup cronjob: suspended=$(k get cronjob postgres-backup -o jsonpath='{.spec.suspend}') last success=$(k get cronjob postgres-backup -o jsonpath='{.status.lastSuccessfulTime}')"
  log "off-site (S3) backups: $(s3_configured && echo configured || echo 'NOT configured - the copies will stay on this droplet')"
  [ "$(active_backup_jobs)" -eq 0 ] || { log "BLOCKER: a backup job is running right now"; blockers=$((blockers + 1)); }
  if site_ok; then log "site healthz: OK"; else log "BLOCKER: site healthz failing before we start"; blockers=$((blockers + 1)); fi

  if [ "$blockers" -gt 0 ]; then log "== $blockers blocker(s): NOT safe to upgrade"; return 1; fi
  log "== preflight passed: safe to upgrade"
}

PHASE="pre"
DONE=0
ALREADY=0
on_exit() {
  local rc=$?
  [ "$DONE" = 1 ] && return 0
  [ "$PHASE" = "pre" ] && { k delete pod "$CLIENT_POD" --ignore-not-found >/dev/null 2>&1 || true; return 0; }
  set +e
  log "!! upgrade failed during phase '$PHASE' (exit $rc) - restoring service"
  if [ "$PHASE" = "verifying" ]; then k scale deploy "${APPS[@]}" --replicas=0; sleep 10; fi
  if [ "$PHASE" = "switched" ] || [ "$PHASE" = "verifying" ]; then
    patch_db "$FROM_IMAGE" "$FROM_PGDATA" || log "!! could not switch back automatically: run CONFIRM=1 $0 rollback"
  fi
  scale_up
  resume_backups
  k delete pod "$CLIENT_POD" --ignore-not-found >/dev/null 2>&1
  if site_ok; then log "service restored on $(live_image) - site healthz OK"; else log "!! site healthz still failing - check now"; fi
  log "nothing was deleted: $FROM_PGDATA is untouched; dumps are in $WORK and $DUMP_ON_PVC"
}

cmd_upgrade() {
  [ "${CONFIRM:-}" = 1 ] || { log "refusing without CONFIRM=1"; exit 2; }
  exec > >(tee -a "$WORK/upgrade-$(date -u +%Y%m%dT%H%M%SZ).log") 2>&1
  trap on_exit EXIT
  cmd_preflight
  if [ "$ALREADY" = 1 ]; then DONE=1; return 0; fi

  log "== pulling $TO_IMAGE (client pod) before any downtime"
  start_client_pod
  k exec "$CLIENT_POD" -- pg_dump --version

  log "== step 1: stop writes"
  record_replicas
  PHASE="stopped"
  suspend_backups
  scale_down

  # Nothing is ever streamed INTO the cluster through `kubectl exec -i`: on
  # this k3s it hung on one call and silently truncated a 620 KB file to 160 KB
  # on another (first attempt, 2026-12-07). The dump is written inside the
  # client pod, restored from there over the database connection, and only
  # streamed OUT (stdout), with an md5 check.
  log "== step 2: copies of the data + row counts"
  sql "$COUNTS_SQL" > "$WORK/counts-before.txt"
  k exec "$CLIENT_POD" -- pg_dump -h postgres -U "$U" -d "$DB" --format=custom --no-owner --no-privileges -f "$CLIENT_DUMP"
  local entries pod_md5 local_md5
  entries="$(k exec "$CLIENT_POD" -- pg_restore --list "$CLIENT_DUMP" | grep -vc '^;' || true)"
  [ "${entries:-0}" -gt 0 ] || fail "dump has no TOC entries"
  k exec "$CLIENT_POD" -- cat "$CLIENT_DUMP" > "$WORK/pre-upgrade.dump"
  pod_md5="$(k exec "$CLIENT_POD" -- md5sum "$CLIENT_DUMP" | cut -d' ' -f1)"
  local_md5="$(md5sum "$WORK/pre-upgrade.dump" | cut -d' ' -f1)"
  [ "$pod_md5" = "$local_md5" ] || fail "copy of the dump on this droplet does not match (md5 $local_md5 vs $pod_md5)"
  log "dump (pg_dump $TO_MAJOR): $(du -h "$WORK/pre-upgrade.dump" | cut -f1), $entries TOC entries, copy on this droplet verified (md5 ${local_md5:0:12})"
  k exec postgres-0 -- pg_dump -U "$U" -d "$DB" --format=custom --no-owner --no-privileges -f "$DUMP_ON_PVC"
  log "second copy written by the database pod itself: $DUMP_ON_PVC"
  run_backup_job "pg-pre-upgrade"

  log "== step 3: switch to $TO_IMAGE on a fresh $TO_PGDATA"
  PHASE="switched"
  patch_db "$TO_IMAGE" "$TO_PGDATA"
  [ "$(server_major)" = "$TO_MAJOR" ] || fail "server is not on $TO_MAJOR after the switch"
  log "now running: $(sql 'show server_version')"

  log "== step 4: restore (pg_restore $TO_MAJOR from the client pod, over the database connection)"
  k exec "$CLIENT_POD" -- pg_restore -h postgres -U "$U" -d "$DB" --clean --if-exists --no-owner "$CLIENT_DUMP" 2> "$WORK/restore.err" \
    || { cat "$WORK/restore.err"; fail "pg_restore reported errors"; }
  log "pg_restore: exit 0"

  log "== step 5: verify"
  sql "$COUNTS_SQL" > "$WORK/counts-after.txt"
  if ! diff "$WORK/counts-before.txt" "$WORK/counts-after.txt"; then fail "row counts differ"; fi
  log "row counts identical: $(wc -l < "$WORK/counts-after.txt") tables, $(awk -F= '{s += $2} END {print s + 0}' "$WORK/counts-after.txt") rows"

  log "== step 6: start the app"
  PHASE="verifying"
  scale_up
  k exec deploy/backend -- python manage.py migrate --check
  log "backend reaches Postgres $TO_MAJOR; no migrations pending"
  site_ok || fail "site healthz failing on $TO_MAJOR"
  log "site healthz: OK"
  # The upgrade has succeeded from here on. Nothing below may roll it back:
  # the app is serving writes on the new major.
  DONE=1

  log "== step 7: backups"
  resume_backups || log "WARNING: could not resume the nightly backup - run: kubectl -n $NS patch cronjob postgres-backup -p '{\"spec\":{\"suspend\":false}}'"
  run_backup_job "pg-post-upgrade" || log "WARNING: the first backup on $TO_MAJOR failed - check the postgres-backup job"
  k delete pod "$CLIENT_POD" --ignore-not-found >/dev/null || true

  log "== DONE: production is on $(sql 'show server_version')."
  log "Next: merge the PR (runbook step 8). In a week: delete $FROM_PGDATA and $DUMP_ON_PVC (step 9)."
}

cmd_rollback() {
  [ "${CONFIRM:-}" = 1 ] || { log "refusing without CONFIRM=1"; exit 2; }
  [ -s "$WORK/replicas.env" ] || record_replicas
  log "== rollback to $FROM_IMAGE on $FROM_PGDATA"
  k scale deploy "${APPS[@]}" --replicas=0
  patch_db "$FROM_IMAGE" "$FROM_PGDATA"
  scale_up
  resume_backups
  log "== rolled back: $(sql 'show server_version')"
}

cmd_status() {
  log "postgres: $(live_image) PGDATA=$(live_pgdata) server=$(sql 'show server_version')"
  local d
  for d in "${APPS[@]}"; do log "deploy/$d replicas=$(k get deploy "$d" -o jsonpath='{.spec.replicas}') ready=$(k get deploy "$d" -o jsonpath='{.status.readyReplicas}')"; done
  log "backup cronjob suspended=$(k get cronjob postgres-backup -o jsonpath='{.spec.suspend}')"
  if site_ok; then log "site healthz: OK"; else log "site healthz: FAILING"; fi
}

case "${1:-}" in
  preflight) cmd_preflight ;;
  upgrade) cmd_upgrade ;;
  rollback) cmd_rollback ;;
  status) cmd_status ;;
  *) echo "usage: $0 preflight | upgrade | status | rollback" >&2; exit 2 ;;
esac
