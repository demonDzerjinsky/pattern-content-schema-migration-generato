# PostgreSQL Schema Migration DDL Generator

An anonymous PL/pgSQL (`DO $$ ... END $$;`) script that inspects all regular (non-partitioned) tables in a target PostgreSQL schema and emits migration DDL via `RAISE NOTICE` (one notice per statement or warning) to enforce size limits on string, JSON, and array columns.

- **Compatibility:** PostgreSQL 10+
- **Dependencies:** None (uses `pg_catalog` only, creates no persistent database objects)

## Files

- [`generate_schema_migration.sql`](generate_schema_migration.sql) — Main DDL generator script (`DO $$` block).
- [`test_generate_schema_migration.sql`](test_generate_schema_migration.sql) — Self-contained automated SQL test suite (runs inside a transaction and rolls back cleanly).
- [`run_tests.sh`](run_tests.sh) — Reusable Docker test runner that runs both `test_generate_schema_migration.sql` and an end-to-end execution of `generate_schema_migration.sql`.
- [`goal.md`](goal.md) — Original task specification.

## Configuration

Edit the variables at the top of the `DECLARE` block in `generate_schema_migration.sql`:

| Variable | Type | Default | Description |
| --- | --- | --- | --- |
| `v_target_schema` | `text` | `'public'` | Schema to inspect. Raises an exception if it does not exist. |
| `v_varchar_max_len` | `integer` | `4194304` | Max character length for `varchar(N)` (valid PG range: `1..10485760`). |
| `v_octet_max_bytes` | `integer` | `4194304` | Max serialized UTF-8 byte length (`4 MiB`) for `CHECK` constraints. |
| `v_excluded_tables` | `text[]` | `ARRAY['databasechangelog', 'databasechangeloglock', 'flyway_schema_history']` | Regular table names to skip. Set to `ARRAY[]::text[]` to include all tables. |
| `v_generate_forward` | `boolean` | `true` | Emit forward `ALTER TABLE` migration statements. |
| `v_generate_precheck` | `boolean` | `true` | Emit pre-checks to verify no existing rows violate the limits before migrating. When combined with `v_generate_forward := true`, wraps pre-checks and forward DDL in a guarded `DO $$ ... END $$;` block. |
| `v_generate_rollback` | `boolean` | `false` | Emit rollback `ALTER TABLE` statements (always as a standalone section outside any guarded `DO $$` block) restoring exact original types (`text` vs unbounded `varchar`) and dropping added `CHECK` constraints. |

## Behavior Rules

### Table Scope

- **Included:** Regular non-partitioned base tables (`relkind = 'r' AND NOT relispartition`) not listed in `v_excluded_tables`.
- **Skipped:** Partitioned parent tables, child partitions, views, materialized views, foreign tables, dropped columns, and custom domains.

### Column Type Handling

| Column Type | Forward DDL | Rollback DDL | Notes |
| --- | --- | --- | --- |
| Unbounded `varchar` | `ALTER TABLE s.t ALTER COLUMN c TYPE varchar(<limit>);` | `ALTER TABLE s.t ALTER COLUMN c TYPE varchar;` | Emits `-- WARNING` if referenced by a view or materialized view. |
| `text` | `ALTER TABLE s.t ALTER COLUMN c TYPE varchar(<limit>);` | `ALTER TABLE s.t ALTER COLUMN c TYPE text;` | Emits `-- WARNING` if referenced by a view or materialized view. |
| Bounded `varchar(N)` where `N <= limit` | *(none)* | *(none)* | Skipped silently. |
| Bounded `varchar(N)` where `N > limit` | *(none)* | *(none)* | Emits `-- WARNING` with schema, table, column, and current `N`. |
| `json`, `jsonb`, `text[]`, `varchar[]`, `json[]`, `jsonb[]` | `ALTER TABLE s.t ADD CONSTRAINT <name> CHECK (octet_length(c::text) <= <limit>);` | `ALTER TABLE s.t DROP CONSTRAINT IF EXISTS <name>;` | Skipped if the constraint name already exists in `pg_constraint`. |
| Custom domains | *(none)* | *(none)* | Ignored (`pg_type.typtype = 'b'` & `pg_catalog` only). |

### Output Modes

- **`v_generate_precheck := true` and `v_generate_forward := true` (default — Guarded Migration):** Emits a single PL/pgSQL `DO $$ ... END $$;` block declaring `v_checks boolean[] := ARRAY[]::boolean[];` and `v_all_checks_passed boolean;`. Each target column is verified via short-circuit `v_checks[N] := NOT EXISTS (...)`, the final status is computed with `COALESCE(true = ALL(v_checks), false)`, and all forward `ALTER TABLE` statements run inside `IF v_all_checks_passed THEN ... ELSE RAISE NOTICE '...'; END IF;` (skipping DDL with a summary notice if any column has violating rows).
- **`v_generate_precheck := true` and `v_generate_forward := false`:** Emits standalone `SELECT ... count(*) AS violating_rows` queries to inspect exact violation counts per column.
- **`v_generate_precheck := false` and `v_generate_forward := true`:** Emits standalone `ALTER TABLE` statements without a `DO $$` wrapper.
- **`v_generate_rollback := true`:** Always emits a standalone `-- === ROLLBACK DDL ===` section outside/after any guarded `DO $$` block.

### Constraint Naming

Generated constraint names use the pattern `chk_<table>_<column>_max_size`. If the name exceeds PostgreSQL's 63-byte identifier limit (`NAMEDATALEN - 1`), it is deterministically truncated to ≤ 54 UTF-8 bytes and suffixed with `_<8-char-md5-hash>` to prevent silent truncation collisions.

## Usage

### Using `psql`

1. Adjust the `DECLARE` variables at the top of `generate_schema_migration.sql`.
2. Run against your database:

```bash
psql -h <host> -U <user> -d <dbname> -f generate_schema_migration.sql
```

To strip `NOTICE:  ` prefixes and save the output directly to a `.sql` file:

```bash
psql -h <host> -U <user> -d <dbname> -f generate_schema_migration.sql 2>&1 \
  | sed -n 's/^psql:.*NOTICE:  //p; s/^NOTICE:  //p' \
  > migration.sql
```

### Using GUI Clients (DBeaver, DataGrip, pgAdmin)

Open `generate_schema_migration.sql`, adjust the `DECLARE` variables, and execute it. The generated statements and warnings appear in the client's Output / Messages panel.

## Important PostgreSQL Notes

- **Characters vs. bytes:** `varchar(N)` enforces a **character** count limit, whereas `octet_length(col::text)` enforces a **UTF-8 byte** limit.
- **Locking:** Each generated `ALTER TABLE` runs as an individual statement with immediate validation. `ALTER COLUMN TYPE` rewrites the table under an `ACCESS EXCLUSIVE` lock, and `ADD CONSTRAINT ... CHECK (...)` scans the table under an `ACCESS EXCLUSIVE` lock. Run pre-check queries first (`v_generate_precheck := true`) and schedule migrations during a maintenance window for large tables.
- **Dependent views:** PostgreSQL rejects `ALTER COLUMN TYPE` if any view or materialized view references the column. Review `-- WARNING` lines before applying DDL.

## Running Tests

### Automated Docker Runner (Recommended)

Run both `test_generate_schema_migration.sql` and an end-to-end test of `generate_schema_migration.sql` in a disposable PostgreSQL container:

```bash
./run_tests.sh
```

Override the image (via positional argument or `PG_IMAGE`) to test against PostgreSQL 10/11 or pull from an internal/mirror registry:

```bash
./run_tests.sh postgres:10-alpine
PG_IMAGE=postgres:11-alpine ./run_tests.sh
PG_IMAGE=mirror.gcr.io/library/postgres:16-alpine ./run_tests.sh
```

### Against an Existing PostgreSQL Instance

The SQL test suite creates a temporary schema inside a `BEGIN ... ROLLBACK` transaction, validates all generation rules, executes the generated pre-checks, forward DDL, constraint violation checks, idempotent re-run, and rollback DDL, then rolls everything back cleanly:

```bash
psql -h <host> -U <user> -d <dbname> -v ON_ERROR_STOP=1 -f test_generate_schema_migration.sql
```
