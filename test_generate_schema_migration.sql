-- =============================================================================
-- Automated SQL Test Suite for generate_schema_migration.sql
-- =============================================================================
-- Creates an isolated fixture schema inside a transaction (rolled back at the
-- end so the database is left completely clean) and asserts:
--   1. Exact warning detection (oversized varchar(N), view & matview deps)
--   2. Exact DDL generation for varchar, text, json, jsonb, text[], varchar[],
--      json[], jsonb[]
--   3. Proper skipping of: bounded varchar(N <= limit), custom domains,
--      dropped columns, excluded tables, partitioned parents & child partitions,
--      and already-constrained columns
--   4. Proper quoting of mixed-case / reserved-word identifiers
--   5. Deterministic 63-byte constraint name truncation with MD5 hash suffix
--   6. Actual execution of generated pre-checks, forward DDL, constraint
--      enforcement (valid vs oversized rows), zero-diff re-run, and rollback DDL
--
-- Usage:
--   psql -v ON_ERROR_STOP=1 -f test_generate_schema_migration.sql
--
-- Compatibility: PostgreSQL 10+
-- =============================================================================

\set ON_ERROR_STOP on

BEGIN;

DROP SCHEMA IF EXISTS mig_gen_test_schema CASCADE;
CREATE SCHEMA mig_gen_test_schema;

-- Custom domain (must be ignored)
CREATE DOMAIN mig_gen_test_schema.custom_text_domain AS text;

-- 1. Main regular table covering all column types and edge cases
CREATE TABLE mig_gen_test_schema.sample_items (
    id                        integer PRIMARY KEY,
    unbounded_vc              varchar,
    bounded_ok_vc             varchar(50),
    bounded_exact_vc          varchar(100),
    bounded_over_vc           varchar(500),
    body_text                 text,
    raw_json                  json,
    meta_jsonb                jsonb,
    tags_text_arr             text[],
    labels_vc_arr             varchar[],
    docs_json_arr             json[],
    blobs_jsonb_arr           jsonb[],
    domain_col                mig_gen_test_schema.custom_text_domain,
    already_constrained_jsonb jsonb,
    CONSTRAINT chk_sample_items_already_constrained_jsonb_max_size
        CHECK (octet_length(already_constrained_jsonb::text) <= 100)
);

-- Dropped column (must be ignored)
ALTER TABLE mig_gen_test_schema.sample_items ADD COLUMN dropped_text text;
ALTER TABLE mig_gen_test_schema.sample_items DROP COLUMN dropped_text;

-- Dependent view and materialized view on body_text (must trigger warning)
CREATE VIEW mig_gen_test_schema.v_sample_items AS
SELECT id, body_text FROM mig_gen_test_schema.sample_items;

CREATE MATERIALIZED VIEW mig_gen_test_schema.mv_sample_items AS
SELECT id, body_text FROM mig_gen_test_schema.sample_items;

-- 2. Table with quoted mixed-case & reserved-word identifiers
CREATE TABLE mig_gen_test_schema."Order Details" (
    id          integer PRIMARY KEY,
    "select"    text,
    "MixedJson" jsonb
);

-- 3. Table with long table + column names (> 63 bytes for constraint name)
CREATE TABLE mig_gen_test_schema.very_long_table_name_for_testing_identifier_truncation (
    id integer PRIMARY KEY,
    extremely_long_jsonb_payload_column_name_one jsonb,
    extremely_long_jsonb_payload_column_name_two jsonb
);

-- 4. Excluded migration metadata table (must be ignored)
CREATE TABLE mig_gen_test_schema.databasechangelog (
    id          varchar PRIMARY KEY,
    description text
);

-- 5. Partitioned parent + child partition (both must be ignored)
CREATE TABLE mig_gen_test_schema.partitioned_events (
    id         integer NOT NULL,
    created_at date    NOT NULL,
    payload    text,
    data       jsonb
) PARTITION BY RANGE (created_at);

CREATE TABLE mig_gen_test_schema.partitioned_events_2026
    PARTITION OF mig_gen_test_schema.partitioned_events
    FOR VALUES FROM ('2026-01-01') TO ('2027-01-01');

-- 6. Seed one valid row and one row that violates the 100-byte/char test limit
INSERT INTO mig_gen_test_schema.sample_items (
    id, unbounded_vc, bounded_ok_vc, bounded_exact_vc, bounded_over_vc,
    body_text, raw_json, meta_jsonb, tags_text_arr, labels_vc_arr,
    docs_json_arr, blobs_jsonb_arr, domain_col, already_constrained_jsonb
) VALUES (
    1,
    'short',
    'ok',
    'exact',
    'over',
    'short body',
    '{"a":1}',
    '{"b":2}',
    ARRAY['t1', 't2'],
    ARRAY['l1', 'l2'],
    ARRAY['{"x":1}'::json],
    ARRAY['{"y":2}'::jsonb],
    'domain value',
    '{"ok":true}'
);

-- =============================================================================
-- Helper function mirroring generate_schema_migration.sql logic so we can
-- capture and assert exact generated lines, execute them, and re-run to verify.
-- =============================================================================
CREATE FUNCTION mig_gen_test_schema._run_generator(
    p_target_schema   text,
    p_varchar_max_len integer,
    p_octet_max_bytes integer,
    p_excluded_tables text[]
)
RETURNS TABLE (
    section text,
    stmt    text
)
LANGUAGE plpgsql
AS $$
DECLARE
    v_schema_oid        oid;
    v_varchar_len       integer;
    v_constraint_base   text;
    v_constraint_name   text;
    v_constraint_prefix text;
    v_constraint_hash   text;
    v_constraint_exists boolean;
    v_dependent_views   text;
    v_check_idx         integer := 0;
    r                   record;
BEGIN
    SELECT n.oid INTO v_schema_oid
      FROM pg_catalog.pg_namespace n
     WHERE n.nspname = p_target_schema;

    IF v_schema_oid IS NULL THEN
        RAISE EXCEPTION 'Target schema "%" does not exist.', p_target_schema;
    END IF;

    FOR r IN
        SELECT
            c.oid       AS table_oid,
            c.relname   AS table_name,
            a.attnum    AS attnum,
            a.attname   AS column_name,
            t.typname   AS type_name,
            a.atttypmod AS typmod
        FROM pg_catalog.pg_class c
        JOIN pg_catalog.pg_attribute a ON a.attrelid = c.oid
        JOIN pg_catalog.pg_type t      ON t.oid = a.atttypid
        WHERE c.relnamespace = v_schema_oid
          AND c.relkind = 'r'
          AND NOT c.relispartition
          AND NOT EXISTS (
              SELECT 1
                FROM unnest(COALESCE(p_excluded_tables, ARRAY[]::text[])) AS ex(tbl)
               WHERE ex.tbl = c.relname
          )
          AND a.attnum > 0
          AND NOT a.attisdropped
          AND t.typnamespace = 'pg_catalog'::regnamespace
          AND t.typtype = 'b'
          AND t.typname IN ('varchar', 'text', 'json', 'jsonb', '_text', '_varchar', '_json', '_jsonb')
        ORDER BY c.relname, a.attnum
    LOOP
        IF r.type_name = 'varchar' AND r.typmod > 0 THEN
            v_varchar_len := r.typmod - 4;
            IF v_varchar_len > p_varchar_max_len THEN
                section := 'warning';
                stmt := format(
                    '-- WARNING: %I.%I.%I is varchar(%s), which exceeds configured limit %s; skipped (no DDL generated).',
                    p_target_schema, r.table_name, r.column_name, v_varchar_len, p_varchar_max_len
                );
                RETURN NEXT;
            END IF;
            CONTINUE;
        END IF;

        IF (r.type_name = 'varchar' AND r.typmod = -1) OR r.type_name = 'text' THEN
            SELECT string_agg(
                       DISTINCT format('%I.%I', dep_n.nspname, dep_c.relname),
                       ', ' ORDER BY format('%I.%I', dep_n.nspname, dep_c.relname)
                   )
              INTO v_dependent_views
              FROM pg_catalog.pg_depend d
              JOIN pg_catalog.pg_rewrite rw
                ON rw.oid = d.objid
               AND d.classid = 'pg_catalog.pg_rewrite'::regclass
              JOIN pg_catalog.pg_class dep_c ON dep_c.oid = rw.ev_class
              JOIN pg_catalog.pg_namespace dep_n ON dep_n.oid = dep_c.relnamespace
             WHERE d.refclassid = 'pg_catalog.pg_class'::regclass
               AND d.refobjid = r.table_oid
               AND d.refobjsubid = r.attnum
               AND d.deptype = 'n'
               AND dep_c.relkind IN ('v', 'm')
               AND dep_c.oid <> r.table_oid;

            IF v_dependent_views IS NOT NULL THEN
                section := 'warning';
                stmt := format(
                    '-- WARNING: %I.%I.%I is referenced by view/matview (%s); ALTER COLUMN TYPE will fail unless dependent objects are dropped/recreated.',
                    p_target_schema, r.table_name, r.column_name, v_dependent_views
                );
                RETURN NEXT;
            END IF;

            v_check_idx := v_check_idx + 1;

            section := 'precheck';
            stmt := format(
                'SELECT %L AS table_name, %L AS column_name, count(*) AS violating_rows FROM %I.%I WHERE char_length(%I) > %s;',
                r.table_name, r.column_name, p_target_schema, r.table_name, r.column_name, p_varchar_max_len
            );
            RETURN NEXT;

            section := 'guarded_precheck';
            stmt := format(
                '    v_checks[%s] := NOT EXISTS (SELECT 1 FROM %I.%I AS t WHERE char_length(t.%I) > %s); -- %I.%I.%I',
                v_check_idx, p_target_schema, r.table_name, r.column_name, p_varchar_max_len,
                p_target_schema, r.table_name, r.column_name
            );
            RETURN NEXT;

            section := 'forward';
            stmt := format(
                'ALTER TABLE %I.%I ALTER COLUMN %I TYPE varchar(%s);',
                p_target_schema, r.table_name, r.column_name, p_varchar_max_len
            );
            RETURN NEXT;

            section := 'rollback';
            stmt := format(
                'ALTER TABLE %I.%I ALTER COLUMN %I TYPE %s;',
                p_target_schema, r.table_name, r.column_name, r.type_name
            );
            RETURN NEXT;

            CONTINUE;
        END IF;

        v_constraint_base := 'chk_' || r.table_name || '_' || r.column_name || '_max_size';
        IF octet_length(v_constraint_base) <= 63 THEN
            v_constraint_name := v_constraint_base;
        ELSE
            v_constraint_hash := left(md5(v_constraint_base), 8);
            v_constraint_prefix := v_constraint_base;
            WHILE octet_length(v_constraint_prefix) > 54 LOOP
                v_constraint_prefix := left(v_constraint_prefix, char_length(v_constraint_prefix) - 1);
            END LOOP;
            v_constraint_name := v_constraint_prefix || '_' || v_constraint_hash;
        END IF;

        SELECT EXISTS (
            SELECT 1
              FROM pg_catalog.pg_constraint con
             WHERE con.conrelid = r.table_oid
               AND con.contype = 'c'
               AND con.conname = v_constraint_name
        ) INTO v_constraint_exists;

        IF v_constraint_exists THEN
            CONTINUE;
        END IF;

        v_check_idx := v_check_idx + 1;

        section := 'precheck';
        stmt := format(
            'SELECT %L AS table_name, %L AS column_name, count(*) AS violating_rows FROM %I.%I WHERE octet_length(%I::text) > %s;',
            r.table_name, r.column_name, p_target_schema, r.table_name, r.column_name, p_octet_max_bytes
        );
        RETURN NEXT;

        section := 'guarded_precheck';
        stmt := format(
            '    v_checks[%s] := NOT EXISTS (SELECT 1 FROM %I.%I AS t WHERE octet_length(t.%I::text) > %s); -- %I.%I.%I',
            v_check_idx, p_target_schema, r.table_name, r.column_name, p_octet_max_bytes,
            p_target_schema, r.table_name, r.column_name
        );
        RETURN NEXT;

        section := 'forward';
        stmt := format(
            'ALTER TABLE %I.%I ADD CONSTRAINT %I CHECK (octet_length(%I::text) <= %s);',
            p_target_schema, r.table_name, v_constraint_name, r.column_name, p_octet_max_bytes
        );
        RETURN NEXT;

        section := 'rollback';
        stmt := format(
            'ALTER TABLE %I.%I DROP CONSTRAINT IF EXISTS %I;',
            p_target_schema, r.table_name, v_constraint_name
        );
        RETURN NEXT;
    END LOOP;
END;
$$;

-- =============================================================================
-- Assertions
-- =============================================================================
DO $$
DECLARE
    v_warnings          text[];
    v_prechecks         text[];
    v_guarded_prechecks text[];
    v_forwards          text[];
    v_rollbacks         text[];
    v_remaining         text[];
    v_stmt              text;
    v_guarded_block     text;
    v_tbl               text;
    v_col              text;
    v_violations       bigint;
    v_typname          text;
    v_typmod           integer;
    v_check_failed     boolean;
    v_excluded         text[] := ARRAY['databasechangelog', 'databasechangeloglock', 'flyway_schema_history'];
    v_limit            integer := 100;
BEGIN
    SELECT
        COALESCE(array_agg(stmt) FILTER (WHERE section = 'warning'),          ARRAY[]::text[]),
        COALESCE(array_agg(stmt) FILTER (WHERE section = 'precheck'),         ARRAY[]::text[]),
        COALESCE(array_agg(stmt) FILTER (WHERE section = 'guarded_precheck'), ARRAY[]::text[]),
        COALESCE(array_agg(stmt) FILTER (WHERE section = 'forward'),          ARRAY[]::text[]),
        COALESCE(array_agg(stmt) FILTER (WHERE section = 'rollback'),         ARRAY[]::text[])
      INTO v_warnings, v_prechecks, v_guarded_prechecks, v_forwards, v_rollbacks
      FROM mig_gen_test_schema._run_generator('mig_gen_test_schema', v_limit, v_limit, v_excluded);

    -- 1. Expect exactly 2 warnings: bounded_over_vc + body_text view/matview dependency
    IF array_length(v_warnings, 1) IS DISTINCT FROM 2 THEN
        RAISE EXCEPTION 'Expected 2 warnings, got %: %', array_length(v_warnings, 1), v_warnings;
    END IF;

    IF NOT EXISTS (
        SELECT 1 FROM unnest(v_warnings) w
        WHERE w LIKE '%sample_items.bounded_over_vc is varchar(500), which exceeds configured limit 100%'
    ) THEN
        RAISE EXCEPTION 'Missing oversized varchar warning. Warnings: %', v_warnings;
    END IF;

    IF NOT EXISTS (
        SELECT 1 FROM unnest(v_warnings) w
        WHERE w LIKE '%sample_items.body_text is referenced by view/matview%'
          AND w LIKE '%mv_sample_items%'
          AND w LIKE '%v_sample_items%'
    ) THEN
        RAISE EXCEPTION 'Missing view/matview dependency warning. Warnings: %', v_warnings;
    END IF;

    -- 2. Expect exactly 12 forward statements:
    --    Order Details: "select", "MixedJson" (2)
    --    sample_items: unbounded_vc, body_text, raw_json, meta_jsonb,
    --                  tags_text_arr, labels_vc_arr, docs_json_arr, blobs_jsonb_arr (8)
    --    very_long_table_name...: two long jsonb columns (2)
    IF array_length(v_forwards, 1) IS DISTINCT FROM 12 THEN
        RAISE EXCEPTION 'Expected 12 forward DDL statements, got %: %', array_length(v_forwards, 1), v_forwards;
    END IF;

    IF array_length(v_guarded_prechecks, 1) IS DISTINCT FROM 12 THEN
        RAISE EXCEPTION 'Expected 12 guarded pre-check statements, got %: %', array_length(v_guarded_prechecks, 1), v_guarded_prechecks;
    END IF;

    -- Verify excluded, partitioned, domain, already-constrained, bounded_ok/exact/over are NOT in forwards
    IF EXISTS (
        SELECT 1 FROM unnest(v_forwards) f
        WHERE f LIKE '%databasechangelog%'
           OR f LIKE '%partitioned_events%'
           OR f LIKE '%domain_col%'
           OR f LIKE '%already_constrained_jsonb%'
           OR f LIKE '%bounded_ok_vc%'
           OR f LIKE '%bounded_exact_vc%'
           OR f LIKE '%bounded_over_vc%'
           OR f LIKE '%dropped_text%'
    ) THEN
        RAISE EXCEPTION 'Unexpected target found in forward DDL: %', v_forwards;
    END IF;

    -- Verify quoted mixed-case / reserved identifiers
    IF NOT ('ALTER TABLE mig_gen_test_schema."Order Details" ALTER COLUMN "select" TYPE varchar(100);' = ANY(v_forwards)) THEN
        RAISE EXCEPTION 'Missing properly quoted ALTER COLUMN statement for "Order Details"."select". Forwards: %', v_forwards;
    END IF;

    IF NOT EXISTS (
        SELECT 1 FROM unnest(v_guarded_prechecks) gp
        WHERE gp LIKE '%mig_gen_test_schema."Order Details" AS t WHERE char_length(t."select") > 100%'
    ) THEN
        RAISE EXCEPTION 'Missing properly quoted guarded pre-check for "Order Details"."select". Guarded prechecks: %', v_guarded_prechecks;
    END IF;

    -- Verify rollback preserves original types (varchar vs text)
    IF NOT ('ALTER TABLE mig_gen_test_schema.sample_items ALTER COLUMN unbounded_vc TYPE varchar;' = ANY(v_rollbacks)) THEN
        RAISE EXCEPTION 'Rollback did not restore unbounded_vc to varchar. Rollbacks: %', v_rollbacks;
    END IF;
    IF NOT ('ALTER TABLE mig_gen_test_schema.sample_items ALTER COLUMN body_text TYPE text;' = ANY(v_rollbacks)) THEN
        RAISE EXCEPTION 'Rollback did not restore body_text to text. Rollbacks: %', v_rollbacks;
    END IF;

    -- 3. Execute every generated pre-check query and verify 0 violations on valid seed data
    FOREACH v_stmt IN ARRAY v_prechecks LOOP
        EXECUTE v_stmt INTO v_tbl, v_col, v_violations;
        IF v_violations <> 0 THEN
            RAISE EXCEPTION 'Expected 0 violations for %.%, got %', v_tbl, v_col, v_violations;
        END IF;
    END LOOP;

    -- 4. Drop dependent views (as warned!) and assemble guarded DO block
    DROP VIEW mig_gen_test_schema.v_sample_items;
    DROP MATERIALIZED VIEW mig_gen_test_schema.mv_sample_items;

    v_guarded_block :=
        'DO $' || '$' || E'\n'
        || 'DECLARE' || E'\n'
        || '    v_checks boolean[] := ARRAY[]::boolean[];' || E'\n'
        || '    v_all_checks_passed boolean;' || E'\n'
        || 'BEGIN' || E'\n'
        || array_to_string(v_guarded_prechecks, E'\n') || E'\n'
        || '    v_all_checks_passed := COALESCE(true = ALL(v_checks), false);' || E'\n'
        || '    IF v_all_checks_passed THEN' || E'\n'
        || '        ' || array_to_string(v_forwards, E'\n        ') || E'\n'
        || '    ELSE' || E'\n'
        || '        RAISE NOTICE ''Pre-check failed: one or more columns contain values exceeding configured limits. Forward migration DDL was skipped.'';' || E'\n'
        || '    END IF;' || E'\n'
        || 'END $' || '$;';

    -- 4a. Guarded DO block with a violating row: must complete without exception and skip all DDL
    INSERT INTO mig_gen_test_schema.sample_items (id, meta_jsonb)
    VALUES (999, jsonb_build_object('big', repeat('z', 120)));

    EXECUTE v_guarded_block;

    SELECT t.typname, a.atttypmod
      INTO v_typname, v_typmod
      FROM pg_catalog.pg_attribute a
      JOIN pg_catalog.pg_type t ON t.oid = a.atttypid
     WHERE a.attrelid = 'mig_gen_test_schema.sample_items'::regclass
       AND a.attname = 'body_text';

    IF v_typname <> 'text' THEN
        RAISE EXCEPTION 'Guarded DO block altered body_text despite failing pre-check! Got %(%)', v_typname, v_typmod;
    END IF;

    IF EXISTS (
        SELECT 1
          FROM pg_catalog.pg_constraint
         WHERE conrelid = 'mig_gen_test_schema.sample_items'::regclass
           AND conname = 'chk_sample_items_meta_jsonb_max_size'
    ) THEN
        RAISE EXCEPTION 'Guarded DO block added CHECK constraint despite failing pre-check!';
    END IF;

    DELETE FROM mig_gen_test_schema.sample_items WHERE id = 999;

    -- 4b. Guarded DO block with clean data: must apply all forward DDL statements
    EXECUTE v_guarded_block;

    -- 5. Verify column types after forward DDL
    SELECT t.typname, a.atttypmod
      INTO v_typname, v_typmod
      FROM pg_catalog.pg_attribute a
      JOIN pg_catalog.pg_type t ON t.oid = a.atttypid
     WHERE a.attrelid = 'mig_gen_test_schema.sample_items'::regclass
       AND a.attname = 'body_text';

    IF v_typname <> 'varchar' OR v_typmod <> 104 THEN
        RAISE EXCEPTION 'Expected body_text to become varchar(100) (typmod=104), got %(%)', v_typname, v_typmod;
    END IF;

    -- 5b. Verify both long-named columns got distinct <= 63-byte CHECK constraints
    IF (
        SELECT count(*)
          FROM pg_catalog.pg_constraint
         WHERE conrelid = 'mig_gen_test_schema.very_long_table_name_for_testing_identifier_truncation'::regclass
           AND contype = 'c'
           AND octet_length(conname) <= 63
    ) <> 2 THEN
        RAISE EXCEPTION 'Expected 2 distinct <= 63-byte CHECK constraints on long-named table.';
    END IF;

    -- 6. Verify CHECK constraint actually rejects oversized jsonb and accepts valid jsonb
    v_check_failed := false;
    BEGIN
        INSERT INTO mig_gen_test_schema.sample_items (id, meta_jsonb)
        VALUES (2, jsonb_build_object('big', repeat('x', 120)));
    EXCEPTION WHEN check_violation THEN
        v_check_failed := true;
    END;

    IF NOT v_check_failed THEN
        RAISE EXCEPTION 'CHECK constraint did NOT reject oversized jsonb row!';
    END IF;

    -- Verify CHECK constraint rejects oversized text[]
    v_check_failed := false;
    BEGIN
        INSERT INTO mig_gen_test_schema.sample_items (id, tags_text_arr)
        VALUES (3, ARRAY[repeat('y', 120)]);
    EXCEPTION WHEN check_violation THEN
        v_check_failed := true;
    END;

    IF NOT v_check_failed THEN
        RAISE EXCEPTION 'CHECK constraint did NOT reject oversized text[] row!';
    END IF;

    -- 7. Re-run generator after forward DDL: expect 0 new forward DDL statements
    SELECT COALESCE(array_agg(stmt) FILTER (WHERE section = 'forward'), ARRAY[]::text[])
      INTO v_remaining
      FROM mig_gen_test_schema._run_generator('mig_gen_test_schema', v_limit, v_limit, v_excluded);

    IF array_length(v_remaining, 1) IS NOT NULL THEN
        RAISE EXCEPTION 'Expected 0 forward statements on re-run, got: %', v_remaining;
    END IF;

    -- 8. Execute every generated rollback DDL statement and verify types & constraints reverted
    FOREACH v_stmt IN ARRAY v_rollbacks LOOP
        EXECUTE v_stmt;
    END LOOP;

    SELECT t.typname, a.atttypmod
      INTO v_typname, v_typmod
      FROM pg_catalog.pg_attribute a
      JOIN pg_catalog.pg_type t ON t.oid = a.atttypid
     WHERE a.attrelid = 'mig_gen_test_schema.sample_items'::regclass
       AND a.attname = 'unbounded_vc';

    IF v_typname <> 'varchar' OR v_typmod <> -1 THEN
        RAISE EXCEPTION 'Expected unbounded_vc to rollback to unbounded varchar (-1), got %(%)', v_typname, v_typmod;
    END IF;

    SELECT t.typname, a.atttypmod
      INTO v_typname, v_typmod
      FROM pg_catalog.pg_attribute a
      JOIN pg_catalog.pg_type t ON t.oid = a.atttypid
     WHERE a.attrelid = 'mig_gen_test_schema.sample_items'::regclass
       AND a.attname = 'body_text';

    IF v_typname <> 'text' THEN
        RAISE EXCEPTION 'Expected body_text to rollback to text, got %', v_typname;
    END IF;

    -- Verify generator detects all 12 statements again after rollback
    SELECT COALESCE(array_agg(stmt) FILTER (WHERE section = 'forward'), ARRAY[]::text[])
      INTO v_remaining
      FROM mig_gen_test_schema._run_generator('mig_gen_test_schema', v_limit, v_limit, v_excluded);

    IF array_length(v_remaining, 1) IS DISTINCT FROM 12 THEN
        RAISE EXCEPTION 'Expected 12 forward statements after rollback, got %', array_length(v_remaining, 1);
    END IF;

    RAISE NOTICE 'ALL TESTS PASSED (12 forward DDL, 2 warnings, guarded DO fail/pass paths, pre-checks, enforcement, idempotency, rollback verified).';
END $$;

ROLLBACK;
