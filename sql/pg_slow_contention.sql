-- Regression tests for pg_slow 0.4.0 live contention APIs
-- Multi-session lock scenarios are covered by bench/run_contention_smoke.py
CREATE EXTENSION IF NOT EXISTS pg_stat_statements;
CREATE EXTENSION pg_slow;

SELECT extname, extversion
FROM pg_extension
WHERE extname = 'pg_slow';

-- Function shapes
SELECT
    p.proname,
    pg_get_function_identity_arguments(p.oid) AS args
FROM pg_proc p
JOIN pg_namespace n ON n.oid = p.pronamespace
JOIN pg_extension e ON e.extname = 'pg_slow' AND p.pronamespace = e.extnamespace
WHERE p.proname LIKE 'pg_slow_%'
  AND p.proname IN (
    'pg_slow_blocking',
    'pg_slow_blocking_tree',
    'pg_slow_root_blockers',
    'pg_slow_transactions',
    'pg_slow_vacuum_horizon',
    'pg_slow_waits',
    'pg_slow_connections',
    'pg_slow_incident',
    'pg_slow_activity_scope_ok',
    'pg_slow_relation_label'
  )
ORDER BY p.proname, args;

-- Invalid parameters
\set VERBOSITY terse
SELECT * FROM pg_slow_blocking('everywhere');
SELECT * FROM pg_slow_blocking_tree('current_database', 0);
SELECT * FROM pg_slow_blocking_tree('current_database', 100);
SELECT * FROM pg_slow_transactions(NULL);
SELECT * FROM pg_slow_vacuum_horizon(-1);
SELECT * FROM pg_slow_waits(NULL);
SELECT * FROM pg_slow_incident('nope');
\set VERBOSITY default

-- Empty contention graph (no fabricated locks)
SELECT count(*) = 0 AS no_blocking_edges
FROM pg_slow_blocking();

SELECT count(*) = 0 AS no_blocking_tree
FROM pg_slow_blocking_tree();

SELECT count(*) = 0 AS no_root_blockers
FROM pg_slow_root_blockers();

-- Incident with no lock contention should remain well-formed
SELECT count(*) = 1 AS incident_one_row
FROM pg_slow_incident();

SELECT
    analysis_scope = 'current_database' AS default_scope,
    blocking_relationships = 0 AS no_edges,
    blocked_sessions = 0 AS no_blocked,
    observation_status = 'POINT_IN_TIME' AS point_in_time,
    'NO_SIGNIFICANT_SIGNAL_OBSERVED' = ANY (signals)
        OR cardinality(signals) >= 1 AS has_signals
FROM pg_slow_incident();

SELECT count(*) = 1 AS incident_all_db
FROM pg_slow_incident('all_databases');

-- Waits / connections are always callable
SELECT count(*) >= 0 AS waits_ok
FROM pg_slow_waits();

SELECT count(*) >= 0 AS waits_all_ok
FROM pg_slow_waits('all_databases');

SELECT count(*) = 1 AS connections_one_row
FROM pg_slow_connections();

SELECT
    max_connections > 0 AS max_conn_pos,
    observed_client_backends >= 0 AS clients_nonneg,
    connection_utilization_pct >= 0 AS util_nonneg,
    nonclient_backends >= 0 AS nonclient_nonneg
FROM pg_slow_connections();

-- Transactions with a tiny threshold may include this backend's neighbors;
-- shape checks only (exclude self via API).
SELECT count(*) >= 0 AS tx_ok
FROM pg_slow_transactions(interval '0 seconds');

SELECT count(*) >= 0 AS tx_default_ok
FROM pg_slow_transactions();

-- Vacuum horizon with impossible threshold -> empty
SELECT count(*) = 0 AS vac_empty_high
FROM pg_slow_vacuum_horizon(2147483647);

SELECT count(*) >= 0 AS vac_ok
FROM pg_slow_vacuum_horizon(0);

-- Relation label: NULL for foreign/NULL inputs
SELECT pg_slow_relation_label(NULL, NULL) IS NULL AS rel_null;
SELECT pg_slow_activity_scope_ok(NULL, 'current_database') AS scope_null_ok;
SELECT pg_slow_activity_scope_ok(current_database(), 'current_database') AS scope_cur_ok;
SELECT NOT pg_slow_activity_scope_ok('no_such_db_zzz'::name, 'current_database') AS scope_other_filtered;
SELECT pg_slow_activity_scope_ok('no_such_db_zzz'::name, 'all_databases') AS scope_all_ok;

-- Backward compatibility: classic APIs still work after 0.4.0 install
SELECT count(*) >= 0 AS classic_ok FROM pg_slow(5, 1);
SELECT count(*) >= 0 AS diagnose_ok FROM pg_slow_diagnose(5);
SELECT tracked_entries >= 0 AS summary_ok FROM pg_slow_summary();
SELECT pg_slow_snapshot('contention_compat_snap') > 0 AS snap_ok;
SELECT snapshot_count >= 1 AS storage_ok FROM pg_slow_storage();
SELECT pg_slow_delete_snapshot('contention_compat_snap') > 0 AS snap_deleted;

-- SECURITY: no terminate/cancel wrappers shipped
SELECT count(*) = 0 AS no_terminate_wrappers
FROM pg_proc p
JOIN pg_namespace n ON n.oid = p.pronamespace
JOIN pg_extension e ON e.extname = 'pg_slow' AND p.pronamespace = e.extnamespace
WHERE p.proname ~* '(terminate|cancel|kill)';

-- Functions are INVOKER (not DEFINER)
SELECT count(*) = 0 AS no_security_definer
FROM pg_proc p
JOIN pg_namespace n ON n.oid = p.pronamespace
JOIN pg_extension e ON e.extname = 'pg_slow' AND p.pronamespace = e.extnamespace
WHERE p.proname LIKE 'pg_slow%'
  AND p.prosecdef;
