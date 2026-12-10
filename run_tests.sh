#!/usr/bin/env bash
set -euo pipefail

# =============================================================================
# Docker-based Test Runner for PostgreSQL Schema Migration DDL Generator
# =============================================================================
# Usage:
#   ./run_tests.sh                      # runs against postgres:16-alpine (default)
#   ./run_tests.sh postgres:10-alpine
#   PG_IMAGE=postgres:11-alpine ./run_tests.sh
# =============================================================================

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PG_IMAGE="${1:-${PG_IMAGE:-postgres:16-alpine}}"
CONTAINER_NAME="pg-mig-gen-test-$$"

cleanup() {
    docker rm -f "${CONTAINER_NAME}" >/dev/null 2>&1 || true
}
trap cleanup EXIT

echo "==> Starting PostgreSQL container (${PG_IMAGE})..."
docker run --rm -d \
    --name "${CONTAINER_NAME}" \
    -e POSTGRES_PASSWORD=postgres \
    "${PG_IMAGE}" >/dev/null

echo "==> Waiting for PostgreSQL to accept connections..."
for i in $(seq 1 30); do
    if docker exec "${CONTAINER_NAME}" pg_isready -U postgres >/dev/null 2>&1; then
        break
    fi
    if [ "${i}" -eq 30 ]; then
        echo "ERROR: PostgreSQL did not become ready in time." >&2
        docker logs "${CONTAINER_NAME}" >&2 || true
        exit 1
    fi
    sleep 1
done

docker exec "${CONTAINER_NAME}" psql -U postgres -tAc "SELECT version();"

echo ""
echo "==> [1/2] Running automated SQL test suite (test_generate_schema_migration.sql)..."
docker exec -i "${CONTAINER_NAME}" psql -U postgres -v ON_ERROR_STOP=1 \
    < "${SCRIPT_DIR}/test_generate_schema_migration.sql"

echo ""
echo "==> [2/2] Running end-to-end test of generate_schema_migration.sql itself..."
# Seed fixture objects in public schema (the default v_target_schema)
docker exec -i "${CONTAINER_NAME}" psql -U postgres -v ON_ERROR_STOP=1 <<'SQL'
CREATE TABLE public.e2e_sample (
    id              integer PRIMARY KEY,
    vc_unbounded    varchar,
    vc_bounded_ok   varchar(50),
    vc_bounded_over varchar(5000000),
    txt_col         text,
    json_col        json,
    jsonb_col       jsonb,
    text_arr_col    text[],
    varchar_arr_col varchar[],
    jsonb_arr_col   jsonb[]
);
CREATE VIEW public.v_e2e_sample AS SELECT id, txt_col FROM public.e2e_sample;
SQL

# Execute generate_schema_migration.sql with precheck & rollback also enabled
TMP_OUT="$(mktemp)"
TMP_DDL="$(mktemp)"
trap 'rm -f "${TMP_OUT}" "${TMP_DDL}"; cleanup' EXIT

sed -e "s/v_generate_precheck boolean := false;/v_generate_precheck boolean := true;/" \
    -e "s/v_generate_rollback boolean := false;/v_generate_rollback boolean := true;/" \
    "${SCRIPT_DIR}/generate_schema_migration.sql" \
    | docker exec -i "${CONTAINER_NAME}" psql -U postgres -v ON_ERROR_STOP=1 \
    > "${TMP_OUT}" 2>&1

cat "${TMP_OUT}"

# Strip psql NOTICE prefixes into runnable SQL
sed -n 's/^psql:.*NOTICE:  //p; s/^NOTICE:  //p' "${TMP_OUT}" > "${TMP_DDL}"

# Assert expected warnings and statements exist in actual output
grep -q "WARNING: public.e2e_sample.vc_bounded_over is varchar(5000000)" "${TMP_DDL}"
grep -q "WARNING: public.e2e_sample.txt_col is referenced by view/matview (public.v_e2e_sample)" "${TMP_DDL}"
grep -q "ALTER TABLE public.e2e_sample ALTER COLUMN vc_unbounded TYPE varchar(4194304);" "${TMP_DDL}"
grep -q "ALTER TABLE public.e2e_sample ALTER COLUMN txt_col TYPE varchar(4194304);" "${TMP_DDL}"
grep -q "ALTER TABLE public.e2e_sample ADD CONSTRAINT chk_e2e_sample_json_col_max_size CHECK (octet_length(json_col::text) <= 4194304);" "${TMP_DDL}"
grep -q "ALTER TABLE public.e2e_sample ADD CONSTRAINT chk_e2e_sample_jsonb_col_max_size CHECK (octet_length(jsonb_col::text) <= 4194304);" "${TMP_DDL}"
grep -q "ALTER TABLE public.e2e_sample ADD CONSTRAINT chk_e2e_sample_text_arr_col_max_size CHECK (octet_length(text_arr_col::text) <= 4194304);" "${TMP_DDL}"
grep -q "ALTER TABLE public.e2e_sample ADD CONSTRAINT chk_e2e_sample_varchar_arr_col_max_size CHECK (octet_length(varchar_arr_col::text) <= 4194304);" "${TMP_DDL}"
grep -q "ALTER TABLE public.e2e_sample ADD CONSTRAINT chk_e2e_sample_jsonb_arr_col_max_size CHECK (octet_length(jsonb_arr_col::text) <= 4194304);" "${TMP_DDL}"
grep -q "ALTER TABLE public.e2e_sample ALTER COLUMN vc_unbounded TYPE varchar;" "${TMP_DDL}"
grep -q "ALTER TABLE public.e2e_sample ALTER COLUMN txt_col TYPE text;" "${TMP_DDL}"

# Drop dependent view and execute the extracted SQL (pre-check + forward + rollback)
docker exec -i "${CONTAINER_NAME}" psql -U postgres -v ON_ERROR_STOP=1 -c "DROP VIEW public.v_e2e_sample;" >/dev/null
docker exec -i "${CONTAINER_NAME}" psql -U postgres -v ON_ERROR_STOP=1 < "${TMP_DDL}" >/dev/null

echo ""
echo "==> ALL DOCKER TESTS PASSED on ${PG_IMAGE}!"
