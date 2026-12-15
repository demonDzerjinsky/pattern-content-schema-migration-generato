# Generating Random Test Data

[`seed_test_database.sql`](seed_test_database.sql) is a self-contained PL/pgSQL (`DO $$ ... END $$;`) script that populates a PostgreSQL database with 10–15 randomly named regular tables and 50–100 randomly generated rows per table, so you can test [`generate_schema_migration.sql`](generate_schema_migration.sql) against a real database.

- **Compatibility:** PostgreSQL 10+
- **Dependencies:** None (uses built-in PostgreSQL functions only)

## What It Creates

- **10–15 randomly named regular tables** in the target schema (including one longer-named table to exercise 63-byte constraint name truncation).
- **Columns covering every type from [`README.md`](README.md) (*Column Type Handling*):**
  - Unbounded `varchar` and `text`
  - Bounded `varchar(N)` where `N <= limit` (`64`, `128`, `255`)
  - Bounded `varchar(N)` where `N > limit` (`5000000`, `6000000`, `7000000`)
  - `json`, `jsonb`, `text[]`, `varchar[]`, `json[]`, `jsonb[]`
  - Custom domains (`custom_text_domain` as `text`, `custom_jsonb_domain` as `jsonb`)
  - Standard control columns (`bigserial`, `integer`, `boolean`, `numeric(12,2)`, `timestamptz`)
- **50–100 randomly generated rows per table** (including `NULL` values and multi-byte UTF-8 characters).

## Configuration

Edit the variables at the top of the `DECLARE` block in [`seed_test_database.sql`](seed_test_database.sql) if needed:

| Variable | Type | Default | Description |
| --- | --- | --- | --- |
| `v_target_schema` | `text` | `'public'` | Existing schema where tables and custom domains will be created. |
| `v_min_tables` | `integer` | `10` | Minimum number of random tables to create. |
| `v_max_tables` | `integer` | `15` | Maximum number of random tables to create. |
| `v_min_rows` | `integer` | `50` | Minimum number of random rows to insert per table. |
| `v_max_rows` | `integer` | `100` | Maximum number of random rows to insert per table. |
| `v_varchar_limit` | `integer` | `4194304` | Threshold used to pick bounded `varchar(N <= limit)` vs oversized `varchar(N > limit)` columns. |

## Usage

### 1. Seed the Local `postgres` Database

Using `psql`:

```bash
psql -d postgres -v ON_ERROR_STOP=1 -f seed_test_database.sql
```

If your local PostgreSQL requires explicit connection parameters:

```bash
psql -h localhost -p 5432 -U postgres -d postgres -v ON_ERROR_STOP=1 -f seed_test_database.sql
```

Alternatively, open [`seed_test_database.sql`](seed_test_database.sql) in a GUI client (DBeaver, DataGrip, pgAdmin) connected to `postgres` and execute it. The list of created tables, columns, and row counts appears in the Output / Messages panel.

### 2. Run the Migration DDL Generator

Inspect the generated warnings and DDL statements:

```bash
psql -d postgres -f generate_schema_migration.sql
```

To save the generated DDL to a runnable `.sql` file and apply it to the seeded database:

```bash
psql -d postgres -f generate_schema_migration.sql 2>&1 \
  | sed -n 's/^psql:.*NOTICE:  //p; s/^NOTICE:  //p' \
  > migration.sql

psql -d postgres -v ON_ERROR_STOP=1 -f migration.sql
```

### 3. Dry-Run Without Modifying the Database

To test both scripts without persisting any tables in `postgres`:

```bash
psql -d postgres -v ON_ERROR_STOP=1 <<'SQL'
BEGIN;
\i seed_test_database.sql
\i generate_schema_migration.sql
ROLLBACK;
SQL
```
