-- =============================================================================
-- PostgreSQL Random Test Database Seeder
-- =============================================================================
-- Populates a target schema (default: 'public') with 10-15 randomly named
-- regular tables containing columns covering every type described in README.md
-- ("Column Type Handling"), and inserts 50-100 randomly generated rows into
-- each table.
--
-- Column types generated across the tables:
--   - Unbounded varchar              (ALTER COLUMN TYPE varchar(<limit>))
--   - text                           (ALTER COLUMN TYPE varchar(<limit>))
--   - Bounded varchar(N <= limit)    (skipped silently)
--   - Bounded varchar(N > limit)     (emits -- WARNING, no DDL)
--   - json, jsonb                    (ADD CONSTRAINT CHECK octet_length)
--   - text[], varchar[], json[],
--     jsonb[]                        (ADD CONSTRAINT CHECK octet_length)
--   - Custom domains (text, jsonb)   (ignored by generator)
--   - Standard control types         (integer, boolean, numeric, timestamptz)
--
-- Usage (against local database 'postgres'):
--   psql -d postgres -v ON_ERROR_STOP=1 -f seed_test_database.sql
--
-- Then test the migration generator:
--   psql -d postgres -f generate_schema_migration.sql
--
-- Compatibility: PostgreSQL 10+ (no external extensions required)
-- =============================================================================

DO $$
DECLARE
    -- -------------------------------------------------------------------------
    -- Configuration
    -- -------------------------------------------------------------------------
    v_target_schema     text    := 'public';
    v_min_tables        integer := 10;
    v_max_tables        integer := 15;
    v_min_rows          integer := 50;
    v_max_rows          integer := 100;
    v_varchar_limit     integer := 4194304; -- Matches default v_varchar_max_len in generate_schema_migration.sql

    -- -------------------------------------------------------------------------
    -- Word lists for random table names
    -- -------------------------------------------------------------------------
    v_adjectives        text[] := ARRAY[
        'alpha', 'amber', 'arctic', 'azure', 'brisk',
        'cedar', 'cobalt', 'coral', 'crisp', 'delta',
        'ember', 'flint', 'granite', 'harbor', 'ivory',
        'jade', 'linen', 'maple', 'noble', 'obsidian',
        'orbital', 'prism', 'quartz', 'river', 'sable',
        'silver', 'solar', 'summit', 'timber', 'velvet'
    ];
    v_nouns             text[] := ARRAY[
        'account', 'artifact', 'audit', 'batch', 'catalog',
        'checkpoint', 'config', 'contract', 'dataset', 'document',
        'endpoint', 'envelope', 'event', 'invoice', 'journal',
        'ledger', 'manifest', 'metric', 'order', 'payload',
        'profile', 'record', 'report', 'schedule', 'session',
        'shipment', 'snapshot', 'telemetry', 'ticket', 'workflow'
    ];

    -- All column categories from README.md ("Column Type Handling")
    v_readme_types      text[] := ARRAY[
        'varchar_unbounded',
        'text',
        'varchar_bounded_ok',
        'varchar_bounded_over',
        'json',
        'jsonb',
        'text_arr',
        'varchar_arr',
        'json_arr',
        'jsonb_arr',
        'domain_text',
        'domain_jsonb'
    ];

    -- Full pool including non-target control column types
    v_all_types         text[] := ARRAY[
        'varchar_unbounded',
        'text',
        'varchar_bounded_ok',
        'varchar_bounded_over',
        'json',
        'jsonb',
        'text_arr',
        'varchar_arr',
        'json_arr',
        'jsonb_arr',
        'domain_text',
        'domain_jsonb',
        'int_col',
        'bool_col',
        'num_col',
        'ts_col'
    ];

    -- -------------------------------------------------------------------------
    -- Internal state
    -- -------------------------------------------------------------------------
    v_schema_oid        oid;
    v_domain_text_name  text := 'custom_text_domain';
    v_domain_jsonb_name text := 'custom_jsonb_domain';
    v_table_count       integer;
    v_extra_cols        integer;
    v_row_count         integer;
    v_total_rows        integer := 0;

    v_table_name        text;
    v_adj               text;
    v_noun              text;
    v_noun2             text;
    v_suffix            text;
    v_exists            boolean;

    v_chosen_types      text[];
    v_type_key          text;
    v_col_base_names    text[];
    v_col_name          text;
    v_used_col_names    text[];
    v_col_sql_type      text;
    v_col_expr          text;
    v_bounded_ok_len    integer;
    v_bounded_over_len  integer;

    v_col_defs          text[];
    v_insert_cols       text[];
    v_select_exprs      text[];
    v_col_summary       text[];

    v_create_sql        text;
    v_insert_sql        text;

    i                   integer;
    j                   integer;
    k                   integer;
BEGIN
    -- Validate configuration
    IF v_min_tables < 1 OR v_max_tables < v_min_tables THEN
        RAISE EXCEPTION 'Invalid table count range: %..%', v_min_tables, v_max_tables;
    END IF;

    IF v_min_rows < 0 OR v_max_rows < v_min_rows THEN
        RAISE EXCEPTION 'Invalid row count range: %..%', v_min_rows, v_max_rows;
    END IF;

    IF v_varchar_limit < 1 OR v_varchar_limit > 10485760 THEN
        RAISE EXCEPTION 'v_varchar_limit must be between 1 and 10485760, got: %', v_varchar_limit;
    END IF;

    SELECT n.oid
      INTO v_schema_oid
      FROM pg_catalog.pg_namespace n
     WHERE n.nspname = v_target_schema;

    IF v_schema_oid IS NULL THEN
        RAISE EXCEPTION 'Target schema "%" does not exist.', v_target_schema;
    END IF;

    -- Create custom domains (if not already present) to verify they are ignored by the generator
    IF NOT EXISTS (
        SELECT 1
          FROM pg_catalog.pg_type t
         WHERE t.typnamespace = v_schema_oid
           AND t.typname = v_domain_text_name
    ) THEN
        EXECUTE format('CREATE DOMAIN %I.%I AS text;', v_target_schema, v_domain_text_name);
    END IF;

    IF NOT EXISTS (
        SELECT 1
          FROM pg_catalog.pg_type t
         WHERE t.typnamespace = v_schema_oid
           AND t.typname = v_domain_jsonb_name
    ) THEN
        EXECUTE format('CREATE DOMAIN %I.%I AS jsonb;', v_target_schema, v_domain_jsonb_name);
    END IF;

    -- Pick random number of tables in [v_min_tables, v_max_tables]
    v_table_count := v_min_tables + floor(random() * (v_max_tables - v_min_tables + 1))::integer;

    RAISE NOTICE '=== Seeding % random tables in schema "%" ===', v_table_count, v_target_schema;

    FOR i IN 1..v_table_count LOOP
        -- Generate a unique random table name
        LOOP
            v_adj    := v_adjectives[1 + floor(random() * array_length(v_adjectives, 1))::integer];
            v_noun   := v_nouns[1 + floor(random() * array_length(v_nouns, 1))::integer];
            v_suffix := left(md5(random()::text || clock_timestamp()::text || i::text), 4);

            -- Make the last table have a longer name so 63-byte constraint truncation is also exercised
            IF i = v_table_count THEN
                v_noun2      := v_nouns[1 + floor(random() * array_length(v_nouns, 1))::integer];
                v_table_name := v_adj || '_' || v_noun || '_' || v_noun2 || '_extended_archive_' || v_suffix;
            ELSE
                v_table_name := v_adj || '_' || v_noun || '_' || v_suffix;
            END IF;

            SELECT EXISTS (
                SELECT 1
                  FROM pg_catalog.pg_class c
                 WHERE c.relnamespace = v_schema_oid
                   AND c.relname = v_table_name
            ) INTO v_exists;

            EXIT WHEN NOT v_exists;
        END LOOP;

        -- Guarantee every README column type appears across the generated tables (at least twice when >= 10 tables)
        v_chosen_types := ARRAY[
            v_readme_types[1 + ((i - 1) % array_length(v_readme_types, 1))],
            v_readme_types[1 + ((i + 3) % array_length(v_readme_types, 1))],
            v_readme_types[1 + ((i + 7) % array_length(v_readme_types, 1))]
        ];

        -- Ensure the long-named table includes a CHECK-constrained column to exercise > 63-byte constraint naming
        IF i = v_table_count THEN
            v_chosen_types := array_append(v_chosen_types, 'jsonb');
        END IF;

        -- Add 2 to 4 additional random columns from the full pool
        v_extra_cols := 2 + floor(random() * 3)::integer;
        FOR j IN 1..v_extra_cols LOOP
            v_chosen_types := array_append(
                v_chosen_types,
                v_all_types[1 + floor(random() * array_length(v_all_types, 1))::integer]
            );
        END LOOP;

        -- Reset per-table column builders
        v_used_col_names := ARRAY['id', 'created_at'];
        v_col_defs       := ARRAY[
            'id bigserial PRIMARY KEY',
            'created_at timestamptz NOT NULL DEFAULT now()'
        ];
        v_insert_cols    := ARRAY[]::text[];
        v_select_exprs   := ARRAY[]::text[];
        v_col_summary    := ARRAY[]::text[];

        FOR j IN 1..array_length(v_chosen_types, 1) LOOP
            v_type_key := v_chosen_types[j];

            -- Skip oversized varchar if configured limit is already PostgreSQL's hard maximum
            IF v_type_key = 'varchar_bounded_over' AND v_varchar_limit >= 10485760 THEN
                v_type_key := 'varchar_bounded_ok';
            END IF;

            -- Choose a realistic base column name for the type
            CASE v_type_key
                WHEN 'varchar_unbounded' THEN
                    v_col_base_names := ARRAY['title', 'label', 'category', 'source_name', 'display_code'];
                WHEN 'text' THEN
                    v_col_base_names := ARRAY['description', 'body', 'notes', 'summary', 'details'];
                WHEN 'varchar_bounded_ok' THEN
                    v_col_base_names := ARRAY['short_code', 'status_code', 'region_code', 'ref_key', 'sku'];
                WHEN 'varchar_bounded_over' THEN
                    v_col_base_names := ARRAY['legacy_blob', 'oversized_memo', 'wide_varchar', 'raw_content', 'untrimmed_field'];
                WHEN 'json' THEN
                    v_col_base_names := ARRAY['raw_json', 'legacy_payload', 'event_json', 'response_json', 'audit_json'];
                WHEN 'jsonb' THEN
                    v_col_base_names := ARRAY['metadata_payload', 'attributes_jsonb', 'settings_document', 'context_snapshot', 'properties_bag'];
                WHEN 'text_arr' THEN
                    v_col_base_names := ARRAY['tags', 'keywords', 'comments_list', 'aliases', 'topics'];
                WHEN 'varchar_arr' THEN
                    v_col_base_names := ARRAY['labels', 'flags_list', 'scopes', 'channels', 'roles'];
                WHEN 'json_arr' THEN
                    v_col_base_names := ARRAY['json_items', 'raw_entries', 'snapshots_json', 'patches_json', 'records_json'];
                WHEN 'jsonb_arr' THEN
                    v_col_base_names := ARRAY['jsonb_items', 'attachments', 'history_entries', 'diffs_jsonb', 'documents_jsonb'];
                WHEN 'domain_text' THEN
                    v_col_base_names := ARRAY['domain_note', 'custom_label', 'typed_text', 'ext_comment'];
                WHEN 'domain_jsonb' THEN
                    v_col_base_names := ARRAY['domain_meta', 'custom_payload', 'typed_jsonb', 'ext_config'];
                WHEN 'int_col' THEN
                    v_col_base_names := ARRAY['priority', 'retry_count', 'version_num', 'rank_score'];
                WHEN 'bool_col' THEN
                    v_col_base_names := ARRAY['is_active', 'is_verified', 'is_archived', 'has_alerts'];
                WHEN 'num_col' THEN
                    v_col_base_names := ARRAY['amount', 'balance', 'unit_price', 'weight_kg'];
                WHEN 'ts_col' THEN
                    v_col_base_names := ARRAY['updated_at', 'processed_at', 'expires_at', 'synced_at'];
                ELSE
                    RAISE EXCEPTION 'Unhandled column type key: %', v_type_key;
            END CASE;

            -- Ensure column name is unique within this table
            v_col_name := v_col_base_names[1 + floor(random() * array_length(v_col_base_names, 1))::integer];
            IF v_col_name = ANY(v_used_col_names) THEN
                k := 2;
                WHILE (v_col_name || '_' || k) = ANY(v_used_col_names) LOOP
                    k := k + 1;
                END LOOP;
                v_col_name := v_col_name || '_' || k;
            END IF;
            v_used_col_names := array_append(v_used_col_names, v_col_name);

            -- Resolve SQL column type and per-row random value expression (over generate_series alias "gs")
            CASE v_type_key
                WHEN 'varchar_unbounded' THEN
                    v_col_sql_type := 'varchar';
                    v_col_expr :=
                        'CASE WHEN random() < 0.1 THEN NULL '
                        || 'ELSE ''vc_'' || gs || ''_'' || left(md5(random()::text || gs::text), 12) '
                        || '|| CASE WHEN gs % 5 = 0 THEN '' café'' ELSE '''' END END';

                WHEN 'text' THEN
                    v_col_sql_type := 'text';
                    v_col_expr :=
                        'CASE WHEN random() < 0.1 THEN NULL '
                        || 'ELSE ''Row #'' || gs || '' — '' || md5(random()::text || gs::text) || '' '' '
                        || '|| repeat(''sample text '', 1 + floor(random() * 6)::int) '
                        || '|| CASE WHEN gs % 7 = 0 THEN ''(тест UTF-8)'' ELSE '''' END END';

                WHEN 'varchar_bounded_ok' THEN
                    v_bounded_ok_len := LEAST(
                        v_varchar_limit,
                        (ARRAY[64, 128, 255])[1 + floor(random() * 3)::integer]
                    );
                    v_col_sql_type := format('varchar(%s)', v_bounded_ok_len);
                    v_col_expr := format(
                        'CASE WHEN random() < 0.1 THEN NULL '
                        || 'ELSE left(''code_'' || gs || ''_'' || md5(random()::text || gs::text), LEAST(%s, 14 + floor(random() * 20)::int)) END',
                        v_bounded_ok_len
                    );

                WHEN 'varchar_bounded_over' THEN
                    v_bounded_over_len := LEAST(
                        10485760,
                        v_varchar_limit + (ARRAY[805696, 1805696, 2805696])[1 + floor(random() * 3)::integer]
                    );
                    v_col_sql_type := format('varchar(%s)', v_bounded_over_len);
                    v_col_expr :=
                        'CASE WHEN random() < 0.1 THEN NULL '
                        || 'ELSE ''oversized_col_row_'' || gs || ''_'' || md5(random()::text || gs::text) END';

                WHEN 'json' THEN
                    v_col_sql_type := 'json';
                    v_col_expr :=
                        'CASE WHEN random() < 0.1 THEN NULL '
                        || 'ELSE json_build_object(''row'', gs, ''key'', left(md5(random()::text), 8), '
                        || '''score'', round((random() * 100)::numeric, 2), ''ok'', (random() > 0.5)) END';

                WHEN 'jsonb' THEN
                    v_col_sql_type := 'jsonb';
                    v_col_expr :=
                        'CASE WHEN random() < 0.1 THEN NULL '
                        || 'ELSE jsonb_build_object(''id'', gs, ''token'', left(md5(random()::text), 12), '
                        || '''count'', floor(random() * 1000)::int, '
                        || '''tags'', jsonb_build_array(''alpha'', ''beta'', ''item_'' || gs)) END';

                WHEN 'text_arr' THEN
                    v_col_sql_type := 'text[]';
                    v_col_expr :=
                        'CASE WHEN random() < 0.1 THEN NULL '
                        || 'ELSE ARRAY[''tag_'' || gs, left(md5(random()::text), 6), ''n_'' || floor(random() * 500)::int]::text[] END';

                WHEN 'varchar_arr' THEN
                    v_col_sql_type := 'varchar[]';
                    v_col_expr :=
                        'CASE WHEN random() < 0.1 THEN NULL '
                        || 'ELSE ARRAY[''lbl_'' || gs, left(md5(random()::text), 8), ''grp_'' || (1 + floor(random() * 5)::int)]::varchar[] END';

                WHEN 'json_arr' THEN
                    v_col_sql_type := 'json[]';
                    v_col_expr :=
                        'CASE WHEN random() < 0.1 THEN NULL '
                        || 'ELSE ARRAY[json_build_object(''idx'', gs, ''v'', left(md5(random()::text), 6)), '
                        || 'json_build_object(''active'', (random() > 0.5))]::json[] END';

                WHEN 'jsonb_arr' THEN
                    v_col_sql_type := 'jsonb[]';
                    v_col_expr :=
                        'CASE WHEN random() < 0.1 THEN NULL '
                        || 'ELSE ARRAY[jsonb_build_object(''seq'', gs, ''hash'', left(md5(random()::text), 8)), '
                        || 'jsonb_build_object(''weight'', floor(random() * 100)::int)]::jsonb[] END';

                WHEN 'domain_text' THEN
                    v_col_sql_type := format('%I.%I', v_target_schema, v_domain_text_name);
                    v_col_expr := format(
                        'CASE WHEN random() < 0.1 THEN NULL '
                        || 'ELSE (''dom_txt_'' || gs || ''_'' || left(md5(random()::text), 10))::%I.%I END',
                        v_target_schema, v_domain_text_name
                    );

                WHEN 'domain_jsonb' THEN
                    v_col_sql_type := format('%I.%I', v_target_schema, v_domain_jsonb_name);
                    v_col_expr := format(
                        'CASE WHEN random() < 0.1 THEN NULL '
                        || 'ELSE jsonb_build_object(''domain_row'', gs, ''ref'', left(md5(random()::text), 8))::%I.%I END',
                        v_target_schema, v_domain_jsonb_name
                    );

                WHEN 'int_col' THEN
                    v_col_sql_type := 'integer';
                    v_col_expr     := 'floor(random() * 10000)::integer';

                WHEN 'bool_col' THEN
                    v_col_sql_type := 'boolean';
                    v_col_expr     := '(random() > 0.5)';

                WHEN 'num_col' THEN
                    v_col_sql_type := 'numeric(12,2)';
                    v_col_expr     := 'round((random() * 9999.99)::numeric, 2)';

                WHEN 'ts_col' THEN
                    v_col_sql_type := 'timestamptz';
                    v_col_expr     := 'now() - (random() * interval ''365 days'')';
            END CASE;

            v_col_defs     := array_append(v_col_defs, format('%I %s', v_col_name, v_col_sql_type));
            v_insert_cols  := array_append(v_insert_cols, format('%I', v_col_name));
            v_select_exprs := array_append(v_select_exprs, v_col_expr);
            v_col_summary  := array_append(v_col_summary, v_col_name || ' (' || v_col_sql_type || ')');
        END LOOP;

        -- Create table
        v_create_sql := format(
            'CREATE TABLE %I.%I (%s);',
            v_target_schema,
            v_table_name,
            array_to_string(v_col_defs, ', ')
        );
        EXECUTE v_create_sql;

        -- Insert 50-100 randomly generated rows
        v_row_count := v_min_rows + floor(random() * (v_max_rows - v_min_rows + 1))::integer;
        v_insert_sql := format(
            'INSERT INTO %I.%I (%s) SELECT %s FROM generate_series(1, %s) AS gs;',
            v_target_schema,
            v_table_name,
            array_to_string(v_insert_cols, ', '),
            array_to_string(v_select_exprs, ', '),
            v_row_count
        );
        EXECUTE v_insert_sql;

        v_total_rows := v_total_rows + v_row_count;

        RAISE NOTICE '[%/%] Created %.% (% rows): %',
            i,
            v_table_count,
            v_target_schema,
            v_table_name,
            v_row_count,
            array_to_string(v_col_summary, ', ');
    END LOOP;

    RAISE NOTICE '=== Done: created % tables with % total rows in schema "%" ===',
        v_table_count, v_total_rows, v_target_schema;
END $$;
