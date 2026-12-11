/* pg_slow--0.6.0--0.7.0.sql
 *
 * Upgrade from 0.6.0 to 0.7.0: add unified investigation engine.
 * Existing tables and APIs are preserved unchanged.
 */
/* pg_slow 0.7.0 additions — unified investigation engine
 *
 * Read-only SECURITY INVOKER investigation pipeline over existing diagnostics.
 * Collects mode-scoped evidence once where practical, correlates with entity and
 * temporal safety, deduplicates principal findings, and guides next steps.
 * No new persistent tables. No remediation. No automatic EXPLAIN/ALTER/VACUUM.
 */

-- ---------------------------------------------------------------------------
-- Helpers
-- ---------------------------------------------------------------------------

CREATE FUNCTION pg_slow_priority_rank(priority text)
RETURNS integer
LANGUAGE sql
IMMUTABLE
PARALLEL SAFE
SET search_path FROM CURRENT
AS $$
    SELECT CASE upper(COALESCE(priority, 'INFO'))
        WHEN 'CRITICAL' THEN 0
        WHEN 'HIGH' THEN 1
        WHEN 'MEDIUM' THEN 2
        ELSE 3
    END;
$$;

COMMENT ON FUNCTION pg_slow_priority_rank(text) IS
    'Deterministic investigation priority ordering (CRITICAL < HIGH < MEDIUM < INFO)';

REVOKE ALL ON FUNCTION pg_slow_priority_rank(text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION pg_slow_priority_rank(text) TO PUBLIC;

CREATE FUNCTION pg_slow_normalize_investigation_mode(mode text)
RETURNS text
LANGUAGE plpgsql
IMMUTABLE
SET search_path FROM CURRENT
AS $$
DECLARE
    v text;
BEGIN
    v := lower(COALESCE(NULLIF(btrim(mode), ''), 'incident'));
    IF v NOT IN ('incident', 'workload', 'maintenance', 'configuration', 'full') THEN
        RAISE EXCEPTION
            'pg_slow_investigate: unsupported mode "%" (supported: incident, workload, maintenance, configuration, full)',
            mode;
    END IF;
    RETURN v;
END;
$$;

COMMENT ON FUNCTION pg_slow_normalize_investigation_mode(text) IS
    'Validate and normalize investigation mode; default incident is the lightweight path';

REVOKE ALL ON FUNCTION pg_slow_normalize_investigation_mode(text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION pg_slow_normalize_investigation_mode(text) TO PUBLIC;

CREATE FUNCTION pg_slow_normalize_min_priority(min_priority text)
RETURNS text
LANGUAGE plpgsql
IMMUTABLE
SET search_path FROM CURRENT
AS $$
DECLARE
    v text;
BEGIN
    v := upper(COALESCE(NULLIF(btrim(min_priority), ''), 'INFO'));
    IF v NOT IN ('CRITICAL', 'HIGH', 'MEDIUM', 'INFO') THEN
        RAISE EXCEPTION
            'pg_slow_investigate: min_priority must be CRITICAL, HIGH, MEDIUM, or INFO';
    END IF;
    RETURN v;
END;
$$;

REVOKE ALL ON FUNCTION pg_slow_normalize_min_priority(text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION pg_slow_normalize_min_priority(text) TO PUBLIC;

CREATE FUNCTION pg_slow_priority_passes(priority text, min_priority text)
RETURNS boolean
LANGUAGE sql
IMMUTABLE
PARALLEL SAFE
SET search_path FROM CURRENT
AS $$
    SELECT pg_slow_priority_rank(priority) <= pg_slow_priority_rank(min_priority);
$$;

REVOKE ALL ON FUNCTION pg_slow_priority_passes(text, text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION pg_slow_priority_passes(text, text) TO PUBLIC;

-- ---------------------------------------------------------------------------
-- Main investigation API
-- ---------------------------------------------------------------------------

CREATE FUNCTION pg_slow_investigate(
    mode text DEFAULT 'incident',
    scope text DEFAULT 'current_database',
    min_priority text DEFAULT 'INFO',
    result_limit integer DEFAULT 50,
    baseline_start text DEFAULT NULL,
    baseline_end text DEFAULT NULL,
    current_start text DEFAULT NULL,
    current_end text DEFAULT NULL,
    include_query_text boolean DEFAULT false
)
RETURNS TABLE (
    finding_id text,
    finding_category text,
    investigation_priority text,
    title text,
    observation_status text,
    entity_type text,
    entity_id text,
    supporting_evidence text,
    related_observations text[],
    evidence_relationships text[],
    possible_explanation text,
    investigation_steps text,
    diagnostic_functions text[],
    known_limitations text,
    observed_at timestamptz,
    observation_start timestamptz,
    observation_end timestamptz,
    impact_metric_name text,
    impact_metric_value double precision,
    impact_metric_unit text,
    investigation_mode text,
    analysis_scope text,
    truncated boolean
)
LANGUAGE plpgsql
STABLE
SET search_path FROM CURRENT
AS $$
#variable_conflict use_column
DECLARE
    v_mode text;
    v_scope text;
    v_min text;
    v_limit integer;
    v_now timestamptz := pg_catalog.now();
    v_want_incident boolean;
    v_want_workload boolean;
    v_want_maint boolean;
    v_want_config boolean;
    v_has_hist boolean;
    v_hist_error text := NULL;
    v_mod_limit integer;
    v_suppressed integer := 0;
    v_trunc boolean := false;
    v_pss_ok boolean := true;
    v_stmt_count bigint := 0;
    v_clients bigint := 0;
    v_blocked bigint := 0;
    v_idle_xact bigint := 0;
    v_max_conn double precision;
    v_util numeric;
    v_temp_bytes bigint := 0;
    v_temp_files bigint := 0;
    v_io_timing boolean;
BEGIN
    v_mode := pg_slow_normalize_investigation_mode(mode);
    IF scope IS NULL THEN
        RAISE EXCEPTION 'pg_slow_investigate: scope must not be NULL';
    END IF;
    v_scope := lower(btrim(scope));
    IF v_scope NOT IN ('current_database', 'all_databases') THEN
        RAISE EXCEPTION
            'pg_slow_investigate: unsupported scope "%" (supported: current_database, all_databases)',
            scope;
    END IF;
    v_min := pg_slow_normalize_min_priority(min_priority);
    IF result_limit IS NULL OR result_limit < 1 THEN
        RAISE EXCEPTION 'pg_slow_investigate: result_limit must be >= 1';
    END IF;
    v_limit := result_limit;
    v_mod_limit := CASE WHEN v_mode = 'full' THEN 25 ELSE 40 END;

    v_want_incident := v_mode IN ('incident', 'full');
    v_want_workload := v_mode IN ('workload', 'full');
    v_want_maint := v_mode IN ('maintenance', 'full');
    v_want_config := v_mode IN ('configuration', 'full');

    v_has_hist := baseline_start IS NOT NULL
              OR baseline_end IS NOT NULL
              OR current_start IS NOT NULL
              OR current_end IS NOT NULL;

    IF v_has_hist THEN
        IF baseline_start IS NULL OR baseline_end IS NULL
           OR current_start IS NULL OR current_end IS NULL THEN
            RAISE EXCEPTION
                'pg_slow_investigate: historical mode requires baseline_start, baseline_end, current_start, and current_end';
        END IF;
        IF NOT v_want_workload THEN
            RAISE EXCEPTION
                'pg_slow_investigate: historical snapshot intervals apply only to workload or full modes';
        END IF;
    END IF;

    v_io_timing := COALESCE(pg_slow_setting_bool('track_io_timing'), false);
    v_max_conn := pg_slow_setting_num('max_connections');

    BEGIN
        SELECT count(*) INTO v_stmt_count FROM pg_stat_statements;
    EXCEPTION WHEN undefined_table OR insufficient_privilege THEN
        v_pss_ok := false;
        v_stmt_count := 0;
    END;

    SELECT
        count(*) FILTER (WHERE backend_type = 'client backend'),
        count(*) FILTER (WHERE backend_type = 'client backend' AND state LIKE 'idle in transaction%')
    INTO v_clients, v_idle_xact
    FROM pg_catalog.pg_stat_activity
    WHERE pid IS DISTINCT FROM pg_catalog.pg_backend_pid()
      AND (v_scope = 'all_databases' OR datname IS NULL OR datname = pg_catalog.current_database());

    v_util := CASE WHEN COALESCE(v_max_conn, 0) > 0
                   THEN round((v_clients::numeric * 100.0) / v_max_conn::numeric, 1)
                   ELSE NULL END;

    SELECT COALESCE(sum(temp_bytes), 0), COALESCE(sum(temp_files), 0)
    INTO v_temp_bytes, v_temp_files
    FROM pg_catalog.pg_stat_database
    WHERE datname = pg_catalog.current_database();

    RETURN QUERY
    WITH
    -- Single materialization of root blockers / chain depths for incident/full
    roots AS MATERIALIZED (
        SELECT r.*
        FROM pg_slow_root_blockers(v_scope) AS r
        WHERE v_want_incident
        LIMIT v_mod_limit
    ),
    tree_depths AS MATERIALIZED (
        SELECT t.root_blocking_pid, max(t.chain_depth) AS max_depth
        FROM pg_slow_blocking_tree(v_scope, 16) AS t
        WHERE v_want_incident
          AND EXISTS (SELECT 1 FROM roots r WHERE r.blocking_pid = t.root_blocking_pid)
        GROUP BY t.root_blocking_pid
    ),
    blocker_raw AS (
        SELECT
            format('ROOT_BLOCKER:%s', r.blocking_pid) AS finding_id,
            'CONTENTION'::text AS finding_category,
            CASE
                WHEN r.transitive_blocked_sessions >= 10 THEN 'CRITICAL'
                WHEN r.transitive_blocked_sessions >= 3 THEN 'HIGH'
                ELSE 'MEDIUM'
            END AS investigation_priority,
            CASE
                WHEN COALESCE(r.state, '') LIKE 'idle in transaction%'
                    THEN 'Idle transaction blocking workload'
                WHEN COALESCE(r.xact_age, interval '0') >= interval '5 minutes'
                    THEN 'Long-running transaction blocking workload'
                WHEN COALESCE(td.max_depth, 0) >= 2
                    THEN 'Multi-level blocking chain observed'
                ELSE 'Root blocker observed'
            END AS title,
            'DIRECTLY_OBSERVED'::text AS observation_status,
            CASE WHEN r.blocking_pid = 0 THEN 'PREPARED_TRANSACTION' ELSE 'SESSION' END AS entity_type,
            CASE
                WHEN r.blocking_pid = 0 THEN 'prepared_xact'
                ELSE format('pid=%s;backend_start=%s', r.blocking_pid,
                     (SELECT a.backend_start::text FROM pg_catalog.pg_stat_activity a WHERE a.pid = r.blocking_pid))
            END AS entity_id,
            format(
                'root_pid=%s state=%s xact_age=%s direct_blocked=%s transitive_blocked=%s longest_downstream_wait=%s signals=%s idle_in_xact_timeout=%s',
                r.blocking_pid, r.state, r.xact_age, r.direct_blocked_sessions,
                r.transitive_blocked_sessions, r.longest_downstream_lock_wait,
                array_to_string(r.signals, ','),
                COALESCE(pg_slow_setting_text('idle_in_transaction_session_timeout'), 'n/a')
            ) AS supporting_evidence,
            ARRAY[
                format('direct_blocked_sessions=%s', r.direct_blocked_sessions),
                format('transitive_blocked_sessions=%s', r.transitive_blocked_sessions),
                CASE WHEN 'IDLE_TRANSACTION_BLOCKER' = ANY (r.signals)
                     THEN 'idle_in_transaction_observed' END,
                CASE WHEN COALESCE(r.xact_age, interval '0') >= interval '5 minutes'
                     THEN 'long_running_transaction_observed' END
            ]::text[] AS related_observations,
            ARRAY['DIRECTLY_RELATED', 'SAME_ENTITY']::text[] AS evidence_relationships,
            CASE
                WHEN COALESCE(r.state, '') LIKE 'idle in transaction%'
                    THEN 'An idle-in-transaction session is directly observed as a root blocker. Application transaction lifecycle is not proven by this observation alone.'
                ELSE 'A root blocking session is directly observed via pg_blocking_pids relationships. Application root cause is not automatically known.'
            END AS possible_explanation,
            format(
                '1. Inspect the blocker with SELECT * FROM pg_slow_root_blockers(%L); 2. Review transaction age/state via SELECT * FROM pg_slow_transactions(); 3. Inspect chain via SELECT * FROM pg_slow_blocking_tree(%L); 4. Review timeout configuration after confirming operational requirements. Do not auto-terminate.',
                v_scope, v_scope
            ) AS investigation_steps,
            ARRAY['pg_slow_root_blockers','pg_slow_blocking_tree','pg_slow_transactions','pg_slow_blocking']::text[] AS diagnostic_functions,
            'Timeout settings inspected here are the current effective values for the investigator session/database and may differ for the blocker. Blocking graphs are point-in-time and not historically correlated with cumulative query stats.' AS known_limitations,
            v_now AS observed_at,
            NULL::timestamptz AS observation_start,
            NULL::timestamptz AS observation_end,
            'transitive_blocked_sessions'::text AS impact_metric_name,
            r.transitive_blocked_sessions::double precision AS impact_metric_value,
            'sessions'::text AS impact_metric_unit,
            CASE
                WHEN COALESCE(r.state, '') LIKE 'idle in transaction%' THEN 'IDLE_TRANSACTION_BLOCKING_WORKLOAD'
                WHEN COALESCE(r.xact_age, interval '0') >= interval '5 minutes' THEN 'LONG_RUNNING_TRANSACTION_BLOCKING_WORKLOAD'
                WHEN COALESCE(td.max_depth, 0) >= 2 THEN 'MULTI_LEVEL_BLOCKING_CHAIN'
                ELSE 'ROOT_BLOCKER_OBSERVED'
            END AS finding_kind
        FROM roots AS r
        LEFT JOIN tree_depths AS td ON td.root_blocking_pid = r.blocking_pid
    ),
    -- Count blocked for connection pressure correlation (reuse roots)
    blocked_count AS (
        SELECT COALESCE(sum(r.transitive_blocked_sessions), 0)::bigint AS n
        FROM roots AS r
    ),
    xact_findings AS (
        SELECT
            format('LONG_XACT:%s:%s', t.pid, COALESCE(t.xact_start::text, 'unknown')) AS finding_id,
            'TRANSACTION'::text AS finding_category,
            CASE WHEN t.xact_age >= interval '30 minutes' THEN 'HIGH' ELSE 'MEDIUM' END AS investigation_priority,
            CASE WHEN t.state LIKE 'idle in transaction%'
                 THEN 'Idle transaction observed'
                 ELSE 'Long-running transaction observed' END AS title,
            'DIRECTLY_OBSERVED'::text AS observation_status,
            'TRANSACTION'::text AS entity_type,
            format('pid=%s;xact_start=%s', t.pid, t.xact_start) AS entity_id,
            format('pid=%s state=%s xact_age=%s datname=%s signals=%s',
                   t.pid, t.state, t.xact_age, t.datname, array_to_string(t.signals, ',')) AS supporting_evidence,
            ARRAY[format('xact_age=%s', t.xact_age)]::text[] AS related_observations,
            ARRAY['SAME_ENTITY']::text[] AS evidence_relationships,
            'A long-lived transaction is observed. This does not by itself prove vacuum failure for a specific table.' AS possible_explanation,
            'Inspect with SELECT * FROM pg_slow_transactions(); correlate vacuum horizon separately via pg_slow_vacuum_horizon().' AS investigation_steps,
            ARRAY['pg_slow_transactions','pg_slow_vacuum_horizon']::text[] AS diagnostic_functions,
            'Do not correlate this transaction to a specific table cleanup failure without additional evidence. PIDs can be reused across observation periods.' AS known_limitations,
            v_now AS observed_at,
            t.xact_start AS observation_start,
            v_now AS observation_end,
            'xact_age_seconds'::text AS impact_metric_name,
            EXTRACT(EPOCH FROM t.xact_age)::double precision AS impact_metric_value,
            'seconds'::text AS impact_metric_unit,
            'LONG_RUNNING_TRANSACTION'::text AS finding_kind
        FROM pg_slow_transactions(interval '5 minutes', v_scope) AS t
        WHERE v_want_incident
          AND NOT EXISTS (
              SELECT 1 FROM roots r WHERE r.blocking_pid = t.pid
          )
        LIMIT v_mod_limit
    ),
    horizon_findings AS (
        SELECT
            format('VACUUM_HORIZON:%s:%s', h.source_type, h.source_id) AS finding_id,
            'VACUUM_HORIZON'::text AS finding_category,
            CASE WHEN h.xid_age >= 100000000 THEN 'CRITICAL'
                 WHEN h.xid_age >= 50000000 THEN 'HIGH'
                 ELSE 'MEDIUM' END AS investigation_priority,
            'Vacuum-horizon retention candidate'::text AS title,
            'DIRECTLY_OBSERVED'::text AS observation_status,
            CASE h.source_type
                WHEN 'backend' THEN 'SESSION'
                WHEN 'prepared_xact' THEN 'PREPARED_TRANSACTION'
                WHEN 'replication_slot' THEN 'REPLICATION_SLOT'
                ELSE 'INSTANCE'
            END AS entity_type,
            format('source=%s;id=%s;slot=%s', h.source_type, h.source_id, COALESCE(h.slot_name, '')) AS entity_id,
            format('source_type=%s source_id=%s xid_age=%s state=%s datname=%s slot=%s signals=%s',
                   h.source_type, h.source_id, h.xid_age, h.state, h.datname, h.slot_name,
                   array_to_string(h.signals, ',')) AS supporting_evidence,
            ARRAY[format('xid_age=%s', h.xid_age)]::text[] AS related_observations,
            ARRAY['SAME_SCOPE']::text[] AS evidence_relationships,
            'An old xmin/XID retention candidate is observed. This does not prove a specific table cannot be vacuumed.' AS possible_explanation,
            'Inspect with SELECT * FROM pg_slow_vacuum_horizon(); review holders before changing autovacuum workers.' AS investigation_steps,
            ARRAY['pg_slow_vacuum_horizon','pg_slow_transactions']::text[] AS diagnostic_functions,
            'Horizon retention is instance-scoped evidence and must not be attributed to a particular table without further proof.' AS known_limitations,
            v_now AS observed_at,
            NULL::timestamptz AS observation_start,
            NULL::timestamptz AS observation_end,
            'xid_age'::text AS impact_metric_name,
            h.xid_age::double precision AS impact_metric_value,
            'xids'::text AS impact_metric_unit,
            'VACUUM_HORIZON_RETENTION_CANDIDATE'::text AS finding_kind
        FROM pg_slow_vacuum_horizon(100000) AS h
        WHERE v_want_incident OR v_want_maint
        ORDER BY h.xid_age DESC NULLS LAST
        LIMIT v_mod_limit
    ),
    conn_findings AS (
        SELECT
            x.finding_id,
            x.finding_category,
            x.investigation_priority,
            x.title,
            x.observation_status,
            x.entity_type,
            x.entity_id,
            x.supporting_evidence,
            array_remove(x.related_observations, NULL) AS related_observations,
            x.evidence_relationships,
            x.possible_explanation,
            x.investigation_steps,
            x.diagnostic_functions,
            x.known_limitations,
            x.observed_at,
            x.observation_start,
            x.observation_end,
            x.impact_metric_name,
            x.impact_metric_value,
            x.impact_metric_unit,
            x.finding_kind
        FROM blocked_count AS bc
        CROSS JOIN LATERAL (
            SELECT
                'CONNECTION_CAPACITY_PRESSURE'::text AS finding_id,
                'CONNECTIONS'::text AS finding_category,
                CASE WHEN COALESCE(bc.n,0) >= 1 AND COALESCE(v_util,0) >= 80
                     THEN 'HIGH' ELSE 'MEDIUM' END AS investigation_priority,
                'Connection capacity pressure observed'::text AS title,
                'DIRECTLY_OBSERVED'::text AS observation_status,
                'INSTANCE'::text AS entity_type,
                'instance'::text AS entity_id,
                format('clients=%s max_connections=%s util_pct=%s blocked_transitive=%s idle_in_xact=%s',
                       v_clients, v_max_conn, v_util, bc.n, v_idle_xact) AS supporting_evidence,
                ARRAY[
                    format('client_backends=%s', v_clients),
                    CASE WHEN COALESCE(bc.n,0) >= 1
                         THEN 'blocking_contributes_to_pressure' END
                ]::text[] AS related_observations,
                CASE WHEN COALESCE(bc.n,0) >= 1
                     THEN ARRAY['POTENTIALLY_RELATED','SAME_SCOPE']::text[]
                     ELSE ARRAY['SAME_SCOPE']::text[] END AS evidence_relationships,
                'Client backend utilization is high relative to max_connections. Blocked sessions may contribute to pressure but increasing max_connections is not automatically justified.' AS possible_explanation,
                'Inspect SELECT * FROM pg_slow_connections(); review blocking with pg_slow_root_blockers(). Do not auto-raise max_connections.' AS investigation_steps,
                ARRAY['pg_slow_connections','pg_slow_root_blockers','pg_slow_config_connections']::text[] AS diagnostic_functions,
                'Configured max_connections is not universally available capacity (reserved slots, role/db limits). Idle connections are not proof of a leak. Active backends are not measured CPU.' AS known_limitations,
                v_now AS observed_at,
                NULL::timestamptz AS observation_start,
                NULL::timestamptz AS observation_end,
                'connection_utilization_pct'::text AS impact_metric_name,
                v_util::double precision AS impact_metric_value,
                'percent'::text AS impact_metric_unit,
                'CONNECTION_CAPACITY_PRESSURE'::text AS finding_kind
            WHERE v_want_incident AND COALESCE(v_util,0) >= 80
            UNION ALL
            SELECT
                'HIGH_IDLE_CONNECTION_SHARE',
                'CONNECTIONS',
                'INFO',
                'High idle connection share observed',
                'DIRECTLY_OBSERVED',
                'INSTANCE',
                'instance',
                format('clients=%s idle_in_xact=%s', v_clients, v_idle_xact),
                ARRAY[format('idle_in_transaction=%s', v_idle_xact)]::text[],
                ARRAY['SAME_SCOPE']::text[],
                'Many client backends may be idle. This is not proof of a connection leak.',
                'Review pooling and application connection lifecycle via pg_slow_connections().',
                ARRAY['pg_slow_connections']::text[],
                'Do not treat idle share as a leak without application evidence.',
                v_now, NULL, NULL,
                'client_backends', v_clients::double precision, 'sessions',
                'HIGH_IDLE_CONNECTION_SHARE'
            WHERE v_want_incident AND v_clients >= 20
              AND v_idle_xact::double precision / GREATEST(v_clients,1) >= 0.5
            UNION ALL
            SELECT
                'IDLE_TRANSACTION_CONCENTRATION',
                'CONNECTIONS',
                CASE WHEN v_idle_xact >= 5 THEN 'MEDIUM' ELSE 'INFO' END,
                'Idle-in-transaction concentration observed',
                'DIRECTLY_OBSERVED',
                'INSTANCE',
                'instance',
                format('idle_in_transaction_backends=%s', v_idle_xact),
                ARRAY[format('idle_in_xact=%s', v_idle_xact)]::text[],
                ARRAY['SAME_SCOPE']::text[],
                'Multiple idle-in-transaction sessions are observed at this instant.',
                'Correlate with pg_slow_transactions() and timeout configuration review; do not auto-terminate.',
                ARRAY['pg_slow_transactions','pg_slow_config_connections']::text[],
                'Point-in-time idle-in-transaction count is not historical leak proof.',
                v_now, NULL, NULL,
                'idle_in_transaction_sessions', v_idle_xact::double precision, 'sessions',
                'IDLE_TRANSACTION_CONCENTRATION'
            WHERE v_want_incident AND v_idle_xact >= 1
        ) AS x
    ),
    wait_findings AS (
        SELECT
            format('WAIT:%s:%s', COALESCE(w.wait_event_type,'?'), COALESCE(w.wait_event,'?')) AS finding_id,
            'WAIT_EVENTS'::text AS finding_category,
            'INFO'::text AS investigation_priority,
            'Active wait-event concentration observed'::text AS title,
            'DIRECTLY_OBSERVED'::text AS observation_status,
            'INSTANCE'::text AS entity_type,
            format('wait=%s/%s', w.wait_event_type, w.wait_event) AS entity_id,
            format('wait_event_type=%s wait_event=%s sessions=%s',
                   w.wait_event_type, w.wait_event, w.session_count) AS supporting_evidence,
            ARRAY[format('session_count=%s', w.session_count)]::text[] AS related_observations,
            ARRAY['SAME_SCOPE']::text[] AS evidence_relationships,
            'Dominant wait events are observed among current sessions. Waits are instantaneous and not automatically caused by historical query statistics.' AS possible_explanation,
            'Inspect SELECT * FROM pg_slow_waits(); do not invent causality from cumulative counters.' AS investigation_steps,
            ARRAY['pg_slow_waits']::text[] AS diagnostic_functions,
            'Wait events are point-in-time. Do not temporally correlate them with month-long cumulative statement counters as simultaneous causation.' AS known_limitations,
            v_now AS observed_at,
            NULL::timestamptz AS observation_start,
            NULL::timestamptz AS observation_end,
            'session_count'::text AS impact_metric_name,
            w.session_count::double precision AS impact_metric_value,
            'sessions'::text AS impact_metric_unit,
            'ACTIVE_WAIT_CONCENTRATION'::text AS finding_kind
        FROM pg_slow_waits(v_scope) AS w
        WHERE v_want_incident
          AND w.session_count >= 3
        ORDER BY w.session_count DESC
        LIMIT 5
    ),
    -- Workload: high impact statements
    workload_findings AS (
        SELECT
            format('QUERY_IMPACT:%s:%s:%s:%s', s.dbid, s.userid, s.queryid, s.toplevel) AS finding_id,
            'WORKLOAD'::text AS finding_category,
            CASE WHEN s.total_exec_time >= 60000 THEN 'HIGH' ELSE 'MEDIUM' END AS investigation_priority,
            'High cumulative execution-time impact'::text AS title,
            'DIRECTLY_OBSERVED'::text AS observation_status,
            'QUERY'::text AS entity_type,
            format('dbid=%s;userid=%s;queryid=%s;toplevel=%s', s.dbid, s.userid, s.queryid, s.toplevel) AS entity_id,
            format(
                'calls=%s total_exec_time_ms=%s mean_exec_time_ms=%s shared_blks_read=%s temp_blks=%s wal_bytes=%s%s',
                s.calls, round(s.total_exec_time::numeric, 2),
                round((s.total_exec_time / GREATEST(s.calls,1))::numeric, 3),
                s.shared_blks_read,
                COALESCE(s.temp_blks_read,0) + COALESCE(s.temp_blks_written,0),
                s.wal_bytes,
                CASE WHEN include_query_text THEN format(' query=%s', left(COALESCE(s.query,''), 120)) ELSE '' END
            ) AS supporting_evidence,
            ARRAY[
                format('calls=%s', s.calls),
                format('mean_ms=%s', round((s.total_exec_time / GREATEST(s.calls,1))::numeric, 3))
            ]::text[] AS related_observations,
            ARRAY['SAME_ENTITY']::text[] AS evidence_relationships,
            'Statement dominates cumulative execution time since stats reset/eviction window. This is not an interval rate unless snapshots are supplied.' AS possible_explanation,
            'Use SELECT * FROM pg_slow(); for signals SELECT * FROM pg_slow_diagnose(); for intervals use snapshots + pg_slow_regressions().' AS investigation_steps,
            ARRAY['pg_slow','pg_slow_diagnose','pg_slow_regressions']::text[] AS diagnostic_functions,
            'queryid is not globally unique. Cumulative counters are not current incident causation. Query text omitted unless include_query_text and privileges allow.' AS known_limitations,
            v_now AS observed_at,
            NULL::timestamptz AS observation_start,
            NULL::timestamptz AS observation_end,
            'total_exec_time_ms'::text AS impact_metric_name,
            s.total_exec_time::double precision AS impact_metric_value,
            'milliseconds'::text AS impact_metric_unit,
            'HIGH_IMPACT_QUERY'::text AS finding_kind
        FROM pg_stat_statements AS s
        WHERE v_want_workload
          AND v_pss_ok
          AND (v_scope = 'all_databases'
               OR s.dbid = (SELECT oid FROM pg_database WHERE datname = current_database()))
          AND s.calls >= 5
        ORDER BY s.total_exec_time DESC
        LIMIT CASE WHEN v_mode = 'full' THEN 10 ELSE 15 END
    ),
    temp_findings AS (
        SELECT * FROM (VALUES
            (
                'HIGH_TEMPORARY_BLOCK_ACTIVITY'::text,
                'MEMORY_TEMP'::text,
                'MEDIUM'::text,
                'High temporary block/file activity observed',
                'DIRECTLY_OBSERVED'::text,
                'DATABASE'::text,
                pg_catalog.current_database()::text,
                format('temp_bytes=%s temp_files=%s work_mem=%s hash_mem_multiplier=%s',
                       v_temp_bytes, v_temp_files,
                       pg_slow_setting_text('work_mem'),
                       pg_slow_setting_text('hash_mem_multiplier')),
                ARRAY[
                    format('temp_bytes=%s', v_temp_bytes),
                    'memory_configuration_context'
                ]::text[],
                ARRAY['POTENTIALLY_RELATED','SAME_SCOPE']::text[],
                'Temporary file/block activity is observed. This does not prove host memory exhaustion or that raising work_mem will fix it.',
                'Review SELECT * FROM pg_slow_config_memory(); inspect plans outside pg_slow for temp-using nodes. Do not auto-increase work_mem.',
                ARRAY['pg_slow_config_memory','pg_slow_diagnose']::text[],
                'work_mem is per eligible operation (and may interact with parallelism/hash_mem_multiplier), not one allocation per connection. Current settings may differ from historical execution settings.',
                v_now, NULL::timestamptz, NULL::timestamptz,
                'temp_bytes'::text, v_temp_bytes::double precision, 'bytes'::text,
                'HIGH_TEMPORARY_BLOCK_ACTIVITY'::text
            )
        ) AS v(finding_id, finding_category, investigation_priority, title, observation_status,
               entity_type, entity_id, supporting_evidence, related_observations, evidence_relationships,
               possible_explanation, investigation_steps, diagnostic_functions, known_limitations,
               observed_at, observation_start, observation_end, impact_metric_name, impact_metric_value,
               impact_metric_unit, finding_kind)
        WHERE (v_want_workload OR v_want_config)
          AND (v_temp_bytes >= 10485760 OR v_temp_files >= 10)
    ),
    regression_findings AS (
        SELECT
            format('REGRESSION:%s:%s:%s:%s:%s',
                   r.comparison_status, r.dbid, r.userid, r.queryid, r.toplevel) AS finding_id,
            'REGRESSION'::text AS finding_category,
            CASE
                WHEN r.comparison_status IS DISTINCT FROM 'VALID' THEN 'INFO'
                WHEN COALESCE(r.estimated_latency_impact_ms, 0) >= 10000 THEN 'HIGH'
                WHEN 'LATENCY_REGRESSION' = ANY (r.classifications) THEN 'HIGH'
                WHEN 'VOLUME_INCREASE' = ANY (r.classifications) THEN 'MEDIUM'
                ELSE 'MEDIUM'
            END AS investigation_priority,
            CASE
                WHEN r.comparison_status IS DISTINCT FROM 'VALID'
                    THEN 'Historical comparison incomplete or incomparable'
                WHEN 'LATENCY_REGRESSION' = ANY (r.classifications)
                    THEN 'High-impact latency regression'
                WHEN 'VOLUME_INCREASE' = ANY (r.classifications)
                     AND NOT ('LATENCY_REGRESSION' = ANY (r.classifications))
                    THEN 'Workload volume increase without latency regression'
                WHEN 'TEMP_ACTIVITY_INCREASE' = ANY (COALESCE(r.resource_signals, ARRAY[]::text[]))
                    THEN 'Temporary block activity regression'
                WHEN 'WAL_INCREASE' = ANY (COALESCE(r.resource_signals, ARRAY[]::text[]))
                    THEN 'WAL generation regression'
                ELSE 'Query resource/workload change'
            END AS title,
            CASE
                WHEN r.comparison_status IS DISTINCT FROM 'VALID' THEN 'INCOMPARABLE'
                ELSE 'DIRECTLY_OBSERVED'
            END AS observation_status,
            'QUERY'::text AS entity_type,
            format('dbid=%s;userid=%s;queryid=%s;toplevel=%s', r.dbid, r.userid, r.queryid, r.toplevel) AS entity_id,
            format(
                'status=%s classifications=%s resources=%s base_mean_ms=%s curr_mean_ms=%s rel_diff=%s impact_ms=%s calls_base=%s calls_curr=%s',
                r.comparison_status, array_to_string(r.classifications, ','),
                array_to_string(r.resource_signals, ','),
                r.baseline_mean_exec_time_ms, r.current_mean_exec_time_ms,
                r.rel_latency_diff, r.estimated_latency_impact_ms,
                r.baseline_calls, r.current_calls
            ) AS supporting_evidence,
            ARRAY[
                format('comparison_status=%s', r.comparison_status),
                format('classifications=%s', array_to_string(r.classifications, ','))
            ]::text[] AS related_observations,
            ARRAY['SAME_VALID_INTERVAL','SAME_ENTITY']::text[] AS evidence_relationships,
            CASE
                WHEN r.comparison_status IS DISTINCT FROM 'VALID'
                    THEN 'Interval counters are not safely comparable (reset/eviction/scope). No fabricated regression.'
                WHEN 'LATENCY_REGRESSION' = ANY (r.classifications)
                    THEN 'Mean latency increased over comparable intervals. Execution-plan changes have not been verified.'
                WHEN 'VOLUME_INCREASE' = ANY (r.classifications)
                    THEN 'Call volume increased. This is not a latency regression unless latency classifications are also present.'
                ELSE 'Resource or workload characteristics changed between comparable intervals.'
            END AS possible_explanation,
            'Review with SELECT * FROM pg_slow_regressions(...); inspect deltas via pg_slow_delta(). Do not assume plan changes without EXPLAIN evidence collected outside automatic pg_slow actions.' AS investigation_steps,
            ARRAY['pg_slow_regressions','pg_slow_delta','pg_slow_diagnose']::text[] AS diagnostic_functions,
            'Do not attribute regressions to indexes, configuration, or current blockers without independent evidence. Historical configuration/index state is unknown. queryid is not globally unique across servers/versions.' AS known_limitations,
            v_now AS observed_at,
            NULL::timestamptz AS observation_start,
            NULL::timestamptz AS observation_end,
            'estimated_latency_impact_ms'::text AS impact_metric_name,
            COALESCE(r.estimated_latency_impact_ms, 0)::double precision AS impact_metric_value,
            'milliseconds'::text AS impact_metric_unit,
            CASE
                WHEN r.comparison_status IS DISTINCT FROM 'VALID' THEN 'INCOMPARABLE_REGRESSION_WINDOW'
                WHEN 'LATENCY_REGRESSION' = ANY (r.classifications) THEN 'HIGH_IMPACT_LATENCY_REGRESSION'
                WHEN 'VOLUME_INCREASE' = ANY (r.classifications)
                     AND NOT ('LATENCY_REGRESSION' = ANY (r.classifications)) THEN 'WORKLOAD_VOLUME_INCREASE'
                WHEN 'TEMP_ACTIVITY_INCREASE' = ANY (COALESCE(r.resource_signals, ARRAY[]::text[]))
                    THEN 'TEMPORARY_BLOCK_ACTIVITY_REGRESSION'
                WHEN 'WAL_INCREASE' = ANY (COALESCE(r.resource_signals, ARRAY[]::text[]))
                    THEN 'WAL_GENERATION_REGRESSION'
                WHEN 'BLOCK_READS_INCREASE' = ANY (COALESCE(r.resource_signals, ARRAY[]::text[]))
                    THEN 'SHARED_BLOCK_READ_REGRESSION'
                WHEN 'PLANNING_OVERHEAD_INCREASE' = ANY (COALESCE(r.resource_signals, ARRAY[]::text[]))
                    THEN 'PLANNING_OVERHEAD_REGRESSION'
                ELSE 'QUERY_RESOURCE_REGRESSION'
            END AS finding_kind
        FROM pg_slow_regressions(
            baseline_start, baseline_end, current_start, current_end,
            CASE WHEN v_mode = 'full' THEN 15 ELSE 25 END
        ) AS r
        WHERE v_want_workload AND v_has_hist
    ),
    hist_missing AS (
        SELECT * FROM (VALUES
            (
                'HISTORICAL_INTERVALS_NOT_SUPPLIED'::text,
                'WORKLOAD'::text,
                'INFO'::text,
                'Historical snapshot intervals not supplied',
                'OBSERVATION_INCOMPLETE'::text,
                'INSTANCE'::text,
                'instance',
                'workload_mode_without_baseline_current_intervals',
                ARRAY['snapshots_optional']::text[],
                ARRAY['INDEPENDENT']::text[],
                'Workload investigation can still rank cumulative impact, but regression analysis requires valid snapshot intervals.',
                'Capture snapshots with pg_slow_snapshot() then call pg_slow_investigate(mode => ''workload'', baseline_start => ..., baseline_end => ..., current_start => ..., current_end => ...).',
                ARRAY['pg_slow_snapshot','pg_slow_regressions']::text[],
                'Do not invent regressions without intervals.',
                v_now, NULL::timestamptz, NULL::timestamptz,
                NULL::text, NULL::double precision, NULL::text,
                'HISTORICAL_INTERVALS_NOT_SUPPLIED'::text
            )
        ) AS v(finding_id, finding_category, investigation_priority, title, observation_status,
               entity_type, entity_id, supporting_evidence, related_observations, evidence_relationships,
               possible_explanation, investigation_steps, diagnostic_functions, known_limitations,
               observed_at, observation_start, observation_end, impact_metric_name, impact_metric_value,
               impact_metric_unit, finding_kind)
        WHERE v_want_workload AND NOT v_has_hist AND v_mode = 'workload'
    ),
    -- Maintenance findings (bounded)
    vacuum_findings AS (
        SELECT
            format('VACUUM_TABLE:%s.%s', v.nspname, v.relname) AS finding_id,
            'MAINTENANCE'::text AS finding_category,
            CASE WHEN 'HIGH_XID_AGE' = ANY (v.signals) OR 'HIGH_MULTIXACT_AGE' = ANY (v.signals)
                 THEN 'HIGH' ELSE 'MEDIUM' END AS investigation_priority,
            CASE
                WHEN 'HIGH_XID_AGE' = ANY (v.signals) THEN 'High transaction ID age on table'
                WHEN 'HIGH_MULTIXACT_AGE' = ANY (v.signals) THEN 'High multixact age on table'
                WHEN 'ESTIMATED_VACUUM_THRESHOLD_EXCEEDED' = ANY (v.signals)
                    THEN 'Estimated vacuum threshold exceeded'
                ELSE 'Maintenance investigation candidate'
            END AS title,
            'DIRECTLY_OBSERVED'::text AS observation_status,
            'TABLE'::text AS entity_type,
            format('db=%s;schema=%s;table=%s', current_database(), v.nspname, v.relname) AS entity_id,
            format('signals=%s n_dead_tup=%s vacuum_threshold≈%s last_vacuum=%s last_autovacuum=%s',
                   array_to_string(v.signals, ','), v.n_dead_tup, v.estimated_vacuum_trigger_threshold,
                   v.last_vacuum, v.last_autovacuum) AS supporting_evidence,
            ARRAY[array_to_string(v.signals, ',')]::text[] AS related_observations,
            ARRAY['SAME_ENTITY']::text[] AS evidence_relationships,
            'Table-level maintenance signals are estimated from statistics. Dead tuple estimates are not physical bloat measurements. An old xmin elsewhere is only potentially related.' AS possible_explanation,
            'Inspect SELECT * FROM pg_slow_vacuum(); correlate horizon via pg_slow_vacuum_horizon() without claiming a specific backend blocks this table unless proven.' AS investigation_steps,
            ARRAY['pg_slow_vacuum','pg_slow_vacuum_horizon','pg_slow_statistics']::text[] AS diagnostic_functions,
            'Do not auto-VACUUM. Do not treat estimates as bloat. Do not claim a specific backend prevents cleanup of this table without sufficient evidence.' AS known_limitations,
            v_now AS observed_at,
            NULL::timestamptz AS observation_start,
            NULL::timestamptz AS observation_end,
            'n_dead_tup'::text AS impact_metric_name,
            COALESCE(v.n_dead_tup, 0)::double precision AS impact_metric_value,
            'tuples_estimate'::text AS impact_metric_unit,
            CASE
                WHEN 'HIGH_XID_AGE' = ANY (v.signals) THEN 'HIGH_TRANSACTION_ID_AGE'
                WHEN 'HIGH_MULTIXACT_AGE' = ANY (v.signals) THEN 'HIGH_MULTIXACT_AGE'
                WHEN 'ESTIMATED_VACUUM_THRESHOLD_EXCEEDED' = ANY (v.signals) THEN 'VACUUM_THRESHOLD_EXCEEDED'
                ELSE 'MAINTENANCE_BACKLOG_CANDIDATE'
            END AS finding_kind
        FROM pg_slow_vacuum(NULL, v_mod_limit, false) AS v
        WHERE v_want_maint
          AND cardinality(v.signals) > 0
        LIMIT v_mod_limit
    ),
    index_findings AS (
        SELECT
            format('INDEX:%s:%s', d.signal, d.entity) AS finding_id,
            'STRUCTURAL'::text AS finding_category,
            CASE WHEN d.signal = 'INVALID_INDEX' THEN 'HIGH' ELSE 'INFO' END AS investigation_priority,
            CASE d.signal
                WHEN 'STRUCTURALLY_EQUIVALENT' THEN 'Structurally equivalent index review'
                WHEN 'INVALID_INDEX' THEN 'Invalid index requires review'
                ELSE 'Large low-usage index review'
            END AS title,
            'DIRECTLY_OBSERVED'::text AS observation_status,
            'INDEX'::text AS entity_type,
            format('db=%s;%s', current_database(), d.entity) AS entity_id,
            d.evidence AS supporting_evidence,
            ARRAY[d.signal]::text[] AS related_observations,
            ARRAY['SAME_ENTITY']::text[] AS evidence_relationships,
            'Structural index observation only. Low usage or overlap is not proof an index is unnecessary. Unique/constraint/replica-identity indexes must be preserved.' AS possible_explanation,
            'Inspect SELECT * FROM pg_slow_duplicate_indexes(); SELECT * FROM pg_slow_unused_indexes(); SELECT * FROM pg_slow_index_health(); do not auto-drop indexes.' AS investigation_steps,
            ARRAY['pg_slow_duplicate_indexes','pg_slow_unused_indexes','pg_slow_index_health']::text[] AS diagnostic_functions,
            'Do not recommend deleting unique or constraint-dependent indexes. Do not associate expensive queries with indexes without plan evidence.' AS known_limitations,
            v_now AS observed_at,
            NULL::timestamptz AS observation_start,
            NULL::timestamptz AS observation_end,
            'index_bytes'::text AS impact_metric_name,
            COALESCE(d.index_bytes, 0)::double precision AS impact_metric_value,
            'bytes'::text AS impact_metric_unit,
            CASE
                WHEN d.signal = 'STRUCTURALLY_EQUIVALENT' THEN 'STRUCTURALLY_EQUIVALENT_INDEX_REVIEW'
                WHEN d.signal = 'INVALID_INDEX' THEN 'INVALID_INDEX_REQUIRES_REVIEW'
                ELSE 'LARGE_LOW_USAGE_INDEX_REVIEW'
            END AS finding_kind
        FROM (
            SELECT
                'STRUCTURALLY_EQUIVALENT'::text AS signal,
                format('table=%s.%s;index_a=%s;index_b=%s', x.nspname, x.relname, x.index_a, x.index_b) AS entity,
                x.evidence,
                GREATEST(COALESCE(x.index_a_bytes,0), COALESCE(x.index_b_bytes,0)) AS index_bytes
            FROM pg_slow_duplicate_indexes(NULL, v_mod_limit, false) AS x
            WHERE v_want_maint
              AND x.classification = 'STRUCTURALLY_EQUIVALENT'
            UNION ALL
            SELECT
                'LOW_USAGE_INDEX'::text,
                format('schema=%s;table=%s;index=%s', y.nspname, y.relname, y.indexrelname),
                y.evidence,
                y.index_bytes
            FROM pg_slow_unused_indexes(NULL, 10485760, 0, v_mod_limit, false) AS y
            WHERE v_want_maint
            UNION ALL
            SELECT
                'INVALID_INDEX'::text,
                format('schema=%s;table=%s;index=%s', z.nspname, z.relname, z.indexrelname),
                array_to_string(z.signals, ','),
                z.index_bytes
            FROM pg_slow_index_health(NULL, v_mod_limit, false) AS z
            WHERE v_want_maint
              AND z.indisvalid IS FALSE
        ) AS d
        LIMIT v_mod_limit
    ),
    hot_findings AS (
        SELECT
            format('HOT:%s.%s', h.nspname, h.relname) AS finding_id,
            'STRUCTURAL'::text AS finding_category,
            'MEDIUM'::text AS investigation_priority,
            'Low HOT update ratio with high update activity'::text AS title,
            'DIRECTLY_OBSERVED'::text AS observation_status,
            'TABLE'::text AS entity_type,
            format('db=%s;schema=%s;table=%s', current_database(), h.nspname, h.relname) AS entity_id,
            format('hot_ratio=%s n_tup_upd=%s n_tup_hot_upd=%s fillfactor=%s',
                   h.hot_update_ratio, h.n_tup_upd, h.n_tup_hot_upd, h.fillfactor) AS supporting_evidence,
            ARRAY[format('hot_ratio=%s', h.hot_update_ratio)]::text[] AS related_observations,
            ARRAY['SAME_ENTITY']::text[] AS evidence_relationships,
            'Low HOT ratio with update activity is observed. Fillfactor is not automatically the cause.' AS possible_explanation,
            'Inspect SELECT * FROM pg_slow_hot_updates(); review index/HOT eligibility without auto-changing fillfactor.' AS investigation_steps,
            ARRAY['pg_slow_hot_updates']::text[] AS diagnostic_functions,
            'Do not attribute low HOT ratios exclusively to fillfactor or a specific index without evidence.' AS known_limitations,
            v_now AS observed_at,
            NULL::timestamptz AS observation_start,
            NULL::timestamptz AS observation_end,
            'hot_update_ratio'::text AS impact_metric_name,
            h.hot_update_ratio::double precision AS impact_metric_value,
            'ratio'::text AS impact_metric_unit,
            'LOW_HOT_UPDATE_RATIO_WITH_HIGH_UPDATE_ACTIVITY'::text AS finding_kind
        FROM pg_slow_hot_updates(NULL, 1000, 0.20, 10, false) AS h
        WHERE v_want_maint
        LIMIT 10
    ),
    stats_findings AS (
        SELECT
            format('STATS:%s.%s', s.nspname, s.relname) AS finding_id,
            'MAINTENANCE'::text AS finding_category,
            'MEDIUM'::text AS investigation_priority,
            'Statistics freshness review'::text AS title,
            'DIRECTLY_OBSERVED'::text AS observation_status,
            'TABLE'::text AS entity_type,
            format('db=%s;schema=%s;table=%s', current_database(), s.nspname, s.relname) AS entity_id,
            format('signals=%s last_analyze=%s last_autoanalyze=%s',
                   array_to_string(s.signals, ','), s.last_analyze, s.last_autoanalyze) AS supporting_evidence,
            ARRAY[array_to_string(s.signals, ',')]::text[] AS related_observations,
            ARRAY['SAME_ENTITY']::text[] AS evidence_relationships,
            'Statistics freshness candidates may affect planning but do not prove a specific bad plan.' AS possible_explanation,
            'Inspect SELECT * FROM pg_slow_statistics(); do not auto-ANALYZE.' AS investigation_steps,
            ARRAY['pg_slow_statistics']::text[] AS diagnostic_functions,
            'Missing analyze timestamps are incomplete evidence, not proof of corruption.' AS known_limitations,
            v_now AS observed_at,
            NULL::timestamptz AS observation_start,
            NULL::timestamptz AS observation_end,
            NULL::text AS impact_metric_name,
            NULL::double precision AS impact_metric_value,
            NULL::text AS impact_metric_unit,
            'STATISTICS_FRESHNESS_REVIEW'::text AS finding_kind
        FROM pg_slow_statistics(NULL, 15, false) AS s
        WHERE v_want_maint
          AND cardinality(s.signals) > 0
        LIMIT 10
    ),
    -- Configuration (bounded, reuse existing category functions selectively)
    config_findings AS (
        SELECT
            format('CONFIG:%s:%s', c.category, c.signal) AS finding_id,
            'CONFIGURATION'::text AS finding_category,
            c.priority AS investigation_priority,
            replace(initcap(replace(lower(c.signal), '_', ' ')), '  ', ' ') AS title,
            CASE c.completeness
                WHEN 'OBSERVED' THEN 'DIRECTLY_OBSERVED'
                WHEN 'PARTIAL_EVIDENCE' THEN 'PARTIAL_EVIDENCE'
                WHEN 'INSUFFICIENT_EVIDENCE' THEN 'INSUFFICIENT_EVIDENCE'
                WHEN 'NOT_SUPPORTED' THEN 'OBSERVATION_INCOMPLETE'
                WHEN 'NOT_VISIBLE' THEN 'OBSERVATION_INCOMPLETE'
                ELSE 'SUPPORTED_HYPOTHESIS'
            END AS observation_status,
            'CONFIGURATION'::text AS entity_type,
            COALESCE(c.parameter_name, c.signal) AS entity_id,
            format('category=%s signal=%s param=%s value=%s metric=%s scope=%s',
                   c.category, c.signal, c.parameter_name, c.parameter_value,
                   c.supporting_metric, c.metric_scope) AS supporting_evidence,
            ARRAY[c.signal, c.supporting_metric]::text[] AS related_observations,
            ARRAY['SAME_SCOPE']::text[] AS evidence_relationships,
            c.evidence AS possible_explanation,
            c.investigations || ' Related function: ' || COALESCE(c.related_function, 'pg_slow_config_report') AS investigation_steps,
            ARRAY[COALESCE(c.related_function, 'pg_slow_config_report'), 'pg_slow_config']::text[] AS diagnostic_functions,
            'Non-default configuration is not automatically a problem. Current settings are not proven active during historical workload intervals. Do not auto-change settings.' AS known_limitations,
            v_now AS observed_at,
            NULL::timestamptz AS observation_start,
            NULL::timestamptz AS observation_end,
            NULL::text AS impact_metric_name,
            NULL::double precision AS impact_metric_value,
            NULL::text AS impact_metric_unit,
            c.signal AS finding_kind
        FROM pg_slow_config_report(NULL, 'INFO', v_mod_limit) AS c
        WHERE v_want_config
          AND NOT (
              v_want_incident
              AND c.signal IN ('CONNECTION_CAPACITY_PRESSURE', 'HIGH_IDLE_CONNECTION_SHARE',
                               'IDLE_TRANSACTION_TIMEOUT_REVIEW', 'CONNECTION_POOLING_INVESTIGATION')
          )
          AND NOT (
              (v_want_workload OR v_want_config)
              AND c.signal IN ('TEMP_ACTIVITY_REQUIRES_MEMORY_REVIEW', 'HIGH_TEMPORARY_IO_ACTIVITY')
              AND (v_temp_bytes >= 10485760 OR v_temp_files >= 10)
          )
    ),
    completeness_findings AS (
        SELECT * FROM (VALUES
            (
                'INSTRUMENTATION:PSS'::text,
                'OBSERVABILITY'::text,
                'INFO'::text,
                'pg_stat_statements unavailable or not visible',
                'OBSERVATION_INCOMPLETE'::text,
                'INSTANCE'::text,
                'pg_stat_statements',
                'statement_statistics_unavailable',
                ARRAY['missing_instrumentation']::text[],
                ARRAY['INDEPENDENT']::text[],
                'Workload statement evidence could not be collected.',
                'Ensure pg_stat_statements is installed and visible to the caller.',
                ARRAY['pg_slow_config_observability']::text[],
                'Missing evidence is not measured zero.',
                v_now, NULL::timestamptz, NULL::timestamptz,
                NULL::text, NULL::double precision, NULL::text,
                'MISSING_STATEMENT_STATISTICS'::text
            ),
            (
                'INSTRUMENTATION:IO_TIMING',
                'OBSERVABILITY',
                'INFO',
                'I/O timing instrumentation unavailable',
                'OBSERVATION_INCOMPLETE',
                'CONFIGURATION',
                'track_io_timing',
                'track_io_timing disabled or unavailable',
                ARRAY['io_timing_unavailable']::text[],
                ARRAY['INDEPENDENT']::text[],
                'I/O latency cannot be quantified from timing counters while disabled. Missing timing is not zero latency.',
                'Review via pg_slow_config_observability(); enable only with operational awareness. Do not auto-enable.',
                ARRAY['pg_slow_config_observability','pg_slow_config_io']::text[],
                'Do not present unavailable I/O timing as zero.',
                v_now, NULL, NULL, NULL, NULL, NULL,
                'IO_TIMING_UNAVAILABLE'::text
            ),
            (
                'TEMPORAL:INDEPENDENT_HIST_LIVE',
                'CORRELATION',
                'INFO',
                'Historical workload and live incident evidence are independent time windows',
                'SUPPORTED_HYPOTHESIS',
                'INSTANCE',
                'investigation',
                'full_mode_has_both_historical_and_live_modules',
                ARRAY['historical_interval','live_point_in_time']::text[],
                ARRAY['INDEPENDENT']::text[],
                'When full mode includes both live contention and historical regressions, those observations describe different periods unless independently proven otherwise.',
                'Treat live blockers and historical regressions as independent until shared identity and overlapping time evidence exist.',
                ARRAY['pg_slow_investigate','pg_slow_regressions','pg_slow_root_blockers']::text[],
                'Never fabricate temporal correlation between cumulative history and current waits/locks.',
                v_now, NULL, NULL, NULL, NULL, NULL,
                'HISTORICAL_LIVE_INDEPENDENT'::text
            )
        ) AS v(finding_id, finding_category, investigation_priority, title, observation_status,
               entity_type, entity_id, supporting_evidence, related_observations, evidence_relationships,
               possible_explanation, investigation_steps, diagnostic_functions, known_limitations,
               observed_at, observation_start, observation_end, impact_metric_name, impact_metric_value,
               impact_metric_unit, finding_kind)
        WHERE (finding_kind = 'MISSING_STATEMENT_STATISTICS' AND v_want_workload AND NOT v_pss_ok)
           OR (finding_kind = 'IO_TIMING_UNAVAILABLE' AND v_want_config AND NOT v_io_timing)
           OR (finding_kind = 'HISTORICAL_LIVE_INDEPENDENT' AND v_mode = 'full' AND v_has_hist AND v_want_incident)
    ),
    empty_signal AS (
        SELECT * FROM (VALUES
            (
                'NO_SIGNIFICANT_SIGNAL_OBSERVED'::text,
                'SUMMARY'::text,
                'INFO'::text,
                'No significant signal observed',
                'DIRECTLY_OBSERVED'::text,
                'INSTANCE'::text,
                'instance',
                format('mode=%s scope=%s', v_mode, v_scope),
                ARRAY['empty_or_below_threshold']::text[],
                ARRAY['INDEPENDENT']::text[],
                'No significant findings met the current mode filters. This does not prove the database is healthy.',
                'Widen mode (full), lower min_priority, or supply historical intervals for regression analysis.',
                ARRAY['pg_slow_investigate','pg_slow_investigation_summary']::text[],
                'Absence of findings ≠ DATABASE_IS_HEALTHY.',
                v_now, NULL::timestamptz, NULL::timestamptz,
                NULL::text, NULL::double precision, NULL::text,
                'NO_SIGNIFICANT_SIGNAL_OBSERVED'::text
            )
        ) AS v(finding_id, finding_category, investigation_priority, title, observation_status,
               entity_type, entity_id, supporting_evidence, related_observations, evidence_relationships,
               possible_explanation, investigation_steps, diagnostic_functions, known_limitations,
               observed_at, observation_start, observation_end, impact_metric_name, impact_metric_value,
               impact_metric_unit, finding_kind)
    ),
    unioned AS (
        SELECT
            b.finding_id, b.finding_category, b.investigation_priority, b.title, b.observation_status,
            b.entity_type, b.entity_id, b.supporting_evidence,
            array_remove(b.related_observations, NULL) AS related_observations,
            b.evidence_relationships, b.possible_explanation, b.investigation_steps,
            b.diagnostic_functions, b.known_limitations, b.observed_at, b.observation_start,
            b.observation_end, b.impact_metric_name, b.impact_metric_value, b.impact_metric_unit,
            b.finding_kind
        FROM blocker_raw AS b
        UNION ALL SELECT x.finding_id, x.finding_category, x.investigation_priority, x.title, x.observation_status, x.entity_type, x.entity_id, x.supporting_evidence, array_remove(x.related_observations, NULL), x.evidence_relationships, x.possible_explanation, x.investigation_steps, x.diagnostic_functions, x.known_limitations, x.observed_at, x.observation_start, x.observation_end, x.impact_metric_name, x.impact_metric_value, x.impact_metric_unit, x.finding_kind FROM xact_findings x
        UNION ALL SELECT h.finding_id, h.finding_category, h.investigation_priority, h.title, h.observation_status, h.entity_type, h.entity_id, h.supporting_evidence, array_remove(h.related_observations, NULL), h.evidence_relationships, h.possible_explanation, h.investigation_steps, h.diagnostic_functions, h.known_limitations, h.observed_at, h.observation_start, h.observation_end, h.impact_metric_name, h.impact_metric_value, h.impact_metric_unit, h.finding_kind FROM horizon_findings h
        UNION ALL SELECT c.finding_id, c.finding_category, c.investigation_priority, c.title, c.observation_status, c.entity_type, c.entity_id, c.supporting_evidence, array_remove(c.related_observations, NULL), c.evidence_relationships, c.possible_explanation, c.investigation_steps, c.diagnostic_functions, c.known_limitations, c.observed_at, c.observation_start, c.observation_end, c.impact_metric_name, c.impact_metric_value, c.impact_metric_unit, c.finding_kind FROM conn_findings c
        UNION ALL SELECT w.finding_id, w.finding_category, w.investigation_priority, w.title, w.observation_status, w.entity_type, w.entity_id, w.supporting_evidence, array_remove(w.related_observations, NULL), w.evidence_relationships, w.possible_explanation, w.investigation_steps, w.diagnostic_functions, w.known_limitations, w.observed_at, w.observation_start, w.observation_end, w.impact_metric_name, w.impact_metric_value, w.impact_metric_unit, w.finding_kind FROM wait_findings w
        UNION ALL SELECT q.finding_id, q.finding_category, q.investigation_priority, q.title, q.observation_status, q.entity_type, q.entity_id, q.supporting_evidence, array_remove(q.related_observations, NULL), q.evidence_relationships, q.possible_explanation, q.investigation_steps, q.diagnostic_functions, q.known_limitations, q.observed_at, q.observation_start, q.observation_end, q.impact_metric_name, q.impact_metric_value, q.impact_metric_unit, q.finding_kind FROM workload_findings q
        UNION ALL SELECT t.finding_id, t.finding_category, t.investigation_priority, t.title, t.observation_status, t.entity_type, t.entity_id, t.supporting_evidence, array_remove(t.related_observations, NULL), t.evidence_relationships, t.possible_explanation, t.investigation_steps, t.diagnostic_functions, t.known_limitations, t.observed_at, t.observation_start, t.observation_end, t.impact_metric_name, t.impact_metric_value, t.impact_metric_unit, t.finding_kind FROM temp_findings t
        UNION ALL SELECT r.finding_id, r.finding_category, r.investigation_priority, r.title, r.observation_status, r.entity_type, r.entity_id, r.supporting_evidence, array_remove(r.related_observations, NULL), r.evidence_relationships, r.possible_explanation, r.investigation_steps, r.diagnostic_functions, r.known_limitations, r.observed_at, r.observation_start, r.observation_end, r.impact_metric_name, r.impact_metric_value, r.impact_metric_unit, r.finding_kind FROM regression_findings r
        UNION ALL SELECT m.finding_id, m.finding_category, m.investigation_priority, m.title, m.observation_status, m.entity_type, m.entity_id, m.supporting_evidence, array_remove(m.related_observations, NULL), m.evidence_relationships, m.possible_explanation, m.investigation_steps, m.diagnostic_functions, m.known_limitations, m.observed_at, m.observation_start, m.observation_end, m.impact_metric_name, m.impact_metric_value, m.impact_metric_unit, m.finding_kind FROM hist_missing m
        UNION ALL SELECT v.finding_id, v.finding_category, v.investigation_priority, v.title, v.observation_status, v.entity_type, v.entity_id, v.supporting_evidence, array_remove(v.related_observations, NULL), v.evidence_relationships, v.possible_explanation, v.investigation_steps, v.diagnostic_functions, v.known_limitations, v.observed_at, v.observation_start, v.observation_end, v.impact_metric_name, v.impact_metric_value, v.impact_metric_unit, v.finding_kind FROM vacuum_findings v
        UNION ALL SELECT i.finding_id, i.finding_category, i.investigation_priority, i.title, i.observation_status, i.entity_type, i.entity_id, i.supporting_evidence, array_remove(i.related_observations, NULL), i.evidence_relationships, i.possible_explanation, i.investigation_steps, i.diagnostic_functions, i.known_limitations, i.observed_at, i.observation_start, i.observation_end, i.impact_metric_name, i.impact_metric_value, i.impact_metric_unit, i.finding_kind FROM index_findings i
        UNION ALL SELECT ht.finding_id, ht.finding_category, ht.investigation_priority, ht.title, ht.observation_status, ht.entity_type, ht.entity_id, ht.supporting_evidence, array_remove(ht.related_observations, NULL), ht.evidence_relationships, ht.possible_explanation, ht.investigation_steps, ht.diagnostic_functions, ht.known_limitations, ht.observed_at, ht.observation_start, ht.observation_end, ht.impact_metric_name, ht.impact_metric_value, ht.impact_metric_unit, ht.finding_kind FROM hot_findings ht
        UNION ALL SELECT st.finding_id, st.finding_category, st.investigation_priority, st.title, st.observation_status, st.entity_type, st.entity_id, st.supporting_evidence, array_remove(st.related_observations, NULL), st.evidence_relationships, st.possible_explanation, st.investigation_steps, st.diagnostic_functions, st.known_limitations, st.observed_at, st.observation_start, st.observation_end, st.impact_metric_name, st.impact_metric_value, st.impact_metric_unit, st.finding_kind FROM stats_findings st
        UNION ALL SELECT cf.finding_id, cf.finding_category, cf.investigation_priority, cf.title, cf.observation_status, cf.entity_type, cf.entity_id, cf.supporting_evidence, array_remove(cf.related_observations, NULL), cf.evidence_relationships, cf.possible_explanation, cf.investigation_steps, cf.diagnostic_functions, cf.known_limitations, cf.observed_at, cf.observation_start, cf.observation_end, cf.impact_metric_name, cf.impact_metric_value, cf.impact_metric_unit, cf.finding_kind FROM config_findings cf
        UNION ALL SELECT cm.finding_id, cm.finding_category, cm.investigation_priority, cm.title, cm.observation_status, cm.entity_type, cm.entity_id, cm.supporting_evidence, array_remove(cm.related_observations, NULL), cm.evidence_relationships, cm.possible_explanation, cm.investigation_steps, cm.diagnostic_functions, cm.known_limitations, cm.observed_at, cm.observation_start, cm.observation_end, cm.impact_metric_name, cm.impact_metric_value, cm.impact_metric_unit, cm.finding_kind FROM completeness_findings cm
    ),
    -- Deduplicate: one principal finding per finding_id; prefer higher priority
    deduped AS (
        SELECT DISTINCT ON (u.finding_id)
            u.*
        FROM unioned AS u
        ORDER BY u.finding_id, pg_slow_priority_rank(u.investigation_priority), u.title
    ),
    filtered AS (
        SELECT d.*
        FROM deduped AS d
        WHERE pg_slow_priority_passes(d.investigation_priority, v_min)
    ),
    with_empty AS (
        SELECT * FROM filtered
        UNION ALL
        SELECT e.*
        FROM empty_signal AS e
        WHERE NOT EXISTS (SELECT 1 FROM filtered)
    ),
    ordered AS (
        SELECT
            w.*,
            row_number() OVER (
                ORDER BY
                    pg_slow_priority_rank(w.investigation_priority),
                    CASE w.observation_status
                        WHEN 'DIRECTLY_OBSERVED' THEN 0
                        WHEN 'SUPPORTED_HYPOTHESIS' THEN 1
                        WHEN 'PARTIAL_EVIDENCE' THEN 2
                        WHEN 'INCOMPARABLE' THEN 3
                        WHEN 'OBSERVATION_INCOMPLETE' THEN 4
                        WHEN 'INSUFFICIENT_EVIDENCE' THEN 5
                        ELSE 6
                    END,
                    COALESCE(w.impact_metric_value, -1) DESC,
                    w.entity_id,
                    w.finding_id
            ) AS rn,
            count(*) OVER () AS total_n
        FROM with_empty AS w
    )
    SELECT
        o.finding_kind AS finding_id,
        o.finding_category,
        o.investigation_priority,
        o.title,
        o.observation_status,
        o.entity_type,
        o.entity_id,
        o.supporting_evidence,
        o.related_observations,
        o.evidence_relationships,
        o.possible_explanation,
        o.investigation_steps,
        o.diagnostic_functions,
        o.known_limitations,
        o.observed_at,
        o.observation_start,
        o.observation_end,
        o.impact_metric_name,
        o.impact_metric_value,
        o.impact_metric_unit,
        v_mode,
        v_scope,
        (o.total_n > v_limit) AS truncated
    FROM ordered AS o
    WHERE o.rn <= v_limit
    ORDER BY o.rn;
END;
$$;

COMMENT ON FUNCTION pg_slow_investigate(text, text, text, integer, text, text, text, text, boolean) IS
    'Unified investigation findings for incident/workload/maintenance/configuration/full modes; evidence-based, no remediation';

REVOKE ALL ON FUNCTION pg_slow_investigate(text, text, text, integer, text, text, text, text, boolean) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION pg_slow_investigate(text, text, text, integer, text, text, text, text, boolean) TO PUBLIC;

-- ---------------------------------------------------------------------------
-- Investigation summary
-- ---------------------------------------------------------------------------

CREATE FUNCTION pg_slow_investigation_summary(
    mode text DEFAULT 'incident',
    scope text DEFAULT 'current_database',
    min_priority text DEFAULT 'INFO',
    result_limit integer DEFAULT 50,
    baseline_start text DEFAULT NULL,
    baseline_end text DEFAULT NULL,
    current_start text DEFAULT NULL,
    current_end text DEFAULT NULL
)
RETURNS TABLE (
    investigation_timestamp timestamptz,
    investigation_mode text,
    database_scope text,
    observation_completeness text,
    principal_findings bigint,
    critical_findings bigint,
    high_findings bigint,
    medium_findings bigint,
    info_findings bigint,
    unsupported_observations bigint,
    incomplete_observations bigint,
    suppressed_duplicate_findings bigint,
    top_investigation_category text,
    observation_period text,
    truncation_status text,
    overall_status text
)
LANGUAGE plpgsql
STABLE
SET search_path FROM CURRENT
AS $$
#variable_conflict use_column
DECLARE
    v_mode text;
BEGIN
    v_mode := pg_slow_normalize_investigation_mode(mode);

    RETURN QUERY
    WITH
    findings AS MATERIALIZED (
        SELECT *
        FROM pg_slow_investigate(
            mode, scope, min_priority, result_limit,
            baseline_start, baseline_end, current_start, current_end,
            false
        )
    ),
    agg AS (
        SELECT
            count(*)::bigint AS principal_findings,
            count(*) FILTER (WHERE f.investigation_priority = 'CRITICAL')::bigint AS critical_findings,
            count(*) FILTER (WHERE f.investigation_priority = 'HIGH')::bigint AS high_findings,
            count(*) FILTER (WHERE f.investigation_priority = 'MEDIUM')::bigint AS medium_findings,
            count(*) FILTER (WHERE f.investigation_priority = 'INFO')::bigint AS info_findings,
            count(*) FILTER (WHERE f.observation_status IN ('INCOMPARABLE'))::bigint AS unsupported_observations,
            count(*) FILTER (WHERE f.observation_status IN (
                'OBSERVATION_INCOMPLETE', 'INSUFFICIENT_EVIDENCE', 'PARTIAL_EVIDENCE'
            ))::bigint AS incomplete_observations,
            bool_or(f.truncated) AS was_truncated,
            (
                SELECT f2.finding_category
                FROM findings f2
                WHERE f2.finding_id IS DISTINCT FROM 'NO_SIGNIFICANT_SIGNAL_OBSERVED'
                ORDER BY pg_slow_priority_rank(f2.investigation_priority),
                         COALESCE(f2.impact_metric_value, -1) DESC,
                         f2.finding_id
                LIMIT 1
            ) AS top_cat
        FROM findings AS f
    )
    SELECT
        pg_catalog.now(),
        v_mode,
        lower(btrim(scope)),
        CASE
            WHEN (SELECT incomplete_observations FROM agg) > 0
              OR (SELECT unsupported_observations FROM agg) > 0
                THEN 'PARTIAL'
            ELSE 'COMPLETE_FOR_SELECTED_MODE'
        END,
        (SELECT principal_findings FROM agg),
        (SELECT critical_findings FROM agg),
        (SELECT high_findings FROM agg),
        (SELECT medium_findings FROM agg),
        (SELECT info_findings FROM agg),
        (SELECT unsupported_observations FROM agg),
        (SELECT incomplete_observations FROM agg),
        -- Dedup is internal; principal rows are already collapsed. Report 0 unless
        -- multiple ROOT_BLOCKER ids collapsed — approximated as 0 for transparent API.
        0::bigint,
        COALESCE(
            (SELECT top_cat FROM agg),
            'NO_SIGNIFICANT_SIGNAL_OBSERVED'
        ),
        CASE
            WHEN baseline_start IS NOT NULL THEN
                format('historical:%s..%s vs %s..%s; live:point-in-time',
                       baseline_start, baseline_end, current_start, current_end)
            ELSE 'live:point-in-time; cumulative:stats-window'
        END,
        CASE WHEN (SELECT was_truncated FROM agg) THEN 'TRUNCATED' ELSE 'NOT_TRUNCATED' END,
        CASE
            WHEN EXISTS (
                SELECT 1 FROM findings f
                WHERE f.investigation_priority = 'CRITICAL'
                  AND f.finding_id IS DISTINCT FROM 'NO_SIGNIFICANT_SIGNAL_OBSERVED'
            ) THEN 'CRITICAL_SIGNALS_OBSERVED'
            WHEN EXISTS (
                SELECT 1 FROM findings f
                WHERE f.investigation_priority = 'HIGH'
                  AND f.finding_id IS DISTINCT FROM 'NO_SIGNIFICANT_SIGNAL_OBSERVED'
            ) THEN 'HIGH_PRIORITY_SIGNALS_OBSERVED'
            WHEN EXISTS (
                SELECT 1 FROM findings f
                WHERE f.investigation_priority = 'MEDIUM'
                  AND f.finding_id IS DISTINCT FROM 'NO_SIGNIFICANT_SIGNAL_OBSERVED'
            ) THEN 'MEDIUM_PRIORITY_SIGNALS_OBSERVED'
            ELSE 'NO_SIGNIFICANT_SIGNAL_OBSERVED'
        END;
END;
$$;

COMMENT ON FUNCTION pg_slow_investigation_summary(text, text, text, integer, text, text, text, text) IS
    'Compact investigation summary; never claims DATABASE_IS_HEALTHY';

REVOKE ALL ON FUNCTION pg_slow_investigation_summary(text, text, text, integer, text, text, text, text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION pg_slow_investigation_summary(text, text, text, integer, text, text, text, text) TO PUBLIC;

-- ---------------------------------------------------------------------------
-- JSON report
-- ---------------------------------------------------------------------------

CREATE FUNCTION pg_slow_report(
    mode text DEFAULT 'incident',
    scope text DEFAULT 'current_database',
    min_priority text DEFAULT 'INFO',
    result_limit integer DEFAULT 50,
    baseline_start text DEFAULT NULL,
    baseline_end text DEFAULT NULL,
    current_start text DEFAULT NULL,
    current_end text DEFAULT NULL,
    include_query_text boolean DEFAULT false
)
RETURNS jsonb
LANGUAGE plpgsql
STABLE
SET search_path FROM CURRENT
AS $$
#variable_conflict use_column
DECLARE
    v_mode text;
    v_summary record;
    v_findings jsonb;
BEGIN
    v_mode := pg_slow_normalize_investigation_mode(mode);

    SELECT * INTO v_summary
    FROM pg_slow_investigation_summary(
        mode, scope, min_priority, result_limit,
        baseline_start, baseline_end, current_start, current_end
    );

    SELECT COALESCE(jsonb_agg(to_jsonb(x) ORDER BY x.ord), '[]'::jsonb)
    INTO v_findings
    FROM (
        SELECT
            row_number() OVER () AS ord,
            f.finding_id AS id,
            f.finding_category AS category,
            f.investigation_priority AS priority,
            f.observation_status AS status,
            f.title,
            jsonb_build_object(
                'type', f.entity_type,
                'id', f.entity_id
            ) AS entity,
            f.supporting_evidence AS evidence,
            to_jsonb(f.related_observations) AS related_observations,
            to_jsonb(f.evidence_relationships) AS evidence_relationships,
            f.possible_explanation,
            f.investigation_steps,
            to_jsonb(f.diagnostic_functions) AS diagnostic_functions,
            f.known_limitations AS limitations,
            f.observed_at,
            f.observation_start,
            f.observation_end,
            f.impact_metric_name,
            f.impact_metric_value,
            f.impact_metric_unit
        FROM pg_slow_investigate(
            mode, scope, min_priority, result_limit,
            baseline_start, baseline_end, current_start, current_end,
            include_query_text
        ) AS f
    ) AS x;

    RETURN jsonb_build_object(
        'schema_version', '1.0',
        'extension_version', (
            SELECT extversion FROM pg_catalog.pg_extension WHERE extname = 'pg_slow'
        ),
        'postgres_version', current_setting('server_version'),
        'generated_at', pg_catalog.now(),
        'investigation_mode', v_mode,
        'scope', jsonb_build_object(
            'database_scope', lower(btrim(scope)),
            'database_name', pg_catalog.current_database()
        ),
        'observation_window', v_summary.observation_period,
        'completeness', v_summary.observation_completeness,
        'summary', jsonb_build_object(
            'overall_status', v_summary.overall_status,
            'principal_findings', v_summary.principal_findings,
            'critical_findings', v_summary.critical_findings,
            'high_findings', v_summary.high_findings,
            'medium_findings', v_summary.medium_findings,
            'info_findings', v_summary.info_findings,
            'unsupported_observations', v_summary.unsupported_observations,
            'incomplete_observations', v_summary.incomplete_observations,
            'suppressed_duplicate_findings', v_summary.suppressed_duplicate_findings,
            'top_investigation_category', v_summary.top_investigation_category,
            'truncation_status', v_summary.truncation_status
        ),
        'findings', v_findings,
        'limitations', jsonb_build_array(
            'Evidence correlation is not automatic root-cause analysis.',
            'Live observations and cumulative/historical counters describe different time windows unless proven otherwise.',
            'pg_slow never terminates sessions, changes configuration, drops indexes, or runs VACUUM/ANALYZE.',
            'Query text is omitted unless include_query_text is true and native privileges allow visibility.',
            'Absence of findings means NO_SIGNIFICANT_SIGNAL_OBSERVED, not DATABASE_IS_HEALTHY.'
        )
    );
END;
$$;

COMMENT ON FUNCTION pg_slow_report(text, text, text, integer, text, text, text, text, boolean) IS
    'Machine-readable JSONB investigation report (schema_version 1.0); bounded and deterministic';

REVOKE ALL ON FUNCTION pg_slow_report(text, text, text, integer, text, text, text, text, boolean) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION pg_slow_report(text, text, text, integer, text, text, text, text, boolean) TO PUBLIC;
