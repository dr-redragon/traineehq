#!/usr/bin/env bash
#
# Verify 20261204090000_register_app_shared_backend.sql: TraineeHQ and The
# Register app on one backend. Builds the whole schema (baseline and every
# migration, the shared-backend one applied twice for idempotency) in a
# throwaway PostgreSQL 16 cluster, then runs on separate copies of it:
#
#   register-app-assertions.sql   the app's own schema tests (a copy of
#                                 register-app/supabase/test/assertions.sql)
#   shared-backend-assertions.sql what the merge changes for TraineeHQ
#
# Nothing touches a real Supabase project and no credentials are needed.
#
#   ./scripts/verify-shared-backend.sh
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PGBIN="${PGBIN:-/usr/lib/postgresql/16/bin}"
PORT="${PGPORT:-55435}"
SCHEMA="$REPO_ROOT/supabase/schema"
MIGRATIONS="$REPO_ROOT/supabase/migrations"
SHARED="$MIGRATIONS/20261204090000_register_app_shared_backend.sql"

[ -x "$PGBIN/initdb" ] || { echo "initdb not found in $PGBIN — set PGBIN"; exit 1; }

WORKDIR="$(mktemp -d /tmp/shared-verify.XXXXXX)"
PGDATA="$WORKDIR/data"
SOCKET="$WORKDIR/sock"
mkdir -p "$SOCKET"

RUNAS=""
if [ "$(id -u)" = "0" ]; then
  RUNAS="postgres"
  chown -R postgres:postgres "$WORKDIR"
  chmod -R a+rX "$REPO_ROOT/supabase"
fi
run() { if [ -n "$RUNAS" ]; then su "$RUNAS" -c "$*"; else bash -c "$*"; fi; }
cleanup() {
  run "$PGBIN/pg_ctl -D $PGDATA -s -m immediate stop" >/dev/null 2>&1 || true
  rm -rf "$WORKDIR"
}
trap cleanup EXIT

run "$PGBIN/initdb -D $PGDATA -U postgres --auth=trust -E UTF8" >/dev/null
run "$PGBIN/pg_ctl -D $PGDATA -o '-p $PORT -k $SOCKET -c listen_addresses=' -w -s start"

psql_as() {
  local db="$1"; shift
  local cmd="psql -h $SOCKET -p $PORT -U postgres -d $db -v ON_ERROR_STOP=1 -q $*"
  if [ -n "$RUNAS" ]; then su "$RUNAS" -c "$cmd"; else bash -c "$cmd"; fi
}
apply() { echo "  - $(basename "$2")"; psql_as "$1" -f "$2" >/dev/null; }

run "$PGBIN/createdb -h $SOCKET -p $PORT -U postgres shared"

echo "==> schema"
apply shared "$SCHEMA/test/stubs.sql"
apply shared "$SCHEMA/0001_traineehq_baseline.sql"
for f in "$MIGRATIONS"/*.sql; do apply shared "$f"; done
echo "==> idempotency"
apply shared "$SHARED"

echo "==> assertions"
run "psql -h $SOCKET -p $PORT -U postgres -d postgres -q -c 'alter database shared is_template true'"
n=0
for f in register-app-assertions.sql shared-backend-assertions.sql; do
  n=$((n + 1))
  run "$PGBIN/createdb -h $SOCKET -p $PORT -U postgres -T shared assert_$n"
  echo "  - $f"
  psql_as "assert_$n" -f "$SCHEMA/test/$f" 2>&1 | grep -E 'NOTICE:  (ok|all|All)' | sed 's/^.*NOTICE:  /      /'
  [ "${PIPESTATUS[0]}" = "0" ] || { echo "FAIL in $f"; exit 1; }
done

echo
echo "PASS — shared backend verified."
