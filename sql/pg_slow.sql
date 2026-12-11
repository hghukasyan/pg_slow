-- Regression tests for pg_slow 1.0.1 (classic/extended APIs)
-- Requires: shared_preload_libraries = 'pg_stat_statements'
CREATE EXTENSION IF NOT EXISTS pg_stat_statements;
CREATE EXTENSION pg_slow;

-- ---------------------------------------------------------------------------
-- Extension creation / function shapes
-- ---------------------------------------------------------------------------
SELECT extname, extversion
FROM pg_extension
WHERE extname = 'pg_slow';

SELECT
    p.proname,
    pg_get_function_identity_arguments(p.oid) AS args
FROM pg_proc p
JOIN pg_namespace n ON n.oid = p.pronamespace
JOIN pg_extension e ON e.extname = 'pg_slow' AND p.pronamespace = e.extnamespace
WHERE p.proname IN (
        'pg_slow',
        'pg_slow_diagnose',
        'pg_slow_summary',
        'pg_slow_snapshot',
        'pg_slow_blocking',
        'pg_slow_incident',
        'pg_slow_structural_summary',
        'pg_slow_config_summary'
    )
ORDER BY p.proname, args;

-- ---------------------------------------------------------------------------
-- Empty / zero-eligible behavior
-- ---------------------------------------------------------------------------
SELECT pg_stat_statements_reset() IS NOT NULL AS stats_reset_ok;

SELECT count(*) AS zero_eligible_rows
FROM pg_slow(10, 1000000);

-- After reset, querying summary itself (and prior DDL) may leave entries.
-- Verify a single well-formed row with non-negative counters.
SELECT count(*) = 1 AS summary_one_row
FROM pg_slow_summary();

SELECT tracked_entries >= 0 AS entries_nonneg,
       total_calls >= 0 AS calls_nonneg,
       total_exec_time_ms >= 0 AS time_nonneg,
       top1_time_share_percent >= 0 AS top1_nonneg,
       top5_time_share_percent >= top1_time_share_percent AS top5_ge_top1,
       top10_time_share_percent >= top5_time_share_percent AS top10_ge_top5
FROM pg_slow_summary();

-- ---------------------------------------------------------------------------
-- Invalid parameters
-- ---------------------------------------------------------------------------
\set VERBOSITY terse
SELECT pg_slow(-1, 1, 'total');
SELECT pg_slow(1, -1, 'total');
SELECT pg_slow(1, 1, 'nope');
SELECT pg_slow(1, 1, 'total', 'everywhere');
SELECT pg_slow_diagnose(-1);
SELECT pg_slow_summary('nope');
\set VERBOSITY default

-- ---------------------------------------------------------------------------
-- Deterministic load
-- ---------------------------------------------------------------------------
SELECT pg_stat_statements_reset() IS NOT NULL AS stats_reset_ok;

CREATE TEMP TABLE pg_slow_a (x int);
CREATE TEMP TABLE pg_slow_b (x int);
INSERT INTO pg_slow_a VALUES (1);
INSERT INTO pg_slow_b VALUES (1);

SELECT count(*) FROM (SELECT pg_sleep(0.05) FROM pg_slow_a) s;
SELECT count(*) FROM (SELECT pg_sleep(0.05) FROM pg_slow_a) s;
SELECT count(*) FROM (SELECT pg_sleep(0.05) FROM pg_slow_a) s;
SELECT count(*) FROM (SELECT pg_sleep(0.05) FROM pg_slow_a) s;
SELECT count(*) FROM (SELECT pg_sleep(0.05) FROM pg_slow_a) s;

SELECT count(*) FROM (SELECT pg_sleep(0.01) FROM pg_slow_b) s;
SELECT count(*) FROM (SELECT pg_sleep(0.01) FROM pg_slow_b) s;
SELECT count(*) FROM (SELECT pg_sleep(0.01) FROM pg_slow_b) s;
SELECT count(*) FROM (SELECT pg_sleep(0.01) FROM pg_slow_b) s;
SELECT count(*) FROM (SELECT pg_sleep(0.01) FROM pg_slow_b) s;

SELECT 'x' AS pg_slow_noise;

-- ---------------------------------------------------------------------------
-- Classic API backward compatibility
-- ---------------------------------------------------------------------------
SELECT
    calls >= 5 AS meets_default_min_calls,
    total_exec_time_ms > 0 AS has_time,
    time_share_percent >= 0 AS nonneg_share,
    impact_score IN ('CRITICAL', 'HIGH', 'MEDIUM', 'LOW') AS valid_impact
FROM pg_slow()
WHERE query LIKE '%pg_slow_a%'
   OR query LIKE '%pg_slow_b%'
ORDER BY query;

SELECT count(*) AS custom_limit_rows
FROM pg_slow(1, 1);

SELECT count(*) AS noise_with_min_calls_5
FROM pg_slow(50, 5)
WHERE query LIKE '%pg_slow_noise%';

SELECT count(*) AS noise_with_min_calls_1
FROM pg_slow(50, 1)
WHERE query LIKE '%pg_slow_noise%';

SELECT
    (
        SELECT total_exec_time_ms
        FROM pg_slow(20, 5)
        WHERE query LIKE '%pg_slow_a%'
        LIMIT 1
    )
    >
    (
        SELECT total_exec_time_ms
        FROM pg_slow(20, 5)
        WHERE query LIKE '%pg_slow_b%'
        LIMIT 1
    ) AS heavy_has_more_total_time,
    (
        SELECT row_number
        FROM (
            SELECT
                query,
                row_number() OVER (ORDER BY total_exec_time_ms DESC) AS row_number
            FROM pg_slow(20, 5)
            WHERE query LIKE '%pg_slow_a%'
               OR query LIKE '%pg_slow_b%'
        ) r
        WHERE query LIKE '%pg_slow_a%'
        LIMIT 1
    ) = 1 AS heavy_ranks_first;

SELECT
    abs(sum(time_share_percent) - 100.0) < 0.2 AS shares_sum_near_100
FROM pg_slow(100, 5)
WHERE query LIKE '%pg_slow_a%'
   OR query LIKE '%pg_slow_b%';

SELECT
    time_share_percent >= 70 AS dominant_has_majority_share,
    impact_score = 'CRITICAL' AS dominant_is_critical
FROM pg_slow(20, 5)
WHERE query LIKE '%pg_slow_a%'
LIMIT 1;

SELECT
    time_share_percent >= 10 AND time_share_percent < 25 AS light_is_high,
    impact_score = 'HIGH' AS light_impact_high
FROM pg_slow(20, 5)
WHERE query LIKE '%pg_slow_b%'
LIMIT 1;

-- ---------------------------------------------------------------------------
-- Extended ranking: modes, scope, identity, metrics
-- ---------------------------------------------------------------------------
SELECT
    datname = current_database() AS scoped_to_current_db,
    queryid IS NOT NULL AS has_queryid,
    userid IS NOT NULL AS has_userid,
    toplevel IS NOT NULL AS has_toplevel,
    total_exec_time_ms > 0 AS has_total,
    mean_exec_time_ms > 0 AS has_mean,
    rows_per_call IS NOT NULL AS has_rows_per_call,
    stats_reset IS NOT NULL AS has_stats_reset
FROM pg_slow(20, 5, 'total')
WHERE query LIKE '%pg_slow_a%'
LIMIT 1;

SELECT count(*) >= 1 AS current_scope_has_rows
FROM pg_slow(100, 1, 'total', 'current_database')
WHERE datname = current_database();

SELECT bool_and(datname = current_database()) AS all_rows_current_db
FROM pg_slow(100, 1, 'total', 'current_database');

SELECT
    (SELECT query LIKE '%pg_slow_a%'
     FROM pg_slow(5, 5, 'total', 'current_database')
     LIMIT 1) AS total_ranks_heavy_first;

SELECT
    (SELECT mean_exec_time_ms > 0
     FROM pg_slow(5, 5, 'mean', 'current_database')
     WHERE query LIKE '%pg_slow_a%' OR query LIKE '%pg_slow_b%'
     LIMIT 1) AS mean_mode_ok;

SELECT
    (SELECT calls >= 5
     FROM pg_slow(5, 5, 'calls', 'current_database')
     WHERE query LIKE '%pg_slow_a%'
     LIMIT 1) AS calls_mode_ok;

SELECT count(*) > 0 AS max_mode_rows FROM pg_slow(3, 5, 'max');
SELECT count(*) > 0 AS io_mode_rows FROM pg_slow(3, 1, 'io');
SELECT count(*) > 0 AS temp_mode_rows FROM pg_slow(3, 1, 'temp');
SELECT count(*) > 0 AS wal_mode_rows FROM pg_slow(3, 1, 'wal');
SELECT count(*) > 0 AS variance_mode_rows FROM pg_slow(3, 5, 'variance');
SELECT count(*) > 0 AS planning_mode_rows FROM pg_slow(3, 1, 'planning');

-- Deterministic ordering: repeated calls return identical leading queryid
SELECT
    (SELECT queryid FROM pg_slow(1, 5, 'total') LIMIT 1)
    =
    (SELECT queryid FROM pg_slow(1, 5, 'total') LIMIT 1)
    AS deterministic_top_queryid;

-- Scoped shares remain positive and ordered by total time among fixtures
SELECT
    (
        SELECT time_share_percent
        FROM pg_slow(100, 5, 'total', 'current_database')
        WHERE query LIKE '%pg_slow_a%'
        LIMIT 1
    )
    >
    (
        SELECT time_share_percent
        FROM pg_slow(100, 5, 'total', 'current_database')
        WHERE query LIKE '%pg_slow_b%'
        LIMIT 1
    ) AS heavy_share_exceeds_light;

-- ---------------------------------------------------------------------------
-- Workload summary: weighted mean and top-N shares
-- ---------------------------------------------------------------------------
SELECT
    tracked_entries >= 2 AS has_entries,
    total_calls >= 10 AS has_calls,
    total_exec_time_ms > 0 AS has_exec_time,
    weighted_mean_exec_time_ms > 0 AS weighted_mean_positive,
    top1_time_share_percent > 0 AS has_top1,
    top5_time_share_percent >= top1_time_share_percent AS top5_ge_top1,
    top10_time_share_percent >= top5_time_share_percent AS top10_ge_top5,
    stats_reset IS NOT NULL AS summary_has_reset
FROM pg_slow_summary('current_database');

-- Weighted mean equals total_exec_time / total_calls for scoped data
SELECT
    abs(
        s.weighted_mean_exec_time_ms
        - (s.total_exec_time_ms / s.total_calls::double precision)
    ) < 0.0001 AS weighted_mean_matches_ratio
FROM pg_slow_summary('current_database') s
WHERE s.total_calls > 0;

-- ---------------------------------------------------------------------------
-- Diagnostics: signals present for dominant workload query
-- ---------------------------------------------------------------------------
SELECT
    'HIGH_WORKLOAD_IMPACT' = ANY (signals) AS has_workload_signal,
    observations LIKE 'share=%' AS has_observations,
    investigations LIKE '%HIGH_WORKLOAD_IMPACT%' AS has_investigation
FROM pg_slow_diagnose(20, 5, 'current_database')
WHERE query LIKE '%pg_slow_a%'
LIMIT 1;

-- Multiple signals possible (array may contain >1); cardinality well-formed
SELECT
    cardinality(signals) >= 1 AS at_least_one_signal
FROM pg_slow_diagnose(20, 1)
WHERE query LIKE '%pg_slow_a%'
LIMIT 1;

-- ---------------------------------------------------------------------------
-- Sole eligible statement => 100% CRITICAL (classic)
-- ---------------------------------------------------------------------------
SELECT pg_stat_statements_reset() IS NOT NULL AS stats_reset_ok;

CREATE TEMP TABLE pg_slow_solo (x int);
INSERT INTO pg_slow_solo VALUES (1);

SELECT count(*) FROM (SELECT pg_sleep(0.02) FROM pg_slow_solo) s;
SELECT count(*) FROM (SELECT pg_sleep(0.02) FROM pg_slow_solo) s;
SELECT count(*) FROM (SELECT pg_sleep(0.02) FROM pg_slow_solo) s;
SELECT count(*) FROM (SELECT pg_sleep(0.02) FROM pg_slow_solo) s;
SELECT count(*) FROM (SELECT pg_sleep(0.02) FROM pg_slow_solo) s;

SELECT
    time_share_percent = 100 AS sole_query_is_100_percent,
    impact_score = 'CRITICAL' AS sole_query_is_critical,
    calls = 5 AS sole_query_call_count
FROM pg_slow(5, 5)
WHERE query LIKE '%pg_slow_solo%'
LIMIT 1;

-- Other statements exist after reset; the sleep query should still dominate.
SELECT
    top1_time_share_percent > 50
    AND top1_time_share_percent <= 100 AS summary_top1_dominates
FROM pg_slow_summary()
WHERE tracked_entries >= 1;

-- Cleanup
DROP EXTENSION pg_slow;
