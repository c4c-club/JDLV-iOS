#!/usr/bin/env bash
# T14: initialize ephemeral PostgreSQL CI test databases. NEVER point at production.
# Required: JDLV_PG_ADMIN_HOST/PORT/USER/PASS (or local brew trust), JDLV_TEST_PG_USER,
# JDLV_TEST_PG_PASS, JDLV_TEST_PG_JDB (default jdlv_jdb_it), JDLV_TEST_PG_SHT (default jdlv_sht_it).
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
ADMIN_HOST="${JDLV_PG_ADMIN_HOST:-127.0.0.1}"
ADMIN_PORT="${JDLV_PG_ADMIN_PORT:-5432}"
ADMIN_USER="${JDLV_PG_ADMIN_USER:-postgres}"
JDB="${JDLV_TEST_PG_JDB:-jdlv_jdb_it}"
SHT="${JDLV_TEST_PG_SHT:-jdlv_sht_it}"
ROLE="${JDLV_TEST_PG_USER:-jdlv_it}"
PASS="${JDLV_TEST_PG_PASS:?JDLV_TEST_PG_PASS is required}"
export PGPASSWORD="${JDLV_PG_ADMIN_PASS:-}"
psql_admin() { psql -v ON_ERROR_STOP=1 -h "$ADMIN_HOST" -p "$ADMIN_PORT" -U "$ADMIN_USER" "$@"; }
psql_admin -d postgres -c "CREATE ROLE $ROLE LOGIN PASSWORD '$PASS';" 2>/dev/null || psql_admin -d postgres -c "ALTER ROLE $ROLE WITH LOGIN PASSWORD '$PASS';"
psql_admin -d postgres -c "CREATE DATABASE $JDB OWNER $ROLE;" 2>/dev/null || true
psql_admin -d postgres -c "CREATE DATABASE $SHT OWNER $ROLE;" 2>/dev/null || true
for DB in "$JDB" "$SHT"; do
  psql_admin -d "$DB" -f "$ROOT/scripts/pg_test_fixture.sql"
  psql_admin -d "$DB" -c "ALTER ROLE $ROLE SET default_transaction_read_only=on; ALTER ROLE $ROLE SET statement_timeout='8s'; ALTER ROLE $ROLE SET hnsw.ef_search=100; ALTER ROLE $ROLE SET hnsw.iterative_scan=relaxed_order; ALTER ROLE $ROLE SET plan_cache_mode=force_custom_plan;"
  psql_admin -d "$DB" -c "GRANT CONNECT ON DATABASE $DB TO $ROLE; GRANT USAGE ON SCHEMA public TO $ROLE; GRANT SELECT ON ALL TABLES IN SCHEMA public TO $ROLE;"
  PGPASSWORD="$PASS" psql -v ON_ERROR_STOP=1 -h "$ADMIN_HOST" -p "$ADMIN_PORT" -U "$ROLE" -d "$DB" -c 'SELECT 1' >/dev/null
done
echo "PostgreSQL test fixture ready: $JDB $SHT"
