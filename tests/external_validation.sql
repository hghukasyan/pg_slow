-- Independent checks against native PostgreSQL catalogs (not pg_slow classifiers).
-- Run after CREATE EXTENSION pg_slow;

-- Ranking: top queryid by total_exec_time should match direct PSS ordering
WITH native AS (
    SELECT queryid
    FROM pg_stat_statements
    WHERE dbid = (SELECT oid FROM pg_database WHERE datname = current_database())
      AND queryid IS NOT NULL
    ORDER BY total_exec_time DESC NULLS LAST
    LIMIT 1
),
ranked AS (
    SELECT queryid
    FROM pg_slow(5, 1, 'total', 'current_database')
    LIMIT 1
)
SELECT
    (SELECT queryid FROM native) IS NOT DISTINCT FROM (SELECT queryid FROM ranked)
        OR (SELECT count(*) FROM native) = 0
    AS ranking_matches_pss_or_empty;

-- Blocking edges ⊆ pg_blocking_pids relationships
SELECT NOT EXISTS (
    SELECT 1
    FROM pg_slow_blocking('current_database') b
    WHERE b.blocked_pid IS NOT NULL
      AND b.blocking_pid IS NOT NULL
      AND b.blocking_pid <> 0
      AND NOT (b.blocking_pid = ANY (pg_blocking_pids(b.blocked_pid)))
) AS blocking_subseteq_native;

-- Index inventory ⊆ pg_index/pg_class
SELECT NOT EXISTS (
    SELECT 1
    FROM pg_slow_indexes(NULL, NULL, 0, 20, false) i
    WHERE NOT EXISTS (
        SELECT 1
        FROM pg_catalog.pg_class c
        JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace
        WHERE n.nspname = i.nspname
          AND c.relname = i.indexrelname
          AND c.relkind = 'i'
    )
) AS indexes_exist_in_catalog;

-- Config allowlisted names exist in pg_settings when reported
SELECT NOT EXISTS (
    SELECT 1
    FROM pg_slow_config(NULL, NULL, false, false, 20) c
    WHERE c.name IS NOT NULL
      AND NOT EXISTS (SELECT 1 FROM pg_settings s WHERE s.name = c.name)
) AS config_names_in_pg_settings;

-- Snapshot arithmetic: VALID means use delta_calls/delta_time; never negative VALID calls
SELECT pg_slow_snapshot('ext_a') > 0 AS snap_a;
SELECT pg_slow_snapshot('ext_b') > 0 AS snap_b;
SELECT COALESCE(bool_and(NOT (status = 'VALID' AND delta_calls < 0)), true) AS no_negative_valid_deltas
FROM pg_slow_delta('ext_a', 'ext_b', 50);
SELECT COALESCE(bool_and(
    status IS DISTINCT FROM 'VALID'
    OR delta_calls = 0
    OR interval_mean_exec_time_ms IS NOT DISTINCT FROM (
        delta_total_exec_time_ms / NULLIF(delta_calls, 0)::double precision
    )
), true) AS valid_means_from_deltas
FROM pg_slow_delta('ext_a', 'ext_b', 50);
SELECT pg_slow_delete_snapshot('ext_a') > 0 AND pg_slow_delete_snapshot('ext_b') > 0 AS cleaned;
