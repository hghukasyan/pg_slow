-- Independent numerical / catalog correctness fixtures (not circular on pg_slow helpers).
CREATE EXTENSION IF NOT EXISTS pg_stat_statements;
CREATE EXTENSION IF NOT EXISTS pg_slow;

-- 1) Weighted mean: independently compute sum(total)/sum(calls) vs pg_slow_summary
WITH native AS (
    SELECT
        COALESCE(SUM(total_exec_time), 0) AS tot,
        COALESCE(SUM(calls), 0) AS calls
    FROM pg_stat_statements
    WHERE dbid = (SELECT oid FROM pg_database WHERE datname = current_database())
),
summary AS (
    SELECT weighted_mean_exec_time_ms AS mean_ms, total_calls
    FROM pg_slow_summary('current_database')
)
SELECT
    CASE
        WHEN n.calls = 0 THEN s.mean_ms IS NULL OR s.total_calls = 0
        ELSE abs(s.mean_ms - (n.tot / n.calls::double precision)) < 0.01
    END AS weighted_mean_matches_native
FROM native n CROSS JOIN summary s;

-- 2) safe_ratio / division: never invent zeros from NULL denom via public ranking share
SELECT NOT EXISTS (
    SELECT 1 FROM pg_slow(20, 1, 'total', 'current_database') r
    WHERE r.time_share_percent < 0 OR r.time_share_percent > 100.0001
) AS share_percent_in_range;

-- 3) Snapshot delta identity: fixture with forced known counters via two captures
SELECT pg_slow_snapshot('ic_a') > 0 AS snap_a;
-- generate a tiny amount of statement activity
SELECT count(*) FROM generate_series(1, 3) g WHERE g = g;
SELECT pg_slow_snapshot('ic_b') > 0 AS snap_b;

SELECT NOT EXISTS (
    SELECT 1
    FROM pg_slow_delta('ic_a', 'ic_b', 1000) d
    WHERE d.status = 'VALID'
      AND d.delta_calls < 0
) AS no_negative_valid_calls;

SELECT NOT EXISTS (
    SELECT 1
    FROM pg_slow_delta('ic_a', 'ic_b', 1000) d
    WHERE d.status = 'VALID'
      AND d.delta_calls > 0
      AND d.interval_mean_exec_time_ms IS DISTINCT FROM (
            d.delta_total_exec_time_ms / d.delta_calls::double precision
        )
) AS interval_mean_from_delta_not_cumulative_means;

-- 4) Table stats ⊆ pg_stat_user_tables identities
SELECT NOT EXISTS (
    SELECT 1
    FROM pg_slow_tables(NULL, 50, false) t
    WHERE NOT EXISTS (
        SELECT 1 FROM pg_stat_user_tables u
        WHERE u.schemaname = t.nspname AND u.relname = t.relname
    )
) AS tables_subseteq_pg_stat_user_tables;

-- 5) Settings allowlist ⊆ pg_settings
SELECT NOT EXISTS (
    SELECT 1 FROM pg_slow_config(NULL, NULL, false, false, 100) c
    WHERE c.name IS NOT NULL
      AND NOT EXISTS (SELECT 1 FROM pg_settings s WHERE s.name = c.name)
) AS config_subseteq_pg_settings;

-- 6) JSON report required fields + schema_version
SELECT
    (r ? 'schema_version')
    AND (r->>'schema_version') = '1.0'
    AND (r ? 'extension_version')
    AND (r ? 'findings')
    AND (r ? 'summary')
    AND (r ? 'limitations')
    AND jsonb_typeof(r->'findings') = 'array'
AS report_contract_ok
FROM (SELECT pg_slow_report(result_limit => 10) AS r) x;

-- 7) Overall status must never assert DATABASE_IS_HEALTHY
SELECT (pg_slow_report(result_limit => 5)->'summary'->>'overall_status')
    IS DISTINCT FROM 'DATABASE_IS_HEALTHY'
AS overall_status_never_healthy;

SELECT pg_slow_delete_snapshot('ic_a') > 0 AND pg_slow_delete_snapshot('ic_b') > 0 AS cleaned;
