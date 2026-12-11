-- Deterministic snapshot / delta / regression tests for pg_slow 0.3.0
CREATE EXTENSION IF NOT EXISTS pg_stat_statements;
CREATE EXTENSION pg_slow;

SELECT extversion FROM pg_extension WHERE extname = 'pg_slow';

SELECT proname
FROM pg_proc p
JOIN pg_extension e ON e.extname = 'pg_slow' AND p.pronamespace = e.extnamespace
WHERE proname IN (
    'pg_slow_snapshot', 'pg_slow_snapshots', 'pg_slow_delete_snapshot',
    'pg_slow_delta', 'pg_slow_regressions', 'pg_slow_compare_summary',
    'pg_slow_storage', 'pg_slow_prune_snapshots'
)
ORDER BY 1;

SELECT c.relname,
       has_table_privilege('public', c.oid, 'SELECT') AS public_select
FROM pg_class c
JOIN pg_namespace n ON n.oid = c.relnamespace
JOIN pg_extension e ON e.extname = 'pg_slow' AND e.extnamespace = n.oid
WHERE c.relname IN ('pg_slow_snapshot', 'pg_slow_snapshot_stmt')
ORDER BY 1;

-- Empty / live snapshot
SELECT pg_stat_statements_reset() IS NOT NULL AS reset_ok;
SELECT pg_slow_snapshot('empty_snap') > 0 AS empty_snap_id_ok;
SELECT entry_count >= 0 AS empty_entry_count_ok
FROM pg_slow_snapshots()
WHERE snapshot_name = 'empty_snap';

\set VERBOSITY terse
SELECT pg_slow_snapshot('empty_snap');
SELECT pg_slow_snapshot('x', 'nope');
\set VERBOSITY default

SELECT pg_slow_delete_snapshot('empty_snap') > 0 AS deleted_empty;

-- ---------------------------------------------------------------------------
-- Synthetic fixtures
-- ---------------------------------------------------------------------------
SELECT pg_slow_write_gate_open();
INSERT INTO pg_slow_snapshot (
    snapshot_id, snapshot_name, captured_at_start, captured_at_end,
    scope, dbid, datname, stats_reset, dealloc, entry_count, created_by,
    created_by_oid, ownership_state, capture_consistent, capture_notes
) OVERRIDING SYSTEM VALUE VALUES
 (1001, 'b_start', '2026-01-01 00:00:00+00', '2026-01-01 00:00:00+00',
  'current_database', 1, 'fixture', '2026-01-01 00:00:00+00', 0, 2, current_user,
  pg_slow_effective_role_oid(), 'VERIFIED', true, NULL),
 (1002, 'b_end',   '2026-01-01 00:01:40+00', '2026-01-01 00:01:40+00',
  'current_database', 1, 'fixture', '2026-01-01 00:00:00+00', 0, 3, current_user,
  pg_slow_effective_role_oid(), 'VERIFIED', true, NULL),
 (1003, 'c_start', '2026-01-01 00:02:00+00', '2026-01-01 00:02:00+00',
  'current_database', 1, 'fixture', '2026-01-01 00:00:00+00', 0, 2, current_user,
  pg_slow_effective_role_oid(), 'VERIFIED', true, NULL),
 (1004, 'c_end',   '2026-01-01 00:03:40+00', '2026-01-01 00:03:40+00',
  'current_database', 1, 'fixture', '2026-01-01 00:00:00+00', 0, 3, current_user,
  pg_slow_effective_role_oid(), 'VERIFIED', true, NULL);

SELECT setval(pg_get_serial_sequence('pg_slow_snapshot', 'snapshot_id'), 2000) > 0 AS seq_ok;

INSERT INTO pg_slow_snapshot_stmt VALUES
(1001, 1, 10, 101, true, 'SELECT stable', 100, 1000, 10, 100, 1000, 500, 50, 0, 0, 0, 0, 0, 0),
(1001, 1, 10, 102, true, 'SELECT latency', 100, 1000, 10, 100, 1000, 500, 50, 0, 0, 0, 0, 0, 0),
(1002, 1, 10, 101, true, 'SELECT stable', 200, 2000, 20, 200, 2000, 1000, 100, 0, 0, 0, 0, 0, 0),
(1002, 1, 10, 102, true, 'SELECT latency', 200, 2000, 20, 200, 2000, 1000, 100, 0, 0, 0, 0, 0, 0),
(1002, 1, 10, 103, true, 'SELECT newish', 50, 500, 5, 50, 500, 100, 20, 0, 0, 0, 0, 0, 0),
(1003, 1, 10, 101, true, 'SELECT stable', 300, 3000, 30, 300, 3000, 1500, 150, 0, 0, 0, 0, 0, 0),
(1003, 1, 10, 102, true, 'SELECT latency', 300, 3000, 30, 300, 3000, 1500, 150, 0, 0, 0, 0, 0, 0),
(1004, 1, 10, 101, true, 'SELECT stable', 400, 4000, 40, 400, 4000, 2000, 200, 0, 0, 0, 0, 0, 0),
(1004, 1, 10, 102, true, 'SELECT latency', 400, 8000, 40, 400, 4000, 2000, 800, 0, 0, 10, 10, 0, 0),
(1004, 1, 10, 104, true, 'SELECT brand_new', 80, 800, 8, 80, 800, 100, 20, 0, 0, 0, 0, 0, 0);

SELECT
    status,
    delta_calls,
    round(interval_mean_exec_time_ms::numeric, 1) AS mean_ms,
    round(calls_per_sec::numeric, 1) AS cps
FROM pg_slow_delta('b_start', 'b_end', 50)
WHERE queryid = 101;

SELECT
    status,
    delta_calls,
    round(interval_mean_exec_time_ms::numeric, 1) AS mean_ms
FROM pg_slow_delta('c_start', 'c_end', 50)
WHERE queryid = 101;

SELECT
    status,
    delta_calls,
    round(interval_mean_exec_time_ms::numeric, 1) AS mean_ms
FROM pg_slow_delta('c_start', 'c_end', 50)
WHERE queryid = 102;

SELECT status, queryid
FROM pg_slow_delta('b_start', 'b_end', 50)
WHERE queryid = 103;

SELECT comparison_status, queryid, classifications
FROM pg_slow_regressions('b_start', 'b_end', 'c_start', 'c_end', 50, 20, 0.20, 1.0)
WHERE queryid = 103;

SELECT
    queryid,
    comparison_status,
    classifications,
    round(baseline_mean_exec_time_ms::numeric, 1) AS b_mean,
    round(current_mean_exec_time_ms::numeric, 1) AS c_mean,
    round(estimated_latency_impact_ms::numeric, 1) AS impact
FROM pg_slow_regressions('b_start', 'b_end', 'c_start', 'c_end', 50, 20, 0.20, 1.0)
WHERE queryid IN (101, 102, 104)
ORDER BY queryid;

-- Volume increase, stable latency
INSERT INTO pg_slow_snapshot (
    snapshot_id, snapshot_name, captured_at_start, captured_at_end,
    scope, dbid, datname, stats_reset, dealloc, entry_count, created_by,
    created_by_oid, ownership_state, capture_consistent, capture_notes
) OVERRIDING SYSTEM VALUE VALUES
 (1005, 'v_b_start', '2026-01-01 00:04:00+00', '2026-01-01 00:04:00+00',
  'current_database', 1, 'fixture', '2026-01-01 00:00:00+00', 0, 1, current_user, pg_slow_effective_role_oid(), 'VERIFIED', true, NULL),
 (1006, 'v_b_end', '2026-01-01 00:05:40+00', '2026-01-01 00:05:40+00',
  'current_database', 1, 'fixture', '2026-01-01 00:00:00+00', 0, 1, current_user, pg_slow_effective_role_oid(), 'VERIFIED', true, NULL),
 (1007, 'v_c_start', '2026-01-01 00:06:00+00', '2026-01-01 00:06:00+00',
  'current_database', 1, 'fixture', '2026-01-01 00:00:00+00', 0, 1, current_user, pg_slow_effective_role_oid(), 'VERIFIED', true, NULL),
 (1008, 'v_c_end', '2026-01-01 00:07:40+00', '2026-01-01 00:07:40+00',
  'current_database', 1, 'fixture', '2026-01-01 00:00:00+00', 0, 1, current_user, pg_slow_effective_role_oid(), 'VERIFIED', true, NULL);

INSERT INTO pg_slow_snapshot_stmt VALUES
(1005, 1, 10, 201, true, 'SELECT volume', 100, 1000, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0),
(1006, 1, 10, 201, true, 'SELECT volume', 200, 2000, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0),
(1007, 1, 10, 201, true, 'SELECT volume', 300, 3000, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0),
(1008, 1, 10, 201, true, 'SELECT volume', 500, 5000, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0);

SELECT
    queryid,
    classifications,
    round(baseline_calls_per_sec::numeric, 2) AS b_cps,
    round(current_calls_per_sec::numeric, 2) AS c_cps,
    round(baseline_mean_exec_time_ms::numeric, 1) AS b_mean,
    round(current_mean_exec_time_ms::numeric, 1) AS c_mean
FROM pg_slow_regressions('v_b_start', 'v_b_end', 'v_c_start', 'v_c_end', 10, 20, 0.20, 1.0)
WHERE queryid = 201;

-- Counter decrease => COUNTER_RESET
INSERT INTO pg_slow_snapshot (
    snapshot_id, snapshot_name, captured_at_start, captured_at_end,
    scope, dbid, datname, stats_reset, dealloc, entry_count, created_by,
    created_by_oid, ownership_state, capture_consistent, capture_notes
) OVERRIDING SYSTEM VALUE VALUES
 (1010, 'r_start', '2026-01-01 00:08:00+00', '2026-01-01 00:08:00+00',
  'current_database', 1, 'fixture', '2026-01-01 00:00:00+00', 0, 1, current_user, pg_slow_effective_role_oid(), 'VERIFIED', true, NULL),
 (1011, 'r_end', '2026-01-01 00:08:10+00', '2026-01-01 00:08:10+00',
  'current_database', 1, 'fixture', '2026-01-01 00:00:00+00', 0, 1, current_user, pg_slow_effective_role_oid(), 'VERIFIED', true, NULL);
INSERT INTO pg_slow_snapshot_stmt VALUES
(1010, 1, 10, 301, true, 'SELECT reset', 100, 1000, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0),
(1011, 1, 10, 301, true, 'SELECT reset', 40, 400, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0);

SELECT status, delta_calls
FROM pg_slow_delta('r_start', 'r_end', 10)
WHERE queryid = 301;

-- Global stats_reset change
INSERT INTO pg_slow_snapshot (
    snapshot_id, snapshot_name, captured_at_start, captured_at_end,
    scope, dbid, datname, stats_reset, dealloc, entry_count, created_by,
    created_by_oid, ownership_state, capture_consistent, capture_notes
) OVERRIDING SYSTEM VALUE VALUES
 (1012, 'g_start', '2026-01-01 00:09:00+00', '2026-01-01 00:09:00+00',
  'current_database', 1, 'fixture', '2026-01-01 00:00:00+00', 0, 1, current_user, pg_slow_effective_role_oid(), 'VERIFIED', true, NULL),
 (1013, 'g_end', '2026-01-01 00:09:10+00', '2026-01-01 00:09:10+00',
  'current_database', 1, 'fixture', '2026-01-01 00:09:05+00', 0, 1, current_user, pg_slow_effective_role_oid(), 'VERIFIED', true, NULL);
INSERT INTO pg_slow_snapshot_stmt VALUES
(1012, 1, 10, 401, true, 'SELECT global', 10, 100, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0),
(1013, 1, 10, 401, true, 'SELECT global', 20, 200, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0);

SELECT status FROM pg_slow_delta('g_start', 'g_end', 10) WHERE queryid = 401;

-- Dealloc increase => UNCERTAIN for NEW/MISSING
INSERT INTO pg_slow_snapshot (
    snapshot_id, snapshot_name, captured_at_start, captured_at_end,
    scope, dbid, datname, stats_reset, dealloc, entry_count, created_by,
    created_by_oid, ownership_state, capture_consistent, capture_notes
) OVERRIDING SYSTEM VALUE VALUES
 (1014, 'd_start', '2026-01-01 00:10:00+00', '2026-01-01 00:10:00+00',
  'current_database', 1, 'fixture', '2026-01-01 00:00:00+00', 1, 1, current_user, pg_slow_effective_role_oid(), 'VERIFIED', true, NULL),
 (1015, 'd_end', '2026-01-01 00:10:10+00', '2026-01-01 00:10:10+00',
  'current_database', 1, 'fixture', '2026-01-01 00:00:00+00', 5, 1, current_user, pg_slow_effective_role_oid(), 'VERIFIED', true, NULL);
INSERT INTO pg_slow_snapshot_stmt VALUES
(1014, 1, 10, 501, true, 'SELECT old', 10, 100, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0),
(1015, 1, 10, 502, true, 'SELECT maybe_new', 10, 100, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0);

SELECT queryid, status
FROM pg_slow_delta('d_start', 'd_end', 10)
ORDER BY queryid;

SELECT pg_slow_write_gate_close();

\set VERBOSITY terse
SELECT count(*) FROM pg_slow_delta('b_end', 'b_start', 5);
\set VERBOSITY default

SELECT
    comparable_statements >= 1 AS has_comparable,
    regressions >= 1 AS has_regression,
    newly_observed >= 0 AS has_new_count,
    missing_entries >= 0 AS has_missing_count,
    estimated_latency_impact_ms IS NOT NULL AS has_impact
FROM pg_slow_compare_summary('b_start', 'b_end', 'c_start', 'c_end');

SELECT snapshot_count >= 1 AS has_snaps,
       statement_row_count >= 1 AS has_rows,
       total_bytes > 0 AS has_bytes
FROM pg_slow_storage();

SELECT deleted_count, dry_run_mode
FROM pg_slow_prune_snapshots(1000, true);

SELECT pg_slow_snapshot(NULL, 'current_database') > 0 AS anon_snap_ok;

-- Unauthorized table access
CREATE ROLE slow_unpriv LOGIN;
\set VERBOSITY terse
SET ROLE slow_unpriv;
SELECT count(*) FROM pg_slow_snapshot;
RESET ROLE;
\set VERBOSITY default
DROP ROLE slow_unpriv;

SELECT deleted_count >= 1 AS pruned_all
FROM pg_slow_prune_snapshots(0, false);

SELECT count(*) >= 0 AS classic_ok FROM pg_slow(5, 1);
SELECT tracked_entries >= 0 AS summary_ok FROM pg_slow_summary();

DROP EXTENSION pg_slow;
