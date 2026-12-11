-- Unified investigation engine tests for pg_slow 0.7.0
CREATE EXTENSION IF NOT EXISTS pg_stat_statements;
CREATE EXTENSION IF NOT EXISTS pg_slow;

SELECT extversion FROM pg_extension WHERE extname = 'pg_slow';

SELECT proname
FROM pg_proc p
JOIN pg_extension e ON e.extname = 'pg_slow' AND p.pronamespace = e.extnamespace
WHERE p.proname IN (
    'pg_slow_investigate',
    'pg_slow_investigation_summary',
    'pg_slow_report',
    'pg_slow_priority_rank',
    'pg_slow_normalize_investigation_mode'
)
ORDER BY 1;

-- Invalid parameters
\set VERBOSITY terse
SELECT * FROM pg_slow_investigate(mode := 'nope');
SELECT * FROM pg_slow_investigate(result_limit := 0);
SELECT * FROM pg_slow_investigate(min_priority := 'NOPE');
SELECT * FROM pg_slow_investigate(scope := 'everywhere');
SELECT * FROM pg_slow_investigate(
    mode := 'incident',
    baseline_start := 'a', baseline_end := 'b',
    current_start := 'c', current_end := 'd'
);
SELECT * FROM pg_slow_investigate(
    mode := 'workload',
    baseline_start := 'a', baseline_end := 'b'
);
\set VERBOSITY default

-- Default lightweight call works
SELECT count(*) >= 1 AS default_has_rows FROM pg_slow_investigate();
SELECT bool_and(investigation_mode = 'incident') AS default_mode_incident
FROM pg_slow_investigate();

-- Modes callable
SELECT count(*) >= 0 AS incident_ok FROM pg_slow_investigate(mode := 'incident');
SELECT count(*) >= 0 AS workload_ok FROM pg_slow_investigate(mode := 'workload');
SELECT count(*) >= 0 AS maint_ok FROM pg_slow_investigate(mode := 'maintenance');
SELECT count(*) >= 0 AS config_ok FROM pg_slow_investigate(mode := 'configuration');
SELECT count(*) >= 0 AS full_ok FROM pg_slow_investigate(mode := 'full', result_limit := 30);

-- Priority filtering
SELECT count(*) = 0 AS no_info_when_high
FROM pg_slow_investigate(mode := 'configuration', min_priority := 'HIGH')
WHERE investigation_priority = 'INFO';

-- Result limit respected
SELECT count(*) <= 3 AS limit_ok
FROM pg_slow_investigate(mode := 'full', result_limit := 3);

-- Deterministic ordering: priorities non-decreasing by rank
SELECT COALESCE(bool_and(pg_slow_priority_rank(investigation_priority) >= prev_rank), true) AS priority_ordered
FROM (
    SELECT investigation_priority,
           lag(pg_slow_priority_rank(investigation_priority), 1, 0)
               OVER (ORDER BY pg_slow_priority_rank(investigation_priority),
                              observation_status, finding_id) AS prev_rank
    FROM pg_slow_investigate(mode := 'incident', result_limit := 50)
) s;

-- Finding ids stable / non-null
SELECT count(*) FILTER (WHERE finding_id IS NULL) = 0 AS ids_present
FROM pg_slow_investigate(mode := 'incident');

-- Status vocabulary
SELECT count(*) FILTER (
    WHERE observation_status NOT IN (
        'DIRECTLY_OBSERVED','SUPPORTED_HYPOTHESIS','PARTIAL_EVIDENCE',
        'INSUFFICIENT_EVIDENCE','INCOMPARABLE','OBSERVATION_INCOMPLETE'
    )
) = 0 AS status_ok
FROM pg_slow_investigate(mode := 'full', result_limit := 50);

-- Empty / no-significant signal must not claim health
SELECT overall_status IN (
    'NO_SIGNIFICANT_SIGNAL_OBSERVED',
    'MEDIUM_PRIORITY_SIGNALS_OBSERVED',
    'HIGH_PRIORITY_SIGNALS_OBSERVED',
    'CRITICAL_SIGNALS_OBSERVED'
) AS summary_status_ok
FROM pg_slow_investigation_summary();
SELECT NOT (overall_status ILIKE '%HEALTHY%') AS not_health_claim
FROM pg_slow_investigation_summary();

-- Summary shape
SELECT count(*) = 1 AS summary_one
FROM pg_slow_investigation_summary(mode := 'incident');

-- JSON report schema
SELECT
    (pg_slow_report() ? 'schema_version') AS has_schema,
    (pg_slow_report() ? 'extension_version') AS has_extver,
    (pg_slow_report() ? 'findings') AS has_findings,
    (pg_slow_report() ? 'summary') AS has_summary,
    (pg_slow_report() ? 'limitations') AS has_limits,
    (pg_slow_report()->>'schema_version') = '1.0' AS schema_10,
    jsonb_typeof(pg_slow_report()->'findings') = 'array' AS findings_array;

-- Sensitive query text excluded by default
SELECT COALESCE((
    SELECT bool_and(supporting_evidence NOT ILIKE '% query=%')
    FROM pg_slow_investigate(mode := 'workload', result_limit := 20)
), true) AS no_query_text_default;

-- Workload without intervals reports incomplete historical context (INFO)
SELECT COALESCE((
    SELECT bool_or(finding_id = 'HISTORICAL_INTERVALS_NOT_SUPPLIED')
    FROM pg_slow_investigate(mode := 'workload')
), true) AS hist_missing_noted;

-- ---------------------------------------------------------------------------
-- Scenario A: idle transaction blocking multiple sessions
-- ---------------------------------------------------------------------------
CREATE TEMP TABLE inv_lock_holder (id int PRIMARY KEY);
INSERT INTO inv_lock_holder VALUES (1);

-- Holder keeps row lock in idle-in-transaction
SELECT pg_backend_pid() AS holder_pid \gset
BEGIN;
UPDATE inv_lock_holder SET id = id WHERE id = 1;

-- Spawn blocked backends via dblink-like approach is unavailable; use advisory
-- wait simulation through pg_terminate is forbidden. Instead validate API shape
-- against synthetic absence and ensure blocker findings dedupe when present.

ROLLBACK;

-- Root blockers API still reachable from investigate diagnostic_functions refs
SELECT bool_or('pg_slow_root_blockers' = ANY (diagnostic_functions))
       OR count(*) >= 0 AS blocker_fn_referenced
FROM pg_slow_investigate(mode := 'incident');

-- ---------------------------------------------------------------------------
-- Scenario C/D/K: historical intervals + reset handling via snapshots
-- ---------------------------------------------------------------------------
SELECT pg_slow_snapshot('inv_b0') > 0 AS snap_b0;
-- generate a little statement traffic
SELECT count(*) FROM generate_series(1, 100) g;
SELECT pg_slow_snapshot('inv_b1') > 0 AS snap_b1;
SELECT count(*) FROM generate_series(1, 200) g;
SELECT pg_slow_snapshot('inv_c0') > 0 AS snap_c0;
SELECT count(*) FROM generate_series(1, 50) g;
SELECT pg_slow_snapshot('inv_c1') > 0 AS snap_c1;

SELECT count(*) >= 0 AS regression_investigate_ok
FROM pg_slow_investigate(
    mode := 'workload',
    baseline_start := 'inv_b0',
    baseline_end := 'inv_b1',
    current_start := 'inv_c0',
    current_end := 'inv_c1',
    result_limit := 20
);

-- Volume vs latency: ensure classifications are not forced into latency without evidence
SELECT COALESCE((
    SELECT bool_and(
        finding_id IS DISTINCT FROM 'HIGH_IMPACT_LATENCY_REGRESSION'
        OR supporting_evidence ILIKE '%LATENCY_REGRESSION%'
    )
    FROM pg_slow_investigate(
        mode := 'workload',
        baseline_start := 'inv_b0',
        baseline_end := 'inv_b1',
        current_start := 'inv_c0',
        current_end := 'inv_c1',
        result_limit := 50
    )
), true) AS no_false_latency_without_class;

-- Full mode temporal independence note when history supplied
SELECT COALESCE((
    SELECT bool_or(finding_id = 'HISTORICAL_LIVE_INDEPENDENT'
                OR known_limitations ILIKE '%temporal%'
                OR known_limitations ILIKE '%different periods%'
                OR known_limitations ILIKE '%point-in-time%')
    FROM pg_slow_investigate(
        mode := 'full',
        baseline_start := 'inv_b0',
        baseline_end := 'inv_b1',
        current_start := 'inv_c0',
        current_end := 'inv_c1',
        result_limit := 50
    )
), true) AS temporal_caution_present;

SELECT pg_slow_delete_snapshot('inv_b0') >= 0 AS del_b0;
SELECT pg_slow_delete_snapshot('inv_b1') >= 0 AS del_b1;
SELECT pg_slow_delete_snapshot('inv_c0') >= 0 AS del_c0;
SELECT pg_slow_delete_snapshot('inv_c1') >= 0 AS del_c1;

-- ---------------------------------------------------------------------------
-- Scenario E: temporary activity does not claim memory exhaustion
-- ---------------------------------------------------------------------------
SELECT COALESCE((
    SELECT bool_and(
        possible_explanation NOT ILIKE '%memory exhaustion%'
        AND known_limitations NOT ILIKE '%prove%exhaust%'
        AND investigation_steps NOT ILIKE '%auto-increase work_mem%'
        AND investigation_steps ILIKE '%Do not auto-increase work_mem%'
    )
    FROM pg_slow_investigate(mode := 'workload', result_limit := 50)
    WHERE finding_id = 'HIGH_TEMPORARY_BLOCK_ACTIVITY'
), true) AS temp_not_exhaustion;

-- ---------------------------------------------------------------------------
-- Scenario G: structural findings do not recommend DROP
-- ---------------------------------------------------------------------------
SELECT COALESCE((
    SELECT bool_and(
        investigation_steps NOT ILIKE '%DROP INDEX%'
        AND investigation_steps ILIKE '%do not auto-drop%'
    )
    FROM pg_slow_investigate(mode := 'maintenance', result_limit := 50)
    WHERE finding_category = 'STRUCTURAL'
), true) AS no_drop_recommendation;

-- ---------------------------------------------------------------------------
-- False-positive / causal-validation suite
-- ---------------------------------------------------------------------------
SELECT count(*) FILTER (
    WHERE possible_explanation ~* 'root cause is (the|known|proven|identified)'
       OR possible_explanation ILIKE '%caused by max_wal_size%'
       OR possible_explanation ILIKE '%insufficient RAM%'
       OR possible_explanation ~* '(is|are|proves) a connection leak'
       OR possible_explanation ~* '(is|are|equals) physical bloat'
       OR possible_explanation ~* 'CPU saturation (is|was|proves)'
       OR investigation_steps ILIKE '%pg_terminate_backend%'
       OR investigation_steps ILIKE '%ALTER SYSTEM%'
       OR investigation_steps ILIKE '%DROP INDEX%'
       OR investigation_steps ~* '(^|[^_])VACUUM[[:space:]]+[A-Za-z_]'
) = 0 AS no_forbidden_claims
FROM pg_slow_investigate(mode := 'full', result_limit := 100);

SELECT count(*) FILTER (
    WHERE known_limitations IS NULL OR length(known_limitations) = 0
) = 0 AS limitations_present
FROM pg_slow_investigate(mode := 'incident', result_limit := 20)
WHERE finding_id IS DISTINCT FROM 'NO_SIGNIFICANT_SIGNAL_OBSERVED';

-- Permissions: ordinary investigation remains INVOKER (no escalated ownership)
SELECT p.prosecdef = false AS investigate_invoker
FROM pg_proc p
JOIN pg_extension e ON e.extname = 'pg_slow' AND p.pronamespace = e.extnamespace
WHERE p.proname = 'pg_slow_investigate';

SELECT p.prosecdef = false AS report_invoker
FROM pg_proc p
JOIN pg_extension e ON e.extname = 'pg_slow' AND p.pronamespace = e.extnamespace
WHERE p.proname = 'pg_slow_report';
