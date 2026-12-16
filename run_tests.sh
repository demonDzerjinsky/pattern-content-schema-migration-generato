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

# Execute generate_schema_migration.sql with defaults (guarded mode: forward=true, precheck=true)
TMP_DIR="$(mktemp -d)"
TMP_OUT="${TMP_DIR}/guarded.out"
TMP_DDL="${TMP_DIR}/guarded.sql"
TMP_FAIL_RUN="${TMP_DIR}/fail_run.out"
TMP_RB_OUT="${TMP_DIR}/rollback.out"
TMP_RB_DDL="${TMP_DIR}/rollback.sql"
TMP_FWD_ONLY="${TMP_DIR}/forward_only.sql"
TMP_PRE_ONLY="${TMP_DIR}/precheck_only.sql"
trap 'rm -rf "${TMP_DIR}"; cleanup' EXIT

docker exec -i "${CONTAINER_NAME}" psql -U postgres -v ON_ERROR_STOP=1 \
    < "${SCRIPT_DIR}/generate_schema_migration.sql" \
    > "${TMP_OUT}" 2>&1

cat "${TMP_OUT}"

# Strip psql NOTICE prefixes into runnable SQL
sed -n 's/^psql:.*NOTICE:  //p; s/^NOTICE:  //p' "${TMP_OUT}" > "${TMP_DDL}"

# Assert expected warnings, guarded DO block structure, and statements exist
grep -q "WARNING: public.e2e_sample.vc_bounded_over is varchar(5000000)" "${TMP_DDL}"
grep -q "WARNING: public.e2e_sample.txt_col is referenced by view/matview (public.v_e2e_sample)" "${TMP_DDL}"
grep -q "^DO \$\$$" "${TMP_DDL}"
grep -q "v_checks boolean\[\] := ARRAY\[\]::boolean\[\];" "${TMP_DDL}"
grep -q "v_checks\[1\] := NOT EXISTS (SELECT 1 FROM public.e2e_sample AS t WHERE" "${TMP_DDL}"
grep -q "v_all_checks_passed := COALESCE(true = ALL(v_checks), false);" "${TMP_DDL}"
grep -q "IF v_all_checks_passed THEN" "${TMP_DDL}"
grep -q "ALTER TABLE public.e2e_sample ALTER COLUMN vc_unbounded TYPE varchar(4194304);" "${TMP_DDL}"
grep -q "ALTER TABLE public.e2e_sample ALTER COLUMN txt_col TYPE varchar(4194304);" "${TMP_DDL}"
grep -q "ALTER TABLE public.e2e_sample ADD CONSTRAINT chk_e2e_sample_json_col_max_size CHECK (octet_length(json_col::text) <= 4194304);" "${TMP_DDL}"
grep -q "ALTER TABLE public.e2e_sample ADD CONSTRAINT chk_e2e_sample_jsonb_col_max_size CHECK (octet_length(jsonb_col::text) <= 4194304);" "${TMP_DDL}"
grep -q "ALTER TABLE public.e2e_sample ADD CONSTRAINT chk_e2e_sample_text_arr_col_max_size CHECK (octet_length(text_arr_col::text) <= 4194304);" "${TMP_DDL}"
grep -q "ALTER TABLE public.e2e_sample ADD CONSTRAINT chk_e2e_sample_varchar_arr_col_max_size CHECK (octet_length(varchar_arr_col::text) <= 4194304);" "${TMP_DDL}"
grep -q "ALTER TABLE public.e2e_sample ADD CONSTRAINT chk_e2e_sample_jsonb_arr_col_max_size CHECK (octet_length(jsonb_arr_col::text) <= 4194304);" "${TMP_DDL}"
grep -q "Forward migration DDL was skipped." "${TMP_DDL}"
grep -q "^END \$\$;$" "${TMP_DDL}"

# Also generate standalone rollback DDL before mutating schema
sed -e "s/v_generate_forward  boolean := true;/v_generate_forward  boolean := false;/" \
    -e "s/v_generate_precheck boolean := true;/v_generate_precheck boolean := false;/" \
    -e "s/v_generate_rollback boolean := false;/v_generate_rollback boolean := true;/" \
    "${SCRIPT_DIR}/generate_schema_migration.sql" \
    | docker exec -i "${CONTAINER_NAME}" psql -U postgres -v ON_ERROR_STOP=1 \
    > "${TMP_RB_OUT}" 2>&1
sed -n 's/^psql:.*NOTICE:  //p; s/^NOTICE:  //p' "${TMP_RB_OUT}" > "${TMP_RB_DDL}"
grep -q "ALTER TABLE public.e2e_sample ALTER COLUMN vc_unbounded TYPE varchar;" "${TMP_RB_DDL}"
grep -q "ALTER TABLE public.e2e_sample ALTER COLUMN txt_col TYPE text;" "${TMP_RB_DDL}"

# Verify standalone forward-only and precheck-only modes emit plain SQL without DO $$
sed -e "s/v_generate_precheck boolean := true;/v_generate_precheck boolean := false;/" \
    "${SCRIPT_DIR}/generate_schema_migration.sql" \
    | docker exec -i "${CONTAINER_NAME}" psql -U postgres -v ON_ERROR_STOP=1 2>&1 \
    | sed -n 's/^psql:.*NOTICE:  //p; s/^NOTICE:  //p' > "${TMP_FWD_ONLY}"
! grep -q "^DO \$\$$" "${TMP_FWD_ONLY}"
grep -q "^ALTER TABLE public.e2e_sample ALTER COLUMN txt_col TYPE varchar(4194304);$" "${TMP_FWD_ONLY}"

sed -e "s/v_generate_forward  boolean := true;/v_generate_forward  boolean := false;/" \
    "${SCRIPT_DIR}/generate_schema_migration.sql" \
    | docker exec -i "${CONTAINER_NAME}" psql -U postgres -v ON_ERROR_STOP=1 2>&1 \
    | sed -n 's/^psql:.*NOTICE:  //p; s/^NOTICE:  //p' > "${TMP_PRE_ONLY}"
! grep -q "^DO \$\$$" "${TMP_PRE_ONLY}"
grep -q "^SELECT 'e2e_sample' AS table_name, 'txt_col' AS column_name, count(\*) AS violating_rows" "${TMP_PRE_ONLY}"

# Drop dependent view so forward DDL can run when pre-checks pass
docker exec -i "${CONTAINER_NAME}" psql -U postgres -v ON_ERROR_STOP=1 -c "DROP VIEW public.v_e2e_sample;" >/dev/null

# E2E Fail path: insert oversized row (> 4 MiB), run guarded SQL -> must exit 0, log skip notice, and leave schema untouched
docker exec -i "${CONTAINER_NAME}" psql -U postgres -v ON_ERROR_STOP=1 \
    -c "INSERT INTO public.e2e_sample (id, txt_col) VALUES (1, repeat('x', 4194305));" >/dev/null
docker exec -i "${CONTAINER_NAME}" psql -U postgres -v ON_ERROR_STOP=1 \
    < "${TMP_DDL}" > "${TMP_FAIL_RUN}" 2>&1
grep -q "Forward migration DDL was skipped." "${TMP_FAIL_RUN}"

TXT_TYPE="$(docker exec "${CONTAINER_NAME}" psql -U postgres -tAc "SELECT format_type(atttypid, atttypmod) FROM pg_attribute WHERE attrelid = 'public.e2e_sample'::regclass AND attname = 'txt_col';")"
if [ "${TXT_TYPE}" != "text" ]; then
    echo "ERROR: Expected txt_col to remain 'text' on failed pre-check, got '${TXT_TYPE}'" >&2
    exit 1
fi

CHK_COUNT="$(docker exec "${CONTAINER_NAME}" psql -U postgres -tAc "SELECT count(*) FROM pg_constraint WHERE conrelid = 'public.e2e_sample'::regclass AND contype = 'c';")"
if [ "${CHK_COUNT}" != "0" ]; then
    echo "ERROR: Expected 0 CHECK constraints on failed pre-check, got '${CHK_COUNT}'" >&2
    exit 1
fi

# E2E Pass path: remove violating row, re-run the exact same guarded SQL -> must apply all forward DDL
docker exec -i "${CONTAINER_NAME}" psql -U postgres -v ON_ERROR_STOP=1 \
    -c "DELETE FROM public.e2e_sample WHERE id = 1;" >/dev/null
docker exec -i "${CONTAINER_NAME}" psql -U postgres -v ON_ERROR_STOP=1 < "${TMP_DDL}" >/dev/null

TXT_TYPE="$(docker exec "${CONTAINER_NAME}" psql -U postgres -tAc "SELECT format_type(atttypid, atttypmod) FROM pg_attribute WHERE attrelid = 'public.e2e_sample'::regclass AND attname = 'txt_col';")"
if [ "${TXT_TYPE}" != "character varying(4194304)" ]; then
    echo "ERROR: Expected txt_col to become 'character varying(4194304)' on passing pre-check, got '${TXT_TYPE}'" >&2
    exit 1
fi

CHK_COUNT="$(docker exec "${CONTAINER_NAME}" psql -U postgres -tAc "SELECT count(*) FROM pg_constraint WHERE conrelid = 'public.e2e_sample'::regclass AND contype = 'c';")"
if [ "${CHK_COUNT}" != "5" ]; then
    echo "ERROR: Expected 5 CHECK constraints on passing pre-check, got '${CHK_COUNT}'" >&2
    exit 1
fi

# Apply rollback DDL and verify schema reverted
docker exec -i "${CONTAINER_NAME}" psql -U postgres -v ON_ERROR_STOP=1 < "${TMP_RB_DDL}" >/dev/null
TXT_TYPE="$(docker exec "${CONTAINER_NAME}" psql -U postgres -tAc "SELECT format_type(atttypid, atttypmod) FROM pg_attribute WHERE attrelid = 'public.e2e_sample'::regclass AND attname = 'txt_col';")"
if [ "${TXT_TYPE}" != "text" ]; then
    echo "ERROR: Expected txt_col to revert to 'text' after rollback, got '${TXT_TYPE}'" >&2
    exit 1
fi

echo ""
echo "==> ALL DOCKER TESTS PASSED on ${PG_IMAGE}!"
