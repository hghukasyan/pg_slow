/* pg_slow--0.5.0--0.6.0.sql
 *
 * Upgrade from 0.5.0 to 0.6.0: add evidence-based configuration diagnostics.
 * Existing tables and APIs are preserved unchanged.
 */
/* pg_slow 0.6.0 additions — evidence-based configuration diagnostics
 *
 * Read-only SECURITY INVOKER helpers over pg_settings and runtime stats.
 * No ALTER SYSTEM, reload, restart, or OS/hardware probing.
 * Findings are investigation candidates, not automatic tuning instructions.
 */

-- ---------------------------------------------------------------------------
-- Helpers
-- ---------------------------------------------------------------------------

CREATE FUNCTION pg_slow_setting_text(param_name text)
RETURNS text
LANGUAGE sql
STABLE
PARALLEL SAFE
SET search_path FROM CURRENT
AS $$
    SELECT s.setting
    FROM pg_catalog.pg_settings AS s
    WHERE s.name = param_name;
$$;

COMMENT ON FUNCTION pg_slow_setting_text(text) IS
    'Effective pg_settings.setting for a parameter, or NULL if not visible/absent';

REVOKE ALL ON FUNCTION pg_slow_setting_text(text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION pg_slow_setting_text(text) TO PUBLIC;

CREATE FUNCTION pg_slow_setting_num(param_name text)
RETURNS double precision
LANGUAGE plpgsql
STABLE
SET search_path FROM CURRENT
AS $$
#variable_conflict use_column
DECLARE
    v text;
BEGIN
    v := pg_slow_setting_text(param_name);
    IF v IS NULL OR v = '' THEN
        RETURN NULL;
    END IF;
    BEGIN
        RETURN v::double precision;
    EXCEPTION WHEN others THEN
        RETURN NULL;
    END;
END;
$$;

REVOKE ALL ON FUNCTION pg_slow_setting_num(text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION pg_slow_setting_num(text) TO PUBLIC;

CREATE FUNCTION pg_slow_setting_bool(param_name text)
RETURNS boolean
LANGUAGE plpgsql
STABLE
SET search_path FROM CURRENT
AS $$
DECLARE
    v text;
BEGIN
    v := lower(COALESCE(pg_slow_setting_text(param_name), ''));
    IF v = '' THEN
        RETURN NULL;
    END IF;
    IF v IN ('on', 'true', '1', 'yes') THEN
        RETURN true;
    ELSIF v IN ('off', 'false', '0', 'no') THEN
        RETURN false;
    END IF;
    RETURN NULL;
END;
$$;

REVOKE ALL ON FUNCTION pg_slow_setting_bool(text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION pg_slow_setting_bool(text) TO PUBLIC;

CREATE FUNCTION pg_slow_config_param_allowed(param_name text)
RETURNS boolean
LANGUAGE sql
IMMUTABLE
PARALLEL SAFE
SET search_path FROM CURRENT
AS $$
    SELECT param_name = ANY (ARRAY[
        'shared_buffers','work_mem','maintenance_work_mem','autovacuum_work_mem',
        'temp_buffers','hash_mem_multiplier','effective_cache_size',
        'max_connections','superuser_reserved_connections','reserved_connections',
        'max_worker_processes','max_parallel_workers','max_parallel_workers_per_gather',
        'max_parallel_maintenance_workers','autovacuum_max_workers',
        'wal_level','wal_buffers','wal_compression','synchronous_commit','fsync',
        'full_page_writes','max_wal_size','min_wal_size','wal_keep_size',
        'max_slot_wal_keep_size','archive_mode','archive_timeout',
        'checkpoint_timeout','checkpoint_completion_target','checkpoint_warning',
        'statement_timeout','lock_timeout','idle_in_transaction_session_timeout',
        'idle_session_timeout','transaction_timeout',
        'random_page_cost','seq_page_cost','cpu_tuple_cost','cpu_index_tuple_cost',
        'cpu_operator_cost','effective_io_concurrency','maintenance_io_concurrency',
        'default_statistics_target','plan_cache_mode','join_collapse_limit',
        'from_collapse_limit','geqo','geqo_threshold',
        'enable_seqscan','enable_indexscan','enable_indexonlyscan','enable_bitmapscan',
        'enable_tidscan','enable_nestloop','enable_hashjoin','enable_mergejoin',
        'enable_hashagg','enable_material','enable_sort','enable_gathermerge',
        'enable_partitionwise_join','enable_partitionwise_aggregate',
        'parallel_setup_cost','parallel_tuple_cost','min_parallel_table_scan_size',
        'min_parallel_index_scan_size','parallel_leader_participation',
        'autovacuum','autovacuum_naptime','autovacuum_vacuum_threshold',
        'autovacuum_vacuum_scale_factor','autovacuum_vacuum_insert_threshold',
        'autovacuum_vacuum_insert_scale_factor','autovacuum_analyze_threshold',
        'autovacuum_analyze_scale_factor','autovacuum_vacuum_cost_limit',
        'autovacuum_vacuum_cost_delay','autovacuum_freeze_max_age',
        'autovacuum_multixact_freeze_max_age','autovacuum_work_mem',
        'track_activities','track_counts','track_io_timing','track_wal_io_timing',
        'track_activity_query_size','compute_query_id','stats_fetch_consistency',
        'shared_preload_libraries',
        'pg_stat_statements.max','pg_stat_statements.track',
        'pg_stat_statements.track_planning','pg_stat_statements.save',
        'log_min_duration_statement','log_statement','log_lock_waits'
    ]);
$$;

COMMENT ON FUNCTION pg_slow_config_param_allowed(text) IS
    'Allowlist of non-sensitive configuration parameters eligible for diagnostic reporting';

REVOKE ALL ON FUNCTION pg_slow_config_param_allowed(text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION pg_slow_config_param_allowed(text) TO PUBLIC;

-- ---------------------------------------------------------------------------
-- Configuration inventory
-- ---------------------------------------------------------------------------

CREATE FUNCTION pg_slow_config(
    category_filter text DEFAULT NULL,
    name_filter text DEFAULT NULL,
    changed_from_default boolean DEFAULT NULL,
    pending_restart_only boolean DEFAULT false,
    result_limit integer DEFAULT 200
)
RETURNS TABLE (
    name text,
    setting text,
    unit text,
    category text,
    vartype text,
    min_val text,
    max_val text,
    boot_val text,
    reset_val text,
    source text,
    context text,
    pending_restart boolean,
    short_desc text,
    sourcefile text,
    sourceline integer,
    differs_from_boot boolean
)
LANGUAGE plpgsql
STABLE
SET search_path FROM CURRENT
AS $$
#variable_conflict use_column
DECLARE
    v_limit integer;
BEGIN
    IF result_limit IS NULL OR result_limit < 1 THEN
        RAISE EXCEPTION 'pg_slow_config: result_limit must be >= 1';
    END IF;
    v_limit := result_limit;

    RETURN QUERY
    SELECT
        s.name,
        CASE WHEN pg_slow_config_param_allowed(s.name) THEN s.setting ELSE NULL END,
        s.unit,
        s.category,
        s.vartype,
        s.min_val,
        s.max_val,
        CASE WHEN pg_slow_config_param_allowed(s.name) THEN s.boot_val ELSE NULL END,
        CASE WHEN pg_slow_config_param_allowed(s.name) THEN s.reset_val ELSE NULL END,
        s.source,
        s.context,
        s.pending_restart,
        s.short_desc,
        CASE WHEN pg_slow_config_param_allowed(s.name) THEN s.sourcefile ELSE NULL END,
        CASE WHEN pg_slow_config_param_allowed(s.name) THEN s.sourceline ELSE NULL END,
        (s.setting IS DISTINCT FROM s.boot_val)
    FROM pg_catalog.pg_settings AS s
    WHERE pg_slow_config_param_allowed(s.name)
      AND (category_filter IS NULL OR s.category ILIKE '%' || category_filter || '%')
      AND (name_filter IS NULL OR s.name ILIKE '%' || name_filter || '%')
      AND (changed_from_default IS NULL
           OR (changed_from_default AND s.setting IS DISTINCT FROM s.boot_val)
           OR (NOT changed_from_default AND s.setting IS NOT DISTINCT FROM s.boot_val))
      AND (NOT pending_restart_only OR s.pending_restart)
    ORDER BY s.category, s.name
    LIMIT v_limit;
END;
$$;

COMMENT ON FUNCTION pg_slow_config(text, text, boolean, boolean, integer) IS
    'Allowlisted pg_settings inventory; non-default is not evidence of misconfiguration';

REVOKE ALL ON FUNCTION pg_slow_config(text, text, boolean, boolean, integer) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION pg_slow_config(text, text, boolean, boolean, integer) TO PUBLIC;

-- ---------------------------------------------------------------------------
-- Memory configuration diagnostics
-- ---------------------------------------------------------------------------

CREATE FUNCTION pg_slow_config_memory(
    available_memory_bytes bigint DEFAULT NULL,
    available_cpu_count integer DEFAULT NULL,
    workload_class text DEFAULT 'UNKNOWN',
    result_limit integer DEFAULT 50
)
RETURNS TABLE (
    category text,
    signal text,
    parameter_name text,
    parameter_value text,
    supporting_metric text,
    metric_scope text,
    observation_period interval,
    priority text,
    evidence text,
    completeness text,
    investigations text,
    related_function text
)
LANGUAGE plpgsql
STABLE
SET search_path FROM CURRENT
AS $$
#variable_conflict use_column
DECLARE
    v_limit integer;
    v_wl text;
    v_temp_bytes bigint;
    v_temp_files bigint;
    v_active bigint;
    v_work_mem double precision;
    v_hash_mult double precision;
    v_max_conn double precision;
    v_max_par double precision;
    v_maint double precision;
    v_av_workers double precision;
BEGIN
    IF result_limit IS NULL OR result_limit < 1 THEN
        RAISE EXCEPTION 'pg_slow_config_memory: result_limit must be >= 1';
    END IF;
    IF available_memory_bytes IS NOT NULL AND available_memory_bytes <= 0 THEN
        RAISE EXCEPTION 'pg_slow_config_memory: available_memory_bytes must be > 0 when supplied';
    END IF;
    IF available_cpu_count IS NOT NULL AND available_cpu_count <= 0 THEN
        RAISE EXCEPTION 'pg_slow_config_memory: available_cpu_count must be > 0 when supplied';
    END IF;
    v_wl := upper(COALESCE(NULLIF(btrim(workload_class), ''), 'UNKNOWN'));
    IF v_wl NOT IN ('OLTP', 'ANALYTICS', 'MIXED', 'UNKNOWN') THEN
        RAISE EXCEPTION 'pg_slow_config_memory: unsupported workload_class "%" ', workload_class;
    END IF;
    v_limit := result_limit;
    v_work_mem := pg_slow_setting_num('work_mem');
    v_hash_mult := COALESCE(pg_slow_setting_num('hash_mem_multiplier'), 1);
    v_max_conn := pg_slow_setting_num('max_connections');
    v_max_par := pg_slow_setting_num('max_parallel_workers');
    v_maint := pg_slow_setting_num('maintenance_work_mem');
    v_av_workers := COALESCE(pg_slow_setting_num('autovacuum_max_workers'), 3);

    SELECT COALESCE(sum(temp_bytes), 0), COALESCE(sum(temp_files), 0)
    INTO v_temp_bytes, v_temp_files
    FROM pg_catalog.pg_stat_database
    WHERE datname = pg_catalog.current_database();

    SELECT count(*) INTO v_active
    FROM pg_catalog.pg_stat_activity
    WHERE backend_type = 'client backend' AND state = 'active'
      AND pid IS DISTINCT FROM pg_catalog.pg_backend_pid();

    RETURN QUERY
    WITH rows AS (
        SELECT * FROM (VALUES
            (
                'MEMORY'::text,
                CASE WHEN available_memory_bytes IS NULL
                     THEN 'HOST_MEMORY_INFORMATION_UNAVAILABLE'
                     ELSE NULL END,
                NULL::text,
                NULL::text,
                CASE WHEN available_memory_bytes IS NULL
                     THEN 'host_ram_unknown'
                     ELSE 'host_ram_bytes=' || available_memory_bytes::text END,
                'caller_supplied'::text,
                NULL::interval,
                'INFO'::text,
                'PostgreSQL SQL cannot reliably discover host/container RAM; memory recommendations that need host size are skipped unless available_memory_bytes is supplied.',
                CASE WHEN available_memory_bytes IS NULL THEN 'INSUFFICIENT_EVIDENCE' ELSE 'OBSERVED' END,
                'Supply available_memory_bytes only when known. Do not invent host RAM. effective_cache_size is a planner hint, not allocated memory.',
                'pg_slow_config_memory'::text
            ),
            (
                'MEMORY',
                CASE WHEN v_temp_bytes >= 10485760 OR v_temp_files >= 10
                     THEN 'TEMP_ACTIVITY_REQUIRES_MEMORY_REVIEW' END,
                'work_mem',
                pg_slow_setting_text('work_mem'),
                format('temp_bytes=%s temp_files=%s', v_temp_bytes, v_temp_files),
                'current_database_cumulative',
                NULL,
                'MEDIUM',
                'Observed temporary file/block activity may involve sorts/hashes/materialize. work_mem is per eligible operation (and may interact with hash_mem_multiplier / parallel workers), not one allocation per connection.',
                CASE WHEN v_temp_bytes > 0 OR v_temp_files > 0 THEN 'OBSERVED' ELSE 'INSUFFICIENT_EVIDENCE' END,
                'Inspect plans for temp-using nodes and concurrency. Do not assume raising work_mem will eliminate temp files or that temp files prove memory exhaustion.',
                'pg_slow_config_memory'
            ),
            (
                'MEMORY',
                'CONCURRENT_MEMORY_EXPOSURE',
                'work_mem',
                pg_slow_setting_text('work_mem'),
                format(
                    'illustrative_exposure_bytes≈%s (assumptions: active=%s ops_per_query=2 hash_mult=%s); NOT measured RSS',
                    round(COALESCE(v_work_mem,0) * 1024.0 * GREATEST(v_active,1) * 2 * COALESCE(v_hash_mult,1)),
                    v_active,
                    v_hash_mult
                ),
                'illustrative_scenario',
                NULL,
                'INFO',
                'Illustrative concurrent memory exposure only. max_connections×work_mem is NOT exact PostgreSQL memory use. Parallel workers and multiple nodes multiply demand.',
                'PARTIAL_EVIDENCE',
                format('Workload class=%s. Review work_mem with concurrency and query shape; never auto-change memory settings.', v_wl),
                'pg_slow_config_memory'
            ),
            (
                'MEMORY',
                CASE WHEN COALESCE(v_max_par,0) > 0 AND COALESCE(v_hash_mult,1) > 1
                     THEN 'PARALLEL_MEMORY_MULTIPLIER' END,
                'hash_mem_multiplier',
                pg_slow_setting_text('hash_mem_multiplier'),
                format('max_parallel_workers=%s work_mem=%s', pg_slow_setting_text('max_parallel_workers'), pg_slow_setting_text('work_mem')),
                'configuration',
                NULL,
                'INFO',
                'Hash operations may use work_mem × hash_mem_multiplier; parallel workers can each consume memory. This is configuration relationship context, not measured allocation.',
                'OBSERVED',
                'Consider parallel + hash memory together under ANALYTICS workloads; do not auto-tune.',
                'pg_slow_config_parallel'
            ),
            (
                'MEMORY',
                'MAINTENANCE_MEMORY_CONCURRENCY',
                'maintenance_work_mem',
                pg_slow_setting_text('maintenance_work_mem'),
                format(
                    'illustrative_autovacuum_exposure≈%s (autovacuum_max_workers×maintenance_or_av_work_mem); NOT measured',
                    round(COALESCE(NULLIF(pg_slow_setting_num('autovacuum_work_mem'), -1), v_maint, 0) * 1024.0 * COALESCE(v_av_workers,1))
                ),
                'illustrative_scenario',
                NULL,
                'INFO',
                'Concurrent vacuum/create-index activity can multiply maintenance_work_mem (or autovacuum_work_mem when set).',
                'PARTIAL_EVIDENCE',
                'Review maintenance concurrency before raising maintenance_work_mem. Do not auto-change settings.',
                'pg_slow_config_autovacuum'
            ),
            (
                'MEMORY',
                CASE WHEN pg_slow_setting_text('effective_cache_size') IS NOT NULL
                     THEN 'MEMORY_OBSERVATION_INCOMPLETE' END,
                'effective_cache_size',
                pg_slow_setting_text('effective_cache_size'),
                'planner_hint_only',
                'configuration',
                NULL,
                'INFO',
                'effective_cache_size is a planner cost hint and does not allocate RAM.',
                'OBSERVED',
                'Do not treat effective_cache_size as PostgreSQL or OS memory consumption.',
                'pg_slow_config_planner'
            )
        ) AS v(category, signal, parameter_name, parameter_value, supporting_metric, metric_scope, observation_period, priority, evidence, completeness, investigations, related_function)
    )
    SELECT *
    FROM rows
    WHERE signal IS NOT NULL
    ORDER BY CASE priority WHEN 'HIGH' THEN 0 WHEN 'MEDIUM' THEN 1 ELSE 2 END, signal
    LIMIT v_limit;
END;
$$;

COMMENT ON FUNCTION pg_slow_config_memory(bigint, integer, text, integer) IS
    'Memory-related configuration observations; optional caller-supplied hardware context; no auto-tuning';

REVOKE ALL ON FUNCTION pg_slow_config_memory(bigint, integer, text, integer) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION pg_slow_config_memory(bigint, integer, text, integer) TO PUBLIC;

-- ---------------------------------------------------------------------------
-- WAL diagnostics
-- ---------------------------------------------------------------------------

CREATE FUNCTION pg_slow_config_wal(
    result_limit integer DEFAULT 50
)
RETURNS TABLE (
    category text,
    signal text,
    parameter_name text,
    parameter_value text,
    supporting_metric text,
    metric_scope text,
    observation_period interval,
    priority text,
    evidence text,
    completeness text,
    investigations text,
    related_function text
)
LANGUAGE plpgsql
STABLE
SET search_path FROM CURRENT
AS $$
#variable_conflict use_column
DECLARE
    v_limit integer;
    v_ver integer := current_setting('server_version_num')::integer;
    v_wal_bytes numeric;
    v_wal_buffers_full numeric;
    v_fpw numeric;
    v_failed bigint;
    v_last_fail timestamptz;
    v_slots bigint;
BEGIN
    IF result_limit IS NULL OR result_limit < 1 THEN
        RAISE EXCEPTION 'pg_slow_config_wal: result_limit must be >= 1';
    END IF;
    v_limit := result_limit;

    BEGIN
        EXECUTE $q$SELECT wal_bytes::numeric,
                         COALESCE(wal_buffers_full,0)::numeric,
                         COALESCE(full_page_images,0)::numeric
                  FROM pg_catalog.pg_stat_wal$q$
        INTO v_wal_bytes, v_wal_buffers_full, v_fpw;
    EXCEPTION WHEN undefined_table OR undefined_column THEN
        v_wal_bytes := NULL;
        v_wal_buffers_full := NULL;
        v_fpw := NULL;
    END;

    SELECT count(*) FILTER (WHERE failed_count > 0), max(last_failed_time)
    INTO v_failed, v_last_fail
    FROM pg_catalog.pg_stat_archiver;

    SELECT count(*) INTO v_slots
    FROM pg_catalog.pg_replication_slots
    WHERE restart_lsn IS NOT NULL OR confirmed_flush_lsn IS NOT NULL;

    RETURN QUERY
    SELECT * FROM (VALUES
        (
            'WAL'::text,
            CASE WHEN COALESCE(v_wal_buffers_full, 0) >= 1
                 THEN 'WAL_BUFFER_PRESSURE_OBSERVED' END,
            'wal_buffers'::text,
            pg_slow_setting_text('wal_buffers'),
            format('wal_buffers_full=%s wal_bytes=%s', v_wal_buffers_full, v_wal_bytes),
            'instance_cumulative'::text,
            NULL::interval,
            'MEDIUM'::text,
            'pg_stat_wal.wal_buffers_full > 0 indicates WAL buffer pressure was observed at some point since stats reset; this is cumulative, not a current rate.',
            CASE WHEN v_wal_buffers_full IS NULL THEN 'NOT_SUPPORTED' ELSE 'OBSERVED' END,
            'Review wal_buffers with write workload; do not invent WAL rates without a timed interval. Do not weaken fsync/synchronous_commit for performance.',
            'pg_slow_config_wal'::text
        ),
        (
            'WAL',
            CASE WHEN COALESCE(v_wal_bytes, 0) >= 104857600
                 THEN 'HIGH_WAL_GENERATION' END,
            'max_wal_size',
            pg_slow_setting_text('max_wal_size'),
            format('cumulative_wal_bytes=%s full_page_images=%s', v_wal_bytes, v_fpw),
            'instance_cumulative',
            NULL,
            'INFO',
            'Cumulative WAL bytes since stats reset. Not a current generation rate. Full-page images are expected after checkpoints and are not inherently inefficient.',
            CASE WHEN v_wal_bytes IS NULL THEN 'NOT_SUPPORTED' ELSE 'OBSERVED' END,
            'Use timed snapshots for rates. max_wal_size is not a hard disk-usage cap. Do not auto-increase max_wal_size.',
            'pg_slow_config_wal'
        ),
        (
            'WAL',
            CASE WHEN COALESCE(v_fpw, 0) > 0 THEN 'FULL_PAGE_IMAGE_ACTIVITY' END,
            'full_page_writes',
            pg_slow_setting_text('full_page_writes'),
            format('full_page_images=%s', v_fpw),
            'instance_cumulative',
            NULL,
            'INFO',
            'Full-page image activity observed in WAL stats. Often expected; not automatic evidence of misconfiguration.',
            CASE WHEN v_fpw IS NULL THEN 'NOT_SUPPORTED' ELSE 'OBSERVED' END,
            'Do not disable full_page_writes as a generic performance tip.',
            'pg_slow_config_wal'
        ),
        (
            'WAL',
            CASE WHEN COALESCE(v_failed, 0) > 0 THEN 'WAL_ARCHIVING_FAILURE' END,
            'archive_mode',
            pg_slow_setting_text('archive_mode'),
            format('failed_count_present last_failed_time=%s', v_last_fail),
            'instance',
            NULL,
            'HIGH',
            'pg_stat_archiver reports archive failures. Investigate archive command/storage; do not auto-disable archiving.',
            'OBSERVED',
            'Inspect archive logs and destination health. Durability/HA implications require operator judgment.',
            'pg_slow_config_wal'
        ),
        (
            'WAL',
            CASE WHEN COALESCE(v_slots, 0) > 0 THEN 'REPLICATION_WAL_RETENTION' END,
            'max_slot_wal_keep_size',
            pg_slow_setting_text('max_slot_wal_keep_size'),
            format('replication_slots_with_lsn=%s', v_slots),
            'instance',
            NULL,
            'INFO',
            'Replication slots can retain WAL independently of max_wal_size. Correlate with pg_slow_vacuum_horizon() for xmin retention separately.',
            'OBSERVED',
            'Inspect slot consumers before altering retention. Do not drop slots automatically.',
            'pg_slow_vacuum_horizon'
        ),
        (
            'WAL',
            CASE WHEN pg_slow_setting_bool('fsync') IS FALSE
                   OR pg_slow_setting_text('synchronous_commit') IN ('off', 'local')
                 THEN 'DURABILITY_CONFIGURATION_REQUIRES_REVIEW' END,
            'synchronous_commit',
            pg_slow_setting_text('synchronous_commit'),
            format('fsync=%s full_page_writes=%s', pg_slow_setting_text('fsync'), pg_slow_setting_text('full_page_writes')),
            'configuration',
            NULL,
            'HIGH',
            'Durability-sensitive settings differ from the strongest defaults. This may be intentional; report for explicit review only.',
            'OBSERVED',
            'Do not weaken durability as a generic optimization. Confirm RPO requirements with operators.',
            'pg_slow_config_wal'
        )
    ) AS v(category, signal, parameter_name, parameter_value, supporting_metric, metric_scope, observation_period, priority, evidence, completeness, investigations, related_function)
    WHERE signal IS NOT NULL
    ORDER BY CASE priority WHEN 'HIGH' THEN 0 WHEN 'MEDIUM' THEN 1 ELSE 2 END, signal
    LIMIT v_limit;
END;
$$;

COMMENT ON FUNCTION pg_slow_config_wal(integer) IS
    'WAL/archiving/durability configuration observations; cumulative counters are not rates';

REVOKE ALL ON FUNCTION pg_slow_config_wal(integer) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION pg_slow_config_wal(integer) TO PUBLIC;

-- ---------------------------------------------------------------------------
-- Checkpoint diagnostics (version-aware)
-- ---------------------------------------------------------------------------

CREATE FUNCTION pg_slow_config_checkpoints(
    result_limit integer DEFAULT 50
)
RETURNS TABLE (
    category text,
    signal text,
    parameter_name text,
    parameter_value text,
    supporting_metric text,
    metric_scope text,
    observation_period interval,
    priority text,
    evidence text,
    completeness text,
    investigations text,
    related_function text
)
LANGUAGE plpgsql
STABLE
SET search_path FROM CURRENT
AS $$
#variable_conflict use_column
DECLARE
    v_limit integer;
    v_timed numeric;
    v_req numeric;
    v_write numeric;
    v_sync numeric;
    v_reset timestamptz;
    v_src text;
BEGIN
    IF result_limit IS NULL OR result_limit < 1 THEN
        RAISE EXCEPTION 'pg_slow_config_checkpoints: result_limit must be >= 1';
    END IF;
    v_limit := result_limit;

    -- Prefer pg_stat_checkpointer (PG17+); fall back to pg_stat_bgwriter fields.
    BEGIN
        EXECUTE $q$
            SELECT checkpoints_timed::numeric, checkpoints_req::numeric,
                   checkpoint_write_time::numeric, checkpoint_sync_time::numeric,
                   stats_reset
            FROM pg_catalog.pg_stat_checkpointer
        $q$ INTO v_timed, v_req, v_write, v_sync, v_reset;
        v_src := 'pg_stat_checkpointer';
    EXCEPTION WHEN undefined_table OR undefined_column THEN
        BEGIN
            EXECUTE $q$
                SELECT checkpoints_timed::numeric, checkpoints_req::numeric,
                       checkpoint_write_time::numeric, checkpoint_sync_time::numeric,
                       stats_reset
                FROM pg_catalog.pg_stat_bgwriter
            $q$ INTO v_timed, v_req, v_write, v_sync, v_reset;
            v_src := 'pg_stat_bgwriter';
        EXCEPTION WHEN undefined_column THEN
            v_timed := NULL; v_req := NULL; v_write := NULL; v_sync := NULL; v_reset := NULL;
            v_src := 'unavailable';
        END;
    END;

    RETURN QUERY
    SELECT * FROM (VALUES
        (
            'CHECKPOINT'::text,
            CASE WHEN COALESCE(v_req,0) + COALESCE(v_timed,0) >= 10
                  AND pg_slow_safe_ratio(COALESCE(v_req,0)::double precision,
                        NULLIF(COALESCE(v_req,0)+COALESCE(v_timed,0),0)::double precision) >= 0.5
                 THEN 'FREQUENT_REQUESTED_CHECKPOINTS' END,
            'max_wal_size'::text,
            pg_slow_setting_text('max_wal_size'),
            format('source=%s timed=%s requested=%s requested_share=%s stats_reset=%s',
                   v_src, v_timed, v_req,
                   round(pg_slow_safe_ratio(COALESCE(v_req,0)::double precision,
                         NULLIF(COALESCE(v_req,0)+COALESCE(v_timed,0),0)::double precision)::numeric, 3),
                   v_reset),
            'instance_cumulative'::text,
            CASE WHEN v_reset IS NULL THEN NULL ELSE pg_catalog.now() - v_reset END,
            'MEDIUM'::text,
            'Requested checkpoints are a substantial share of observed checkpoints since stats reset. Not all requested checkpoints are caused by max_wal_size.',
            CASE WHEN v_req IS NULL THEN 'NOT_SUPPORTED' ELSE 'OBSERVED' END,
            'Review write volume and checkpoint_timeout/max_wal_size together. Do not auto-increase max_wal_size. Interval length since stats_reset affects interpretation.',
            'pg_slow_config_checkpoints'::text
        ),
        (
            'CHECKPOINT',
            CASE WHEN COALESCE(v_write,0) >= 10000 THEN 'CHECKPOINT_WRITE_ACTIVITY' END,
            'checkpoint_completion_target',
            pg_slow_setting_text('checkpoint_completion_target'),
            format('checkpoint_write_time_ms_sum=%s mean_write_ms=%s',
                   v_write,
                   round(pg_slow_safe_ratio(COALESCE(v_write,0)::double precision,
                         NULLIF(COALESCE(v_timed,0)+COALESCE(v_req,0),0)::double precision)::numeric, 2)),
            'instance_cumulative',
            CASE WHEN v_reset IS NULL THEN NULL ELSE pg_catalog.now() - v_reset END,
            'INFO',
            'Cumulative checkpoint write time observed. Mean is over checkpoint count since reset; not application latency.',
            CASE WHEN v_write IS NULL THEN 'NOT_SUPPORTED' ELSE 'OBSERVED' END,
            'Correlate with I/O timing if enabled. Do not infer user-facing latency from checkpoint counters alone.',
            'pg_slow_config_checkpoints'
        ),
        (
            'CHECKPOINT',
            CASE WHEN COALESCE(v_sync,0) >= 10000 THEN 'CHECKPOINT_SYNC_ACTIVITY' END,
            'checkpoint_timeout',
            pg_slow_setting_text('checkpoint_timeout'),
            format('checkpoint_sync_time_ms_sum=%s', v_sync),
            'instance_cumulative',
            CASE WHEN v_reset IS NULL THEN NULL ELSE pg_catalog.now() - v_reset END,
            'INFO',
            'Cumulative checkpoint sync time observed since stats reset.',
            CASE WHEN v_sync IS NULL THEN 'NOT_SUPPORTED' ELSE 'OBSERVED' END,
            'Requires storage/context review; disabled timing elsewhere does not prove zero latency.',
            'pg_slow_config_io'
        ),
        (
            'CHECKPOINT',
            CASE WHEN v_src = 'unavailable' THEN 'CHECKPOINT_OBSERVATION_INCOMPLETE' END,
            NULL,
            NULL,
            'checkpoint_stats_unavailable',
            'instance',
            NULL,
            'INFO',
            'Checkpoint counters are not available in this PostgreSQL build/view combination.',
            'NOT_SUPPORTED',
            'Upgrade path or visibility may limit checkpoint diagnostics.',
            'pg_slow_config_checkpoints'
        )
    ) AS v(category, signal, parameter_name, parameter_value, supporting_metric, metric_scope, observation_period, priority, evidence, completeness, investigations, related_function)
    WHERE signal IS NOT NULL
    ORDER BY CASE priority WHEN 'HIGH' THEN 0 WHEN 'MEDIUM' THEN 1 ELSE 2 END, signal
    LIMIT v_limit;
END;
$$;

COMMENT ON FUNCTION pg_slow_config_checkpoints(integer) IS
    'Checkpoint configuration observations using pg_stat_checkpointer or pg_stat_bgwriter';

REVOKE ALL ON FUNCTION pg_slow_config_checkpoints(integer) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION pg_slow_config_checkpoints(integer) TO PUBLIC;

-- ---------------------------------------------------------------------------
-- Connection configuration diagnostics
-- ---------------------------------------------------------------------------

CREATE FUNCTION pg_slow_config_connections(
    result_limit integer DEFAULT 50
)
RETURNS TABLE (
    category text,
    signal text,
    parameter_name text,
    parameter_value text,
    supporting_metric text,
    metric_scope text,
    observation_period interval,
    priority text,
    evidence text,
    completeness text,
    investigations text,
    related_function text
)
LANGUAGE plpgsql
STABLE
SET search_path FROM CURRENT
AS $$
#variable_conflict use_column
DECLARE
    v_limit integer;
    v_max integer;
    v_clients bigint;
    v_active bigint;
    v_idle bigint;
    v_idle_xact bigint;
    v_util numeric;
    v_blocking bigint;
    v_long bigint;
BEGIN
    IF result_limit IS NULL OR result_limit < 1 THEN
        RAISE EXCEPTION 'pg_slow_config_connections: result_limit must be >= 1';
    END IF;
    v_limit := result_limit;
    v_max := COALESCE(pg_slow_setting_num('max_connections')::integer, 0);

    SELECT
        count(*) FILTER (WHERE backend_type = 'client backend'),
        count(*) FILTER (WHERE backend_type = 'client backend' AND state = 'active'),
        count(*) FILTER (WHERE backend_type = 'client backend' AND state = 'idle'),
        count(*) FILTER (WHERE backend_type = 'client backend' AND state LIKE 'idle in transaction%')
    INTO v_clients, v_active, v_idle, v_idle_xact
    FROM pg_catalog.pg_stat_activity
    WHERE pid IS DISTINCT FROM pg_catalog.pg_backend_pid();

    v_util := CASE WHEN v_max > 0 THEN round((v_clients::numeric * 100.0) / v_max::numeric, 1) ELSE NULL END;

    SELECT count(*) INTO v_blocking FROM pg_slow_blocking('all_databases');
    SELECT count(*) INTO v_long
    FROM pg_catalog.pg_stat_activity
    WHERE xact_start IS NOT NULL
      AND (pg_catalog.now() - xact_start) >= interval '5 minutes'
      AND pid IS DISTINCT FROM pg_catalog.pg_backend_pid();

    RETURN QUERY
    SELECT * FROM (VALUES
        (
            'CONNECTIONS'::text,
            CASE WHEN COALESCE(v_util,0) >= 80 THEN 'CONNECTION_CAPACITY_PRESSURE' END,
            'max_connections'::text,
            pg_slow_setting_text('max_connections'),
            format('clients=%s util_pct=%s reserved_superuser=%s reserved=%s',
                   v_clients, v_util,
                   pg_slow_setting_text('superuser_reserved_connections'),
                   COALESCE(pg_slow_setting_text('reserved_connections'), 'n/a')),
            'instance'::text,
            NULL::interval,
            CASE WHEN COALESCE(v_blocking,0) >= 1 AND COALESCE(v_util,0) >= 80 THEN 'HIGH' ELSE 'MEDIUM' END,
            'Client backend utilization is high relative to max_connections. Role/database limits and reserved slots can reduce practical capacity further.',
            'OBSERVED',
            'Inspect pooling and connection distribution via pg_slow_connections(). Do not automatically raise max_connections.',
            'pg_slow_connections'::text
        ),
        (
            'CONNECTIONS',
            CASE WHEN COALESCE(v_clients,0) >= 20
                  AND pg_slow_safe_ratio(v_idle::double precision, NULLIF(v_clients,0)::double precision) >= 0.7
                 THEN 'HIGH_IDLE_CONNECTION_SHARE' END,
            'max_connections',
            pg_slow_setting_text('max_connections'),
            format('idle=%s clients=%s', v_idle, v_clients),
            'instance',
            NULL,
            'INFO',
            'Many idle client backends observed. This is not proof of a connection leak.',
            'OBSERVED',
            'CONNECTION_POOLING_INVESTIGATION may be warranted; review application pool settings without requiring a specific pooler product.',
            'pg_slow_connections'
        ),
        (
            'CONNECTIONS',
            CASE WHEN COALESCE(v_idle_xact,0) >= 1
                  AND (pg_slow_setting_text('idle_in_transaction_session_timeout') IS NULL
                       OR pg_slow_setting_text('idle_in_transaction_session_timeout') IN ('0', '0s', '0ms'))
                 THEN 'IDLE_TRANSACTION_TIMEOUT_REVIEW' END,
            'idle_in_transaction_session_timeout',
            pg_slow_setting_text('idle_in_transaction_session_timeout'),
            format('idle_in_transaction_backends=%s long_xacts_ge_5m=%s blocking_edges=%s',
                   v_idle_xact, v_long, v_blocking),
            'instance',
            NULL,
            CASE WHEN COALESCE(v_blocking,0) >= 1 THEN 'MEDIUM' ELSE 'INFO' END,
            'Idle-in-transaction sessions observed while idle_in_transaction_session_timeout is unset/disabled at the inspected setting level.',
            'OBSERVED',
            'Timeouts may differ by role/database/session. Do not auto-terminate sessions. Review with pg_slow_transactions()/pg_slow_incident().',
            'pg_slow_transactions'
        ),
        (
            'CONNECTIONS',
            CASE WHEN pg_slow_setting_text('lock_timeout') IS NOT NULL
                  AND pg_slow_setting_text('lock_timeout') NOT IN ('0','0s','0ms')
                 THEN 'LOCK_TIMEOUT_CONFIGURATION_REVIEW' END,
            'lock_timeout',
            pg_slow_setting_text('lock_timeout'),
            format('blocking_edges=%s', v_blocking),
            'configuration',
            NULL,
            'INFO',
            'Non-zero lock_timeout is configured. Not universally correct or incorrect.',
            'OBSERVED',
            'Confirm timeout policy matches application expectations; session/role overrides may differ.',
            'pg_slow_blocking'
        ),
        (
            'CONNECTIONS',
            CASE WHEN pg_slow_setting_text('statement_timeout') IS NOT NULL
                  AND pg_slow_setting_text('statement_timeout') NOT IN ('0','0s','0ms')
                 THEN 'STATEMENT_TIMEOUT_CONFIGURATION_REVIEW' END,
            'statement_timeout',
            pg_slow_setting_text('statement_timeout'),
            'configured_non_zero',
            'configuration',
            NULL,
            'INFO',
            'Non-zero statement_timeout configured. There is no universal correct value.',
            'OBSERVED',
            'Do not recommend a single global statement_timeout for all workloads.',
            'pg_slow_config_connections'
        ),
        (
            'CONNECTIONS',
            CASE WHEN COALESCE(v_clients,0) >= 20 AND COALESCE(v_idle,0) >= 10
                 THEN 'CONNECTION_POOLING_INVESTIGATION' END,
            'max_connections',
            pg_slow_setting_text('max_connections'),
            format('clients=%s idle=%s active=%s', v_clients, v_idle, v_active),
            'instance',
            NULL,
            'INFO',
            'Idle-heavy client footprint may benefit from pooling review. Not proof of leak or required pooler product.',
            'PARTIAL_EVIDENCE',
            'Investigate application connection lifecycle and pooling behavior.',
            'pg_slow_connections'
        )
    ) AS v(category, signal, parameter_name, parameter_value, supporting_metric, metric_scope, observation_period, priority, evidence, completeness, investigations, related_function)
    WHERE signal IS NOT NULL
    ORDER BY CASE priority WHEN 'HIGH' THEN 0 WHEN 'MEDIUM' THEN 1 ELSE 2 END, signal
    LIMIT v_limit;
END;
$$;

COMMENT ON FUNCTION pg_slow_config_connections(integer) IS
    'Connection/timeout configuration observations; reuses live activity evidence';

REVOKE ALL ON FUNCTION pg_slow_config_connections(integer) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION pg_slow_config_connections(integer) TO PUBLIC;

-- ---------------------------------------------------------------------------
-- Planner diagnostics
-- ---------------------------------------------------------------------------

CREATE FUNCTION pg_slow_config_planner(
    result_limit integer DEFAULT 50
)
RETURNS TABLE (
    category text,
    signal text,
    parameter_name text,
    parameter_value text,
    supporting_metric text,
    metric_scope text,
    observation_period interval,
    priority text,
    evidence text,
    completeness text,
    investigations text,
    related_function text
)
LANGUAGE plpgsql
STABLE
SET search_path FROM CURRENT
AS $$
#variable_conflict use_column
DECLARE
    v_limit integer;
    v_plan_ms double precision;
    v_exec_ms double precision;
    v_disabled text[];
    v_stats_cand bigint;
BEGIN
    IF result_limit IS NULL OR result_limit < 1 THEN
        RAISE EXCEPTION 'pg_slow_config_planner: result_limit must be >= 1';
    END IF;
    v_limit := result_limit;

    SELECT COALESCE(sum(total_plan_time), 0), COALESCE(sum(total_exec_time), 0)
    INTO v_plan_ms, v_exec_ms
    FROM pg_stat_statements
    WHERE dbid = (SELECT oid FROM pg_database WHERE datname = current_database());

    SELECT array_agg(p ORDER BY p) INTO v_disabled
    FROM (
        SELECT name AS p
        FROM (
            VALUES
                ('enable_seqscan'),('enable_indexscan'),('enable_indexonlyscan'),
                ('enable_bitmapscan'),('enable_tidscan'),('enable_nestloop'),
                ('enable_hashjoin'),('enable_mergejoin'),('enable_hashagg'),
                ('enable_material'),('enable_sort'),('enable_gathermerge')
        ) AS x(name)
        WHERE pg_slow_setting_bool(name) IS FALSE
    ) d;

    SELECT count(*) INTO v_stats_cand
    FROM pg_slow_statistics(NULL, 100000, false) s
    WHERE cardinality(s.signals) > 0;

    RETURN QUERY
    SELECT * FROM (VALUES
        (
            'PLANNER'::text,
            CASE WHEN v_plan_ms >= 1000
                  AND pg_slow_safe_ratio(v_plan_ms, NULLIF(v_exec_ms,0)) >= 0.20
                 THEN 'HIGH_PLANNING_OVERHEAD' END,
            'plan_cache_mode'::text,
            pg_slow_setting_text('plan_cache_mode'),
            format('sum_total_plan_time_ms=%s sum_total_exec_time_ms=%s ratio=%s',
                   round(v_plan_ms::numeric,1), round(v_exec_ms::numeric,1),
                   round(pg_slow_safe_ratio(v_plan_ms, NULLIF(v_exec_ms,0))::numeric, 3)),
            'current_database_pg_stat_statements'::text,
            NULL::interval,
            'MEDIUM'::text,
            'Planning time is material relative to execution time in tracked statements. This does not prove plan_cache_mode is the cause.',
            CASE WHEN v_exec_ms = 0 AND v_plan_ms = 0 THEN 'INSUFFICIENT_EVIDENCE' ELSE 'OBSERVED' END,
            'Inspect prepared-statement behavior and complex queries. Do not auto-run EXPLAIN. Do not assume a universal plan_cache_mode.',
            'pg_slow_diagnose'::text
        ),
        (
            'PLANNER',
            CASE WHEN cardinality(v_disabled) > 0 THEN 'PLANNER_METHOD_DISABLED' END,
            COALESCE(v_disabled[1], 'enable_*'),
            'off',
            format('disabled_methods=%s', array_to_string(v_disabled, ',')),
            'configuration',
            NULL,
            'INFO',
            'One or more planner enable_* switches are off. This may be intentional for experiments; not automatically the root cause of slow queries.',
            'OBSERVED',
            'Do not recommend disabling seqscan/joins as generic fixes. Confirm why methods are disabled.',
            'pg_slow_config_planner'
        ),
        (
            'PLANNER',
            CASE WHEN COALESCE(v_stats_cand,0) >= 1 THEN 'STATISTICS_FRESHNESS_REQUIRES_REVIEW' END,
            'default_statistics_target',
            pg_slow_setting_text('default_statistics_target'),
            format('statistics_candidate_tables=%s', v_stats_cand),
            'current_database',
            NULL,
            'MEDIUM',
            'Structural statistics diagnostics report freshness candidates. Stale stats may affect plans but are not proof of a specific bad plan.',
            'OBSERVED',
            'Review with pg_slow_statistics(). Do not auto-ANALYZE or change statistics targets.',
            'pg_slow_statistics'
        ),
        (
            'PLANNER',
            'PLANNER_COST_CONFIGURATION_REVIEW',
            'random_page_cost',
            pg_slow_setting_text('random_page_cost'),
            format('seq_page_cost=%s effective_cache_size=%s effective_io_concurrency=%s',
                   pg_slow_setting_text('seq_page_cost'),
                   pg_slow_setting_text('effective_cache_size'),
                   pg_slow_setting_text('effective_io_concurrency')),
            'configuration',
            NULL,
            'INFO',
            'Planner cost parameters are configuration inputs. Shared-buffer stats do not prove SSD/HDD characteristics.',
            'PARTIAL_EVIDENCE',
            'Do not recommend a universal random_page_cost. Need storage/plan evidence before changing costs.',
            'pg_slow_config_planner'
        ),
        (
            'PLANNER',
            CASE WHEN pg_slow_setting_text('plan_cache_mode') IS DISTINCT FROM 'auto'
                 THEN 'PLAN_CACHE_CONFIGURATION_REVIEW' END,
            'plan_cache_mode',
            pg_slow_setting_text('plan_cache_mode'),
            'non_default_or_explicit_mode',
            'configuration',
            NULL,
            'INFO',
            'plan_cache_mode is explicitly set. Latency causation requires plan-level evidence.',
            'OBSERVED',
            'Do not attribute latency to plan_cache_mode without EXPLAIN evidence collected outside automatic pg_slow actions.',
            'pg_slow_config_planner'
        )
    ) AS v(category, signal, parameter_name, parameter_value, supporting_metric, metric_scope, observation_period, priority, evidence, completeness, investigations, related_function)
    WHERE signal IS NOT NULL
    ORDER BY CASE priority WHEN 'HIGH' THEN 0 WHEN 'MEDIUM' THEN 1 ELSE 2 END, signal
    LIMIT v_limit;
END;
$$;

COMMENT ON FUNCTION pg_slow_config_planner(integer) IS
    'Planner configuration observations; does not auto-EXPLAIN or disable methods as generic fixes';

REVOKE ALL ON FUNCTION pg_slow_config_planner(integer) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION pg_slow_config_planner(integer) TO PUBLIC;

-- ---------------------------------------------------------------------------
-- Parallel execution diagnostics
-- ---------------------------------------------------------------------------

CREATE FUNCTION pg_slow_config_parallel(
    result_limit integer DEFAULT 50
)
RETURNS TABLE (
    category text,
    signal text,
    parameter_name text,
    parameter_value text,
    supporting_metric text,
    metric_scope text,
    observation_period interval,
    priority text,
    evidence text,
    completeness text,
    investigations text,
    related_function text
)
LANGUAGE plpgsql
STABLE
SET search_path FROM CURRENT
AS $$
#variable_conflict use_column
DECLARE
    v_limit integer;
    v_workers bigint;
    v_max_par double precision;
    v_max_wp double precision;
    v_per_gather double precision;
BEGIN
    IF result_limit IS NULL OR result_limit < 1 THEN
        RAISE EXCEPTION 'pg_slow_config_parallel: result_limit must be >= 1';
    END IF;
    v_limit := result_limit;
    v_max_par := pg_slow_setting_num('max_parallel_workers');
    v_max_wp := pg_slow_setting_num('max_worker_processes');
    v_per_gather := pg_slow_setting_num('max_parallel_workers_per_gather');

    SELECT count(*) INTO v_workers
    FROM pg_catalog.pg_stat_activity
    WHERE backend_type = 'parallel worker';

    RETURN QUERY
    SELECT * FROM (VALUES
        (
            'PARALLEL'::text,
            CASE WHEN COALESCE(v_per_gather,0) = 0 OR COALESCE(v_max_par,0) = 0
                 THEN 'PARALLEL_EXECUTION_DISABLED' END,
            'max_parallel_workers_per_gather'::text,
            pg_slow_setting_text('max_parallel_workers_per_gather'),
            format('max_parallel_workers=%s max_worker_processes=%s',
                   pg_slow_setting_text('max_parallel_workers'),
                   pg_slow_setting_text('max_worker_processes')),
            'configuration'::text,
            NULL::interval,
            'INFO'::text,
            'Parallel query workers appear disabled or zero-capped by configuration.',
            'OBSERVED',
            'Parallelism is not universally beneficial for OLTP. Do not auto-enable or raise workers without hardware/workload context.',
            'pg_slow_config_parallel'::text
        ),
        (
            'PARALLEL',
            CASE WHEN COALESCE(v_workers,0) > 0 THEN 'HIGH_PARALLEL_WORKER_ACTIVITY' END,
            'max_parallel_workers',
            pg_slow_setting_text('max_parallel_workers'),
            format('observed_parallel_workers=%s', v_workers),
            'instance_point_in_time',
            NULL,
            'INFO',
            'Parallel workers are currently observed in pg_stat_activity. Active backends are not measured CPU utilization.',
            'OBSERVED',
            'Point-in-time worker count ≠ saturation proof. Requested-vs-launched counters may be unavailable on this version.',
            'pg_slow_waits'
        ),
        (
            'PARALLEL',
            CASE WHEN COALESCE(v_max_par,0) > COALESCE(v_max_wp,0)
                 THEN 'PARALLEL_WORKER_CAPACITY_REVIEW' END,
            'max_parallel_workers',
            pg_slow_setting_text('max_parallel_workers'),
            format('max_parallel_workers=%s max_worker_processes=%s', v_max_par, v_max_wp),
            'configuration',
            NULL,
            'MEDIUM',
            'max_parallel_workers exceeds max_worker_processes; parallel capacity may be constrained by the broader worker limit (plus other background workers).',
            'OBSERVED',
            'Review worker budgets together. Observing workers at a limit is not alone proof of shortage.',
            'pg_slow_config_consistency'
        ),
        (
            'PARALLEL',
            'PARALLEL_MEMORY_EXPOSURE',
            'work_mem',
            pg_slow_setting_text('work_mem'),
            format('illustrative: work_mem × max_parallel_workers_per_gather=%s (NOT measured RSS)',
                   round(COALESCE(pg_slow_setting_num('work_mem'),0) * 1024.0 * GREATEST(COALESCE(v_per_gather,0),1))),
            'illustrative_scenario',
            NULL,
            'INFO',
            'Parallel workers may each require memory for eligible operations. Illustrative only.',
            'PARTIAL_EVIDENCE',
            'Combine with pg_slow_config_memory() assumptions; do not auto-tune.',
            'pg_slow_config_memory'
        ),
        (
            'PARALLEL',
            'PARALLEL_OBSERVATION_INCOMPLETE',
            NULL,
            NULL,
            'requested_vs_launched_worker_counters_not_used',
            'version_dependent',
            NULL,
            'INFO',
            'Detailed requested-versus-launched parallel counters are not uniformly available; diagnostics avoid inventing them.',
            'NOT_SUPPORTED',
            'Treat worker observations as partial without those counters.',
            'pg_slow_config_parallel'
        )
    ) AS v(category, signal, parameter_name, parameter_value, supporting_metric, metric_scope, observation_period, priority, evidence, completeness, investigations, related_function)
    WHERE signal IS NOT NULL
    ORDER BY CASE priority WHEN 'HIGH' THEN 0 WHEN 'MEDIUM' THEN 1 ELSE 2 END, signal
    LIMIT v_limit;
END;
$$;

COMMENT ON FUNCTION pg_slow_config_parallel(integer) IS
    'Parallel worker configuration observations; backends ≠ CPU utilization';

REVOKE ALL ON FUNCTION pg_slow_config_parallel(integer) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION pg_slow_config_parallel(integer) TO PUBLIC;

-- ---------------------------------------------------------------------------
-- Autovacuum configuration diagnostics
-- ---------------------------------------------------------------------------

CREATE FUNCTION pg_slow_config_autovacuum(
    result_limit integer DEFAULT 50
)
RETURNS TABLE (
    category text,
    signal text,
    parameter_name text,
    parameter_value text,
    supporting_metric text,
    metric_scope text,
    observation_period interval,
    priority text,
    evidence text,
    completeness text,
    investigations text,
    related_function text
)
LANGUAGE plpgsql
STABLE
SET search_path FROM CURRENT
AS $$
#variable_conflict use_column
DECLARE
    v_limit integer;
    v_av_on boolean;
    v_vac_cand bigint;
    v_stats_cand bigint;
    v_disabled bigint;
    v_workers bigint;
    v_horizon bigint;
    v_high_xid bigint;
BEGIN
    IF result_limit IS NULL OR result_limit < 1 THEN
        RAISE EXCEPTION 'pg_slow_config_autovacuum: result_limit must be >= 1';
    END IF;
    v_limit := result_limit;
    v_av_on := COALESCE(pg_slow_setting_bool('autovacuum'), true);

    SELECT count(*) INTO v_vac_cand
    FROM pg_slow_vacuum(NULL, 100000, false) v
    WHERE 'ESTIMATED_VACUUM_THRESHOLD_EXCEEDED' = ANY (v.signals)
       OR 'HIGH_DEAD_TUPLE_ESTIMATE' = ANY (v.signals);

    SELECT count(*) INTO v_stats_cand
    FROM pg_slow_statistics(NULL, 100000, false) s
    WHERE cardinality(s.signals) > 0;

    SELECT count(*) INTO v_disabled
    FROM pg_slow_vacuum(NULL, 100000, false) v
    WHERE 'AUTOVACUUM_DISABLED' = ANY (v.signals);

    SELECT count(*) INTO v_high_xid
    FROM pg_slow_vacuum(NULL, 100000, false) v
    WHERE 'HIGH_XID_AGE' = ANY (v.signals) OR 'HIGH_MULTIXACT_AGE' = ANY (v.signals);

    SELECT count(*) INTO v_workers
    FROM pg_catalog.pg_stat_activity
    WHERE backend_type LIKE 'autovacuum%';

    SELECT count(*) INTO v_horizon FROM pg_slow_vacuum_horizon(100000);

    RETURN QUERY
    SELECT * FROM (VALUES
        (
            'AUTOVACUUM'::text,
            CASE WHEN NOT v_av_on THEN 'AUTOVACUUM_DISABLED' END,
            'autovacuum'::text,
            pg_slow_setting_text('autovacuum'),
            format('table_level_disabled_candidates=%s', v_disabled),
            'configuration'::text,
            NULL::interval,
            'HIGH'::text,
            'Autovacuum is disabled globally. Anti-wraparound maintenance behavior still exists and must not be assumed absent.',
            'OBSERVED',
            'Do not leave autovacuum disabled without an explicit operational plan. Do not auto-change settings or run VACUUM from pg_slow.',
            'pg_slow_vacuum'::text
        ),
        (
            'AUTOVACUUM',
            CASE WHEN COALESCE(v_vac_cand,0) >= 3 THEN 'MAINTENANCE_BACKLOG_CANDIDATE' END,
            'autovacuum_max_workers',
            pg_slow_setting_text('autovacuum_max_workers'),
            format('vacuum_signal_tables=%s analyze_signal_tables=%s active_av_workers=%s',
                   v_vac_cand, v_stats_cand, v_workers),
            'current_database',
            NULL,
            'MEDIUM',
            'Multiple tables show estimated vacuum/analyze threshold signals. This is not proof of scheduler delay.',
            'PARTIAL_EVIDENCE',
            'Raising workers will not fix xmin retention from long transactions. Correlate with pg_slow_vacuum_horizon().',
            'pg_slow_vacuum'
        ),
        (
            'AUTOVACUUM',
            CASE WHEN COALESCE(v_high_xid,0) >= 1 THEN 'HIGH_XID_AGE' END,
            'autovacuum_freeze_max_age',
            pg_slow_setting_text('autovacuum_freeze_max_age'),
            format('high_xid_or_mxid_tables=%s', v_high_xid),
            'current_database',
            NULL,
            'HIGH',
            'Tables with high xid/multixact age signals observed via structural vacuum diagnostics.',
            'OBSERVED',
            'Investigate freeze age and retention; do not auto-VACUUM.',
            'pg_slow_vacuum'
        ),
        (
            'AUTOVACUUM',
            CASE WHEN COALESCE(v_horizon,0) >= 1 THEN 'VACUUM_HORIZON_RETENTION_CANDIDATE' END,
            NULL,
            NULL,
            format('vacuum_horizon_candidates=%s', v_horizon),
            'instance',
            NULL,
            'MEDIUM',
            'Old xmin/XID retention candidates observed. Worker count changes do not remove horizon holders.',
            'OBSERVED',
            'Inspect pg_slow_vacuum_horizon() before changing autovacuum worker settings.',
            'pg_slow_vacuum_horizon'
        ),
        (
            'AUTOVACUUM',
            CASE WHEN COALESCE(v_disabled,0) >= 1 THEN 'TABLE_LEVEL_AUTOVACUUM_OVERRIDE' END,
            'autovacuum',
            pg_slow_setting_text('autovacuum'),
            format('tables_with_autovacuum_disabled_signal=%s', v_disabled),
            'current_database',
            NULL,
            'INFO',
            'Table-level autovacuum disable/override signals present.',
            'OBSERVED',
            'Review reloptions intentionally; do not auto-enable.',
            'pg_slow_vacuum'
        ),
        (
            'AUTOVACUUM',
            'VACUUM_COST_CONFIGURATION_REVIEW',
            'autovacuum_vacuum_cost_delay',
            pg_slow_setting_text('autovacuum_vacuum_cost_delay'),
            format('cost_limit=%s naptime=%s workers=%s',
                   pg_slow_setting_text('autovacuum_vacuum_cost_limit'),
                   pg_slow_setting_text('autovacuum_naptime'),
                   pg_slow_setting_text('autovacuum_max_workers')),
            'configuration',
            NULL,
            'INFO',
            'Autovacuum cost throttling settings influence maintenance pace versus I/O impact.',
            'PARTIAL_EVIDENCE',
            'Do not auto-tune cost delay/limit without I/O and backlog context.',
            'pg_slow_config_autovacuum'
        ),
        (
            'AUTOVACUUM',
            CASE WHEN COALESCE(v_workers,0) >= COALESCE(pg_slow_setting_num('autovacuum_max_workers'),3)
                 THEN 'AUTOVACUUM_WORKER_CAPACITY_REVIEW' END,
            'autovacuum_max_workers',
            pg_slow_setting_text('autovacuum_max_workers'),
            format('active_autovacuum_backends=%s', v_workers),
            'instance_point_in_time',
            NULL,
            'INFO',
            'Observed autovacuum backends at/near configured worker limit. Not alone proof that more workers are required.',
            'PARTIAL_EVIDENCE',
            'Check backlog and horizon retention before changing worker counts.',
            'pg_slow_config_autovacuum'
        )
    ) AS v(category, signal, parameter_name, parameter_value, supporting_metric, metric_scope, observation_period, priority, evidence, completeness, investigations, related_function)
    WHERE signal IS NOT NULL
    ORDER BY CASE priority WHEN 'HIGH' THEN 0 WHEN 'MEDIUM' THEN 1 ELSE 2 END, signal
    LIMIT v_limit;
END;
$$;

COMMENT ON FUNCTION pg_slow_config_autovacuum(integer) IS
    'Autovacuum configuration observations correlated with structural vacuum/stats signals';

REVOKE ALL ON FUNCTION pg_slow_config_autovacuum(integer) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION pg_slow_config_autovacuum(integer) TO PUBLIC;

-- ---------------------------------------------------------------------------
-- I/O diagnostics (pg_stat_io when available)
-- ---------------------------------------------------------------------------

CREATE FUNCTION pg_slow_config_io(
    result_limit integer DEFAULT 50
)
RETURNS TABLE (
    category text,
    signal text,
    parameter_name text,
    parameter_value text,
    supporting_metric text,
    metric_scope text,
    observation_period interval,
    priority text,
    evidence text,
    completeness text,
    investigations text,
    related_function text
)
LANGUAGE plpgsql
STABLE
SET search_path FROM CURRENT
AS $$
#variable_conflict use_column
DECLARE
    v_limit integer;
    v_has_io boolean := false;
    v_reads numeric := 0;
    v_writes numeric := 0;
    v_read_time numeric := 0;
    v_write_time numeric := 0;
    v_temp_bytes bigint := 0;
    v_io_timing boolean;
    v_wal_timing boolean;
BEGIN
    IF result_limit IS NULL OR result_limit < 1 THEN
        RAISE EXCEPTION 'pg_slow_config_io: result_limit must be >= 1';
    END IF;
    v_limit := result_limit;
    v_io_timing := COALESCE(pg_slow_setting_bool('track_io_timing'), false);
    v_wal_timing := COALESCE(pg_slow_setting_bool('track_wal_io_timing'), false);

    BEGIN
        EXECUTE $q$
            SELECT COALESCE(sum(reads),0), COALESCE(sum(writes),0),
                   COALESCE(sum(read_time),0), COALESCE(sum(write_time),0)
            FROM pg_catalog.pg_stat_io
        $q$ INTO v_reads, v_writes, v_read_time, v_write_time;
        v_has_io := true;
    EXCEPTION WHEN undefined_table OR undefined_column THEN
        v_has_io := false;
        -- pg_stat_database has blks_read on all supported versions; blks_written does not.
        SELECT COALESCE(sum(blks_read),0), 0::numeric
        INTO v_reads, v_writes
        FROM pg_catalog.pg_stat_database;
        v_read_time := NULL;
        v_write_time := NULL;
    END;

    SELECT COALESCE(sum(temp_bytes),0) INTO v_temp_bytes
    FROM pg_catalog.pg_stat_database
    WHERE datname = current_database();

    RETURN QUERY
    SELECT * FROM (VALUES
        (
            'IO'::text,
            CASE WHEN NOT v_io_timing THEN 'IO_TIMING_UNAVAILABLE' END,
            'track_io_timing'::text,
            pg_slow_setting_text('track_io_timing'),
            'io_timing_disabled_or_unavailable',
            'configuration'::text,
            NULL::interval,
            'INFO'::text,
            'I/O timing instrumentation is not enabled. Disabled timing must not be reported as zero latency.',
            'OBSERVED',
            'Enabling track_io_timing has overhead; enable only with operational awareness. Do not auto-enable.',
            'pg_slow_config_observability'::text
        ),
        (
            'IO',
            CASE WHEN v_has_io AND v_io_timing AND (COALESCE(v_read_time,0) + COALESCE(v_write_time,0)) >= 1000
                 THEN 'HIGH_OBSERVED_IO_TIME' END,
            'track_io_timing',
            pg_slow_setting_text('track_io_timing'),
            format('read_time=%s write_time=%s reads=%s writes=%s', v_read_time, v_write_time, v_reads, v_writes),
            CASE WHEN v_has_io THEN 'pg_stat_io_cumulative' ELSE 'fallback_stats' END,
            NULL,
            'MEDIUM',
            'Cumulative I/O timing counters are elevated since stats reset. PostgreSQL reads are not guaranteed physical device reads.',
            CASE WHEN v_has_io THEN 'OBSERVED' ELSE 'PARTIAL_EVIDENCE' END,
            'Do not invent IOPS/bandwidth without elapsed intervals. Correlate with OS metrics outside pg_slow.',
            'pg_slow_config_io'
        ),
        (
            'IO',
            CASE WHEN COALESCE(v_temp_bytes,0) >= 10485760 THEN 'HIGH_TEMPORARY_IO_ACTIVITY' END,
            'temp_buffers',
            pg_slow_setting_text('temp_buffers'),
            format('temp_bytes=%s', v_temp_bytes),
            'current_database_cumulative',
            NULL,
            'MEDIUM',
            'Temporary byte activity observed. May relate to sorts/hashes/materialize and work_mem pressure.',
            'OBSERVED',
            'Review with pg_slow_config_memory(). Temp activity ≠ confirmed memory exhaustion.',
            'pg_slow_config_memory'
        ),
        (
            'IO',
            CASE WHEN NOT v_has_io THEN 'IO_OBSERVATION_INCOMPLETE' END,
            NULL,
            NULL,
            'pg_stat_io_unavailable_on_this_version',
            'version',
            NULL,
            'INFO',
            'pg_stat_io is not available; falling back to coarser database block counters. Semantics differ across versions.',
            'NOT_SUPPORTED',
            'Avoid mapping incompatible counters into invented IOPS fields.',
            'pg_slow_config_io'
        ),
        (
            'IO',
            'IO_CONFIGURATION_REQUIRES_REVIEW',
            'effective_io_concurrency',
            pg_slow_setting_text('effective_io_concurrency'),
            format('maintenance_io_concurrency=%s', pg_slow_setting_text('maintenance_io_concurrency')),
            'configuration',
            NULL,
            'INFO',
            'I/O concurrency planner/settings are configuration inputs, not measured device capability.',
            'PARTIAL_EVIDENCE',
            'Do not assume storage type from buffer stats alone.',
            'pg_slow_config_io'
        ),
        (
            'IO',
            CASE WHEN NOT v_wal_timing THEN 'ASYNC_IO_CONFIGURATION_REVIEW' END,
            'track_wal_io_timing',
            pg_slow_setting_text('track_wal_io_timing'),
            'wal_io_timing_flag',
            'configuration',
            NULL,
            'INFO',
            'WAL I/O timing instrumentation state noted for observability completeness. Version-specific async I/O settings are not auto-tuned.',
            'OBSERVED',
            'Do not auto-enable expensive instrumentation.',
            'pg_slow_config_observability'
        )
    ) AS v(category, signal, parameter_name, parameter_value, supporting_metric, metric_scope, observation_period, priority, evidence, completeness, investigations, related_function)
    WHERE signal IS NOT NULL
    ORDER BY CASE priority WHEN 'HIGH' THEN 0 WHEN 'MEDIUM' THEN 1 ELSE 2 END, signal
    LIMIT v_limit;
END;
$$;

COMMENT ON FUNCTION pg_slow_config_io(integer) IS
    'I/O configuration observations; pg_stat_io when available, otherwise incomplete/fallback';

REVOKE ALL ON FUNCTION pg_slow_config_io(integer) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION pg_slow_config_io(integer) TO PUBLIC;

-- ---------------------------------------------------------------------------
-- Observability / instrumentation
-- ---------------------------------------------------------------------------

CREATE FUNCTION pg_slow_config_observability(
    result_limit integer DEFAULT 50
)
RETURNS TABLE (
    category text,
    signal text,
    parameter_name text,
    parameter_value text,
    supporting_metric text,
    metric_scope text,
    observation_period interval,
    priority text,
    evidence text,
    completeness text,
    investigations text,
    related_function text
)
LANGUAGE plpgsql
STABLE
SET search_path FROM CURRENT
AS $$
#variable_conflict use_column
DECLARE
    v_limit integer;
    v_dealloc bigint;
    v_track text;
    v_plan_track text;
    v_max int;
    v_entries bigint;
BEGIN
    IF result_limit IS NULL OR result_limit < 1 THEN
        RAISE EXCEPTION 'pg_slow_config_observability: result_limit must be >= 1';
    END IF;
    v_limit := result_limit;
    v_track := pg_slow_setting_text('pg_stat_statements.track');
    v_plan_track := pg_slow_setting_text('pg_stat_statements.track_planning');
    v_max := COALESCE(pg_slow_setting_num('pg_stat_statements.max')::integer, 0);

    BEGIN
        SELECT dealloc INTO v_dealloc FROM pg_stat_statements_info;
    EXCEPTION WHEN undefined_table THEN
        v_dealloc := NULL;
    END;

    SELECT count(*) INTO v_entries FROM pg_stat_statements;

    RETURN QUERY
    SELECT * FROM (VALUES
        (
            'OBSERVABILITY'::text,
            CASE WHEN COALESCE(pg_slow_setting_bool('track_activities'), true) IS FALSE
                 THEN 'QUERY_TRACKING_UNAVAILABLE' END,
            'track_activities'::text,
            pg_slow_setting_text('track_activities'),
            'activity_tracking',
            'configuration'::text,
            NULL::interval,
            'MEDIUM'::text,
            'track_activities is disabled; session activity visibility is limited.',
            'OBSERVED',
            'Disabling tracking reduces observability. Do not auto-enable logging of all statements.',
            'pg_slow_config_observability'::text
        ),
        (
            'OBSERVABILITY',
            CASE WHEN v_plan_track IS NOT NULL AND lower(v_plan_track) IN ('off','false','0')
                 THEN 'PLANNING_STATISTICS_UNAVAILABLE' END,
            'pg_stat_statements.track_planning',
            v_plan_track,
            'planning_stats_disabled',
            'configuration',
            NULL,
            'INFO',
            'Planning time statistics may be unavailable. This is not automatically a production incident.',
            'OBSERVED',
            'Enabling planning tracking has overhead; enable deliberately.',
            'pg_slow_config_planner'
        ),
        (
            'OBSERVABILITY',
            CASE WHEN NOT COALESCE(pg_slow_setting_bool('track_io_timing'), false)
                 THEN 'IO_TIMING_UNAVAILABLE' END,
            'track_io_timing',
            pg_slow_setting_text('track_io_timing'),
            'io_timing',
            'configuration',
            NULL,
            'INFO',
            'I/O timing not enabled; missing timing ≠ zero latency.',
            'OBSERVED',
            'Discuss overhead before enabling.',
            'pg_slow_config_io'
        ),
        (
            'OBSERVABILITY',
            CASE WHEN NOT COALESCE(pg_slow_setting_bool('track_wal_io_timing'), false)
                 THEN 'WAL_TIMING_UNAVAILABLE' END,
            'track_wal_io_timing',
            pg_slow_setting_text('track_wal_io_timing'),
            'wal_timing',
            'configuration',
            NULL,
            'INFO',
            'WAL I/O timing not enabled on this instance (or not visible).',
            'OBSERVED',
            'Optional instrumentation only.',
            'pg_slow_config_wal'
        ),
        (
            'OBSERVABILITY',
            CASE WHEN COALESCE(v_dealloc,0) > 0 THEN 'STATEMENT_EVICTION_OBSERVED' END,
            'pg_stat_statements.max',
            pg_slow_setting_text('pg_stat_statements.max'),
            format('dealloc=%s tracked_entries=%s', v_dealloc, v_entries),
            'instance',
            NULL,
            'INFO',
            'pg_stat_statements eviction (dealloc) has been observed. Continuity of statement history may be incomplete.',
            CASE WHEN v_dealloc IS NULL THEN 'NOT_VISIBLE' ELSE 'OBSERVED' END,
            'Reuse snapshot continuity statuses when comparing intervals.',
            'pg_slow_delta'
        ),
        (
            'OBSERVABILITY',
            CASE WHEN COALESCE(pg_slow_setting_num('track_activity_query_size'),0) > 0
                  AND pg_slow_setting_num('track_activity_query_size') < 2048
                 THEN 'QUERY_TEXT_TRUNCATION_POSSIBLE' END,
            'track_activity_query_size',
            pg_slow_setting_text('track_activity_query_size'),
            'small_query_size_budget',
            'configuration',
            NULL,
            'INFO',
            'Activity query text size budget is relatively small; truncation is possible.',
            'PARTIAL_EVIDENCE',
            'Not a security bypass; visibility still follows role privileges.',
            'pg_slow_config_observability'
        ),
        (
            'OBSERVABILITY',
            CASE WHEN position('pg_stat_statements' in COALESCE(pg_slow_setting_text('shared_preload_libraries'),'')) = 0
                 THEN 'OBSERVABILITY_CONFIGURATION_REVIEW' END,
            'shared_preload_libraries',
            CASE WHEN pg_slow_config_param_allowed('shared_preload_libraries')
                 THEN pg_slow_setting_text('shared_preload_libraries') END,
            'pg_stat_statements_preload',
            'configuration',
            NULL,
            'MEDIUM',
            'pg_stat_statements does not appear in shared_preload_libraries from visible settings (or not visible). Extension usefulness may be limited.',
            CASE WHEN pg_slow_setting_text('shared_preload_libraries') IS NULL THEN 'NOT_VISIBLE' ELSE 'OBSERVED' END,
            'Requires restart to change preload libraries; pg_slow never restarts the server.',
            'pg_slow_config_observability'
        ),
        (
            'OBSERVABILITY',
            'STATISTICS_VISIBILITY_RESTRICTED',
            NULL,
            NULL,
            'diagnostics_respect_native_privileges',
            'security_model',
            NULL,
            'INFO',
            'pg_slow does not grant pg_monitor/pg_read_all_stats/pg_read_all_settings. Missing rows may be permission-limited.',
            'OBSERVED',
            'Grant monitoring roles explicitly when appropriate.',
            'pg_slow_config_observability'
        )
    ) AS v(category, signal, parameter_name, parameter_value, supporting_metric, metric_scope, observation_period, priority, evidence, completeness, investigations, related_function)
    WHERE signal IS NOT NULL
    ORDER BY CASE priority WHEN 'HIGH' THEN 0 WHEN 'MEDIUM' THEN 1 ELSE 2 END, signal
    LIMIT v_limit;
END;
$$;

COMMENT ON FUNCTION pg_slow_config_observability(integer) IS
    'Explains what pg_slow can observe given instrumentation and privileges';

REVOKE ALL ON FUNCTION pg_slow_config_observability(integer) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION pg_slow_config_observability(integer) TO PUBLIC;

-- ---------------------------------------------------------------------------
-- Configuration consistency
-- ---------------------------------------------------------------------------

CREATE FUNCTION pg_slow_config_consistency(
    result_limit integer DEFAULT 50
)
RETURNS TABLE (
    category text,
    signal text,
    parameter_name text,
    parameter_value text,
    supporting_metric text,
    metric_scope text,
    observation_period interval,
    priority text,
    evidence text,
    completeness text,
    investigations text,
    related_function text
)
LANGUAGE plpgsql
STABLE
SET search_path FROM CURRENT
AS $$
#variable_conflict use_column
DECLARE
    v_limit integer;
    v_pending bigint;
    v_changed bigint;
BEGIN
    IF result_limit IS NULL OR result_limit < 1 THEN
        RAISE EXCEPTION 'pg_slow_config_consistency: result_limit must be >= 1';
    END IF;
    v_limit := result_limit;

    SELECT count(*) INTO v_pending
    FROM pg_slow_config(NULL, NULL, NULL, true, 100000);

    SELECT count(*) INTO v_changed
    FROM pg_slow_config(NULL, NULL, true, false, 100000);

    RETURN QUERY
    SELECT * FROM (VALUES
        (
            'CONSISTENCY'::text,
            CASE WHEN COALESCE(pg_slow_setting_num('max_parallel_workers'),0)
                      > COALESCE(pg_slow_setting_num('max_worker_processes'),0)
                 THEN 'CONCURRENCY_CONFIGURATION_REVIEW' END,
            'max_parallel_workers'::text,
            pg_slow_setting_text('max_parallel_workers'),
            format('max_worker_processes=%s', pg_slow_setting_text('max_worker_processes')),
            'configuration'::text,
            NULL::interval,
            'MEDIUM'::text,
            'Parallel worker limit exceeds max_worker_processes.',
            'OBSERVED',
            'Align worker budgets; other background workers also consume slots.',
            'pg_slow_config_parallel'::text
        ),
        (
            'CONSISTENCY',
            CASE WHEN COALESCE(v_pending,0) >= 1 THEN 'PENDING_RESTART' END,
            NULL,
            NULL,
            format('pending_restart_settings=%s', v_pending),
            'configuration',
            NULL,
            'MEDIUM',
            'One or more allowlisted settings are pending restart to take effect.',
            'OBSERVED',
            'pg_slow never reloads or restarts PostgreSQL. Schedule operational restart if intended.',
            'pg_slow_config'
        ),
        (
            'CONSISTENCY',
            CASE WHEN COALESCE(v_changed,0) >= 1 THEN 'EFFECTIVE_SETTING_DIFFERS_FROM_DEFAULT' END,
            NULL,
            NULL,
            format('allowlisted_changed_from_boot=%s', v_changed),
            'configuration',
            NULL,
            'INFO',
            'Non-default allowlisted settings exist. Non-default is not misconfiguration.',
            'OBSERVED',
            'Review intentional tuning; do not flag all differences as problems.',
            'pg_slow_config'
        ),
        (
            'CONSISTENCY',
            CASE WHEN NOT COALESCE(pg_slow_setting_bool('track_io_timing'), false)
                 THEN 'INSTRUMENTATION_LIMITATION' END,
            'track_io_timing',
            pg_slow_setting_text('track_io_timing'),
            'related_to_io_diagnostics',
            'configuration',
            NULL,
            'INFO',
            'Missing optional instrumentation limits I/O latency evidence.',
            'OBSERVED',
            'See pg_slow_config_observability().',
            'pg_slow_config_observability'
        ),
        (
            'CONSISTENCY',
            'CONFIGURATION_RELATIONSHIP_REVIEW',
            'max_connections',
            pg_slow_setting_text('max_connections'),
            format('superuser_reserved=%s reserved=%s work_mem=%s maintenance_work_mem=%s',
                   pg_slow_setting_text('superuser_reserved_connections'),
                   COALESCE(pg_slow_setting_text('reserved_connections'),'n/a'),
                   pg_slow_setting_text('work_mem'),
                   pg_slow_setting_text('maintenance_work_mem')),
            'configuration',
            NULL,
            'INFO',
            'Connection capacity and per-operation memory settings interact under concurrency (illustrative, not measured RSS).',
            'PARTIAL_EVIDENCE',
            'Use memory/connection reports for evidence; do not multiply max_connections×work_mem as exact usage.',
            'pg_slow_config_memory'
        )
    ) AS v(category, signal, parameter_name, parameter_value, supporting_metric, metric_scope, observation_period, priority, evidence, completeness, investigations, related_function)
    WHERE signal IS NOT NULL
    ORDER BY CASE priority WHEN 'HIGH' THEN 0 WHEN 'MEDIUM' THEN 1 ELSE 2 END, signal
    LIMIT v_limit;
END;
$$;

COMMENT ON FUNCTION pg_slow_config_consistency(integer) IS
    'Cross-setting relationship observations; non-default ≠ misconfiguration';

REVOKE ALL ON FUNCTION pg_slow_config_consistency(integer) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION pg_slow_config_consistency(integer) TO PUBLIC;

-- ---------------------------------------------------------------------------
-- Unified configuration report
-- ---------------------------------------------------------------------------

CREATE FUNCTION pg_slow_config_report(
    category_filter text DEFAULT NULL,
    min_priority text DEFAULT 'INFO',
    result_limit integer DEFAULT 100
)
RETURNS TABLE (
    category text,
    signal text,
    priority text,
    parameter_name text,
    parameter_value text,
    supporting_metric text,
    evidence text,
    metric_scope text,
    completeness text,
    investigations text,
    related_function text
)
LANGUAGE plpgsql
STABLE
SET search_path FROM CURRENT
AS $$
#variable_conflict use_column
DECLARE
    v_limit integer;
    v_min text;
BEGIN
    IF result_limit IS NULL OR result_limit < 1 THEN
        RAISE EXCEPTION 'pg_slow_config_report: result_limit must be >= 1';
    END IF;
    v_min := upper(COALESCE(NULLIF(btrim(min_priority), ''), 'INFO'));
    IF v_min NOT IN ('HIGH', 'MEDIUM', 'INFO') THEN
        RAISE EXCEPTION 'pg_slow_config_report: min_priority must be HIGH, MEDIUM, or INFO';
    END IF;
    v_limit := result_limit;

    RETURN QUERY
    WITH
    all_rows AS (
        SELECT m.category, m.signal, m.priority, m.parameter_name, m.parameter_value,
               m.supporting_metric, m.evidence, m.metric_scope, m.completeness,
               m.investigations, m.related_function
        FROM pg_slow_config_memory(NULL, NULL, 'UNKNOWN', 100) AS m
        UNION ALL
        SELECT w.category, w.signal, w.priority, w.parameter_name, w.parameter_value,
               w.supporting_metric, w.evidence, w.metric_scope, w.completeness,
               w.investigations, w.related_function
        FROM pg_slow_config_wal(100) AS w
        UNION ALL
        SELECT c.category, c.signal, c.priority, c.parameter_name, c.parameter_value,
               c.supporting_metric, c.evidence, c.metric_scope, c.completeness,
               c.investigations, c.related_function
        FROM pg_slow_config_checkpoints(100) AS c
        UNION ALL
        SELECT x.category, x.signal, x.priority, x.parameter_name, x.parameter_value,
               x.supporting_metric, x.evidence, x.metric_scope, x.completeness,
               x.investigations, x.related_function
        FROM pg_slow_config_connections(100) AS x
        UNION ALL
        SELECT p.category, p.signal, p.priority, p.parameter_name, p.parameter_value,
               p.supporting_metric, p.evidence, p.metric_scope, p.completeness,
               p.investigations, p.related_function
        FROM pg_slow_config_planner(100) AS p
        UNION ALL
        SELECT par.category, par.signal, par.priority, par.parameter_name, par.parameter_value,
               par.supporting_metric, par.evidence, par.metric_scope, par.completeness,
               par.investigations, par.related_function
        FROM pg_slow_config_parallel(100) AS par
        UNION ALL
        SELECT a.category, a.signal, a.priority, a.parameter_name, a.parameter_value,
               a.supporting_metric, a.evidence, a.metric_scope, a.completeness,
               a.investigations, a.related_function
        FROM pg_slow_config_autovacuum(100) AS a
        UNION ALL
        SELECT i.category, i.signal, i.priority, i.parameter_name, i.parameter_value,
               i.supporting_metric, i.evidence, i.metric_scope, i.completeness,
               i.investigations, i.related_function
        FROM pg_slow_config_io(100) AS i
        UNION ALL
        SELECT o.category, o.signal, o.priority, o.parameter_name, o.parameter_value,
               o.supporting_metric, o.evidence, o.metric_scope, o.completeness,
               o.investigations, o.related_function
        FROM pg_slow_config_observability(100) AS o
        UNION ALL
        SELECT k.category, k.signal, k.priority, k.parameter_name, k.parameter_value,
               k.supporting_metric, k.evidence, k.metric_scope, k.completeness,
               k.investigations, k.related_function
        FROM pg_slow_config_consistency(100) AS k
    ),
    ranked AS (
        SELECT DISTINCT ON (r.category, r.signal)
            r.*
        FROM all_rows AS r
        WHERE (category_filter IS NULL OR r.category ILIKE category_filter)
          AND (
                (v_min = 'INFO')
             OR (v_min = 'MEDIUM' AND r.priority IN ('HIGH','MEDIUM'))
             OR (v_min = 'HIGH' AND r.priority = 'HIGH')
          )
        ORDER BY r.category, r.signal,
                 CASE r.priority WHEN 'HIGH' THEN 0 WHEN 'MEDIUM' THEN 1 ELSE 2 END
    )
    SELECT
        r.category,
        r.signal,
        r.priority,
        r.parameter_name,
        r.parameter_value,
        r.supporting_metric,
        r.evidence,
        r.metric_scope,
        r.completeness,
        r.investigations,
        r.related_function
    FROM ranked AS r
    ORDER BY
        CASE r.priority WHEN 'HIGH' THEN 0 WHEN 'MEDIUM' THEN 1 ELSE 2 END,
        r.category,
        r.signal
    LIMIT v_limit;
END;
$$;

COMMENT ON FUNCTION pg_slow_config_report(text, text, integer) IS
    'Prioritized configuration investigation report; not a health score or auto-tuner';

REVOKE ALL ON FUNCTION pg_slow_config_report(text, text, integer) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION pg_slow_config_report(text, text, integer) TO PUBLIC;

-- ---------------------------------------------------------------------------
-- Configuration summary
-- ---------------------------------------------------------------------------

CREATE FUNCTION pg_slow_config_summary()
RETURNS TABLE (
    postgres_version text,
    observed_at timestamptz,
    inspected_parameters bigint,
    high_findings bigint,
    medium_findings bigint,
    info_findings bigint,
    incomplete_observations bigint,
    pending_restart_settings bigint,
    io_timing_enabled boolean,
    wal_timing_enabled boolean,
    hardware_context_available boolean,
    database_name name,
    overall_status text
)
LANGUAGE plpgsql
STABLE
SET search_path FROM CURRENT
AS $$
#variable_conflict use_column
BEGIN
    RETURN QUERY
    WITH
    params AS (
        SELECT count(*)::bigint AS n FROM pg_slow_config(NULL, NULL, NULL, false, 100000)
    ),
    pending AS (
        SELECT count(*)::bigint AS n FROM pg_slow_config(NULL, NULL, NULL, true, 100000)
    ),
    rep AS (
        SELECT * FROM pg_slow_config_report(NULL, 'INFO', 1000)
    )
    SELECT
        current_setting('server_version'),
        pg_catalog.now(),
        (SELECT n FROM params),
        (SELECT count(*) FROM rep r WHERE r.priority = 'HIGH'),
        (SELECT count(*) FROM rep r WHERE r.priority = 'MEDIUM'),
        (SELECT count(*) FROM rep r WHERE r.priority = 'INFO'),
        (SELECT count(*) FROM rep r WHERE r.completeness IN ('INSUFFICIENT_EVIDENCE','PARTIAL_EVIDENCE','NOT_SUPPORTED','NOT_VISIBLE')),
        (SELECT n FROM pending),
        COALESCE(pg_slow_setting_bool('track_io_timing'), false),
        COALESCE(pg_slow_setting_bool('track_wal_io_timing'), false),
        false,
        pg_catalog.current_database(),
        CASE
            WHEN EXISTS (SELECT 1 FROM rep r WHERE r.priority = 'HIGH') THEN 'HIGH_PRIORITY_SIGNALS_OBSERVED'
            WHEN EXISTS (SELECT 1 FROM rep r WHERE r.priority = 'MEDIUM') THEN 'MEDIUM_PRIORITY_SIGNALS_OBSERVED'
            WHEN EXISTS (SELECT 1 FROM rep r) THEN 'NO_SIGNIFICANT_SIGNAL_OBSERVED'
            ELSE 'NO_SIGNIFICANT_SIGNAL_OBSERVED'
        END;
END;
$$;

COMMENT ON FUNCTION pg_slow_config_summary() IS
    'Compact configuration observation summary; never claims configuration is optimal';

REVOKE ALL ON FUNCTION pg_slow_config_summary() FROM PUBLIC;
GRANT EXECUTE ON FUNCTION pg_slow_config_summary() TO PUBLIC;
