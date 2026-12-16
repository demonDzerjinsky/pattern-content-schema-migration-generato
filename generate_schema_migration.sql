-- =============================================================================
-- PostgreSQL Schema Migration DDL Generator
-- =============================================================================
-- Analyzes regular (non-partitioned) tables in a target schema and emits
-- migration DDL via RAISE NOTICE (one notice per statement / warning):
--   - Unbounded varchar & text      -> ALTER COLUMN ... TYPE varchar(<limit>)
--   - Bounded varchar(N > limit)    -> Warning only (no DDL generated)
--   - json, jsonb, text[], varchar[],
--     json[], jsonb[]               -> ADD CONSTRAINT CHECK (octet_length(col::text) <= <limit>)
--   - Custom domains                -> Ignored
--
-- Compatibility: PostgreSQL 10+
-- =============================================================================

DO $$
DECLARE
    -- -------------------------------------------------------------------------
    -- Configuration
    -- -------------------------------------------------------------------------
    v_target_schema     text    := 'public';
    v_varchar_max_len   integer := 4194304; -- 4 * 1024 * 1024 characters (PG max: 10485760)
    v_octet_max_bytes   integer := 4194304; -- 4 * 1024 * 1024 bytes (4 MiB)
    v_excluded_tables   text[]  := ARRAY[
        'databasechangelog',
        'databasechangeloglock',
        'flyway_schema_history'
    ];

    -- Output section toggles
    v_generate_forward  boolean := true;
    v_generate_precheck boolean := true;
    v_generate_rollback boolean := false;

    -- -------------------------------------------------------------------------
    -- Internal state
    -- -------------------------------------------------------------------------
    v_schema_oid        oid;
    v_varchar_len       integer;
    v_constraint_base   text;
    v_constraint_name   text;
    v_constraint_prefix text;
    v_constraint_hash   text;
    v_constraint_exists boolean;
    v_dependent_views   text;

    v_warnings          text[]  := ARRAY[]::text[];
    v_prechecks         text[]  := ARRAY[]::text[];
    v_guarded_prechecks text[]  := ARRAY[]::text[];
    v_forwards          text[]  := ARRAY[]::text[];
    v_rollbacks         text[]  := ARRAY[]::text[];

    v_check_idx         integer := 0;
    v_line              text;
    r                   record;
BEGIN
    -- Validate configuration
    IF v_varchar_max_len IS NULL OR v_varchar_max_len < 1 OR v_varchar_max_len > 10485760 THEN
        RAISE EXCEPTION 'v_varchar_max_len must be between 1 and 10485760 (PostgreSQL varchar max), got: %', v_varchar_max_len;
    END IF;

    IF v_octet_max_bytes IS NULL OR v_octet_max_bytes < 1 THEN
        RAISE EXCEPTION 'v_octet_max_bytes must be >= 1, got: %', v_octet_max_bytes;
    END IF;

    SELECT n.oid
      INTO v_schema_oid
      FROM pg_catalog.pg_namespace n
     WHERE n.nspname = v_target_schema;

    IF v_schema_oid IS NULL THEN
        RAISE EXCEPTION 'Target schema "%" does not exist.', v_target_schema;
    END IF;

    -- Inspect all matching columns in regular non-partitioned tables
    FOR r IN
        SELECT
            c.oid       AS table_oid,
            c.relname   AS table_name,
            a.attnum    AS attnum,
            a.attname   AS column_name,
            t.typname   AS type_name,
            a.atttypmod AS typmod
        FROM pg_catalog.pg_class c
        JOIN pg_catalog.pg_attribute a
          ON a.attrelid = c.oid
        JOIN pg_catalog.pg_type t
          ON t.oid = a.atttypid
        WHERE c.relnamespace = v_schema_oid
          AND c.relkind = 'r'
          AND NOT c.relispartition
          AND NOT EXISTS (
              SELECT 1
                FROM unnest(COALESCE(v_excluded_tables, ARRAY[]::text[])) AS ex(tbl)
               WHERE ex.tbl = c.relname
          )
          AND a.attnum > 0
          AND NOT a.attisdropped
          AND t.typnamespace = 'pg_catalog'::regnamespace
          AND t.typtype = 'b'
          AND t.typname IN ('varchar', 'text', 'json', 'jsonb', '_text', '_varchar', '_json', '_jsonb')
        ORDER BY c.relname, a.attnum
    LOOP
        -- ---------------------------------------------------------------------
        -- Case 1: Bounded varchar(N)
        -- ---------------------------------------------------------------------
        IF r.type_name = 'varchar' AND r.typmod > 0 THEN
            v_varchar_len := r.typmod - 4;
            IF v_varchar_len > v_varchar_max_len THEN
                v_warnings := array_append(
                    v_warnings,
                    format(
                        '-- WARNING: %I.%I.%I is varchar(%s), which exceeds configured limit %s; skipped (no DDL generated).',
                        v_target_schema, r.table_name, r.column_name, v_varchar_len, v_varchar_max_len
                    )
                );
            END IF;
            CONTINUE;
        END IF;

        -- ---------------------------------------------------------------------
        -- Case 2: Unbounded varchar or text -> ALTER COLUMN TYPE varchar(N)
        -- ---------------------------------------------------------------------
        IF (r.type_name = 'varchar' AND r.typmod = -1) OR r.type_name = 'text' THEN
            -- Check for dependent views / materialized views that block ALTER COLUMN TYPE
            SELECT string_agg(
                       DISTINCT format('%I.%I', dep_n.nspname, dep_c.relname),
                       ', ' ORDER BY format('%I.%I', dep_n.nspname, dep_c.relname)
                   )
              INTO v_dependent_views
              FROM pg_catalog.pg_depend d
              JOIN pg_catalog.pg_rewrite rw
                ON rw.oid = d.objid
               AND d.classid = 'pg_catalog.pg_rewrite'::regclass
              JOIN pg_catalog.pg_class dep_c
                ON dep_c.oid = rw.ev_class
              JOIN pg_catalog.pg_namespace dep_n
                ON dep_n.oid = dep_c.relnamespace
             WHERE d.refclassid = 'pg_catalog.pg_class'::regclass
               AND d.refobjid = r.table_oid
               AND d.refobjsubid = r.attnum
               AND d.deptype = 'n'
               AND dep_c.relkind IN ('v', 'm')
               AND dep_c.oid <> r.table_oid;

            IF v_dependent_views IS NOT NULL THEN
                v_warnings := array_append(
                    v_warnings,
                    format(
                        '-- WARNING: %I.%I.%I is referenced by view/matview (%s); ALTER COLUMN TYPE will fail unless dependent objects are dropped/recreated.',
                        v_target_schema, r.table_name, r.column_name, v_dependent_views
                    )
                );
            END IF;

            v_check_idx := v_check_idx + 1;

            v_prechecks := array_append(
                v_prechecks,
                format(
                    'SELECT %L AS table_name, %L AS column_name, count(*) AS violating_rows FROM %I.%I WHERE char_length(%I) > %s;',
                    r.table_name, r.column_name, v_target_schema, r.table_name, r.column_name, v_varchar_max_len
                )
            );

            v_guarded_prechecks := array_append(
                v_guarded_prechecks,
                format(
                    '    v_checks[%s] := NOT EXISTS (SELECT 1 FROM %I.%I AS t WHERE char_length(t.%I) > %s); -- %I.%I.%I',
                    v_check_idx, v_target_schema, r.table_name, r.column_name, v_varchar_max_len,
                    v_target_schema, r.table_name, r.column_name
                )
            );

            v_forwards := array_append(
                v_forwards,
                format(
                    'ALTER TABLE %I.%I ALTER COLUMN %I TYPE varchar(%s);',
                    v_target_schema, r.table_name, r.column_name, v_varchar_max_len
                )
            );

            v_rollbacks := array_append(
                v_rollbacks,
                format(
                    'ALTER TABLE %I.%I ALTER COLUMN %I TYPE %s;',
                    v_target_schema, r.table_name, r.column_name, r.type_name
                )
            );

            CONTINUE;
        END IF;

        -- ---------------------------------------------------------------------
        -- Case 3: json, jsonb, text[], varchar[], json[], jsonb[] -> CHECK constraint
        -- ---------------------------------------------------------------------
        v_constraint_base := 'chk_' || r.table_name || '_' || r.column_name || '_max_size';
        IF octet_length(v_constraint_base) <= 63 THEN
            v_constraint_name := v_constraint_base;
        ELSE
            v_constraint_hash := left(md5(v_constraint_base), 8);
            v_constraint_prefix := v_constraint_base;
            -- Trim character-by-character so multi-byte UTF-8 names stay <= 54 bytes (54 + '_' + 8 = 63)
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

        v_prechecks := array_append(
            v_prechecks,
            format(
                'SELECT %L AS table_name, %L AS column_name, count(*) AS violating_rows FROM %I.%I WHERE octet_length(%I::text) > %s;',
                r.table_name, r.column_name, v_target_schema, r.table_name, r.column_name, v_octet_max_bytes
            )
        );

        v_guarded_prechecks := array_append(
            v_guarded_prechecks,
            format(
                '    v_checks[%s] := NOT EXISTS (SELECT 1 FROM %I.%I AS t WHERE octet_length(t.%I::text) > %s); -- %I.%I.%I',
                v_check_idx, v_target_schema, r.table_name, r.column_name, v_octet_max_bytes,
                v_target_schema, r.table_name, r.column_name
            )
        );

        v_forwards := array_append(
            v_forwards,
            format(
                'ALTER TABLE %I.%I ADD CONSTRAINT %I CHECK (octet_length(%I::text) <= %s);',
                v_target_schema, r.table_name, v_constraint_name, r.column_name, v_octet_max_bytes
            )
        );

        v_rollbacks := array_append(
            v_rollbacks,
            format(
                'ALTER TABLE %I.%I DROP CONSTRAINT IF EXISTS %I;',
                v_target_schema, r.table_name, v_constraint_name
            )
        );
    END LOOP;

    -- -------------------------------------------------------------------------
    -- Emit output (one RAISE NOTICE per line / statement)
    -- -------------------------------------------------------------------------
    IF array_length(v_warnings, 1) IS NULL AND array_length(v_forwards, 1) IS NULL THEN
        RAISE NOTICE '-- INFO: No target columns found in schema "%".', v_target_schema;
        RETURN;
    END IF;

    IF array_length(v_warnings, 1) IS NOT NULL THEN
        RAISE NOTICE '-- === WARNINGS (schema: %) ===', v_target_schema;
        FOREACH v_line IN ARRAY v_warnings LOOP
            RAISE NOTICE '%', v_line;
        END LOOP;
    END IF;

    IF v_generate_precheck AND v_generate_forward AND array_length(v_forwards, 1) IS NOT NULL THEN
        RAISE NOTICE '-- === GUARDED MIGRATION (schema: %) ===', v_target_schema;
        RAISE NOTICE '%', 'DO $' || '$';
        RAISE NOTICE 'DECLARE';
        RAISE NOTICE '    v_checks boolean[] := ARRAY[]::boolean[];';
        RAISE NOTICE '    v_all_checks_passed boolean;';
        RAISE NOTICE 'BEGIN';
        RAISE NOTICE '    -- Pre-checks (true = 0 violating rows, false = violating rows found)';
        FOREACH v_line IN ARRAY v_guarded_prechecks LOOP
            RAISE NOTICE '%', v_line;
        END LOOP;
        RAISE NOTICE '    -- Final result status';
        RAISE NOTICE '    v_all_checks_passed := COALESCE(true = ALL(v_checks), false);';
        RAISE NOTICE '    -- Conditional forward migration DDL';
        RAISE NOTICE '    IF v_all_checks_passed THEN';
        FOREACH v_line IN ARRAY v_forwards LOOP
            RAISE NOTICE '        %', v_line;
        END LOOP;
        RAISE NOTICE '    ELSE';
        RAISE NOTICE '        RAISE NOTICE ''Pre-check failed: one or more columns contain values exceeding configured limits. Forward migration DDL was skipped.'';';
        RAISE NOTICE '    END IF;';
        RAISE NOTICE '%', 'END $' || '$;';
    ELSE
        IF v_generate_precheck AND array_length(v_prechecks, 1) IS NOT NULL THEN
            RAISE NOTICE '-- === PRE-CHECK QUERIES (schema: %) ===', v_target_schema;
            FOREACH v_line IN ARRAY v_prechecks LOOP
                RAISE NOTICE '%', v_line;
            END LOOP;
        END IF;

        IF v_generate_forward AND array_length(v_forwards, 1) IS NOT NULL THEN
            RAISE NOTICE '-- === FORWARD MIGRATION DDL (schema: %) ===', v_target_schema;
            FOREACH v_line IN ARRAY v_forwards LOOP
                RAISE NOTICE '%', v_line;
            END LOOP;
        END IF;
    END IF;

    IF v_generate_rollback AND array_length(v_rollbacks, 1) IS NOT NULL THEN
        RAISE NOTICE '-- === ROLLBACK DDL (schema: %) ===', v_target_schema;
        FOREACH v_line IN ARRAY v_rollbacks LOOP
            RAISE NOTICE '%', v_line;
        END LOOP;
    END IF;
END $$;
