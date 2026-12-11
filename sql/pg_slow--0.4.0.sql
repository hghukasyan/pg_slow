/* pg_slow--0.4.0.sql - includes 0.3.0 APIs plus live contention diagnostics */
/* pg_slow--0.3.0.sql
 *
 * Copyright 2026 The pg_slow Contributors
 *
 * Licensed under the Apache License, Version 2.0 (the "License");
 * you may not use this file except in compliance with the License.
 * You may obtain a copy of the License at
 *
 *     http://www.apache.org/licenses/LICENSE-2.0
 *
 * Unless required by applicable law or agreed to in writing, software
 * distributed under the License is distributed on an "AS IS" BASIS,
 * WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
 * See the License for the specific language governing permissions and
 * limitations under the License.
 *
 * Query identity: each pg_stat_statements entry is identified by
 * (dbid, userid, queryid, toplevel). queryid alone is not globally unique.
 *
 * Classic pg_slow(limit, min_calls) preserves 0.1.0 behavior: all databases,
 * rank by total execution time. Extended APIs default to current_database.
 *
 * Functions are SECURITY INVOKER and do not grant access beyond the caller's
 * existing pg_stat_statements visibility. pg_stat_statements must be resolvable
 * via the caller's search_path (same requirement as querying it directly).
 */

/* Includes all 0.2.0 APIs plus 0.3.0 snapshot / regression features. */


-- ---------------------------------------------------------------------------
-- Classic API (backward compatible with 0.1.0)
-- ---------------------------------------------------------------------------

CREATE FUNCTION pg_slow(
    result_limit integer DEFAULT 10,
    min_calls integer DEFAULT 5
)
RETURNS TABLE (
    queryid bigint,
    query text,
    calls bigint,
    total_exec_time_ms double precision,
    mean_exec_time_ms double precision,
    rows bigint,
    time_share_percent double precision,
    impact_score text
)
LANGUAGE sql
VOLATILE
PARALLEL SAFE
AS $$
    WITH eligible AS (
        SELECT
            s.dbid,
            s.userid,
            s.queryid,
            s.toplevel,
            s.query,
            s.calls,
            s.total_exec_time,
            s.mean_exec_time,
            s.rows
        FROM pg_stat_statements AS s
        WHERE s.calls >= GREATEST(COALESCE(min_calls, 0), 0)
          AND s.queryid IS NOT NULL
    ),
    totals AS (
        SELECT COALESCE(SUM(e.total_exec_time), 0::double precision) AS all_total
        FROM eligible AS e
    )
    SELECT
        e.queryid,
        e.query,
        e.calls,
        e.total_exec_time AS total_exec_time_ms,
        e.mean_exec_time AS mean_exec_time_ms,
        e.rows,
        CASE
            WHEN t.all_total <= 0 THEN 0::double precision
            ELSE round((e.total_exec_time / t.all_total * 100.0)::numeric, 1)::double precision
        END AS time_share_percent,
        CASE
            WHEN t.all_total <= 0 THEN 'LOW'
            WHEN (e.total_exec_time / t.all_total * 100.0) >= 25 THEN 'CRITICAL'
            WHEN (e.total_exec_time / t.all_total * 100.0) >= 10 THEN 'HIGH'
            WHEN (e.total_exec_time / t.all_total * 100.0) >= 3 THEN 'MEDIUM'
            ELSE 'LOW'
        END AS impact_score
    FROM eligible AS e
    CROSS JOIN totals AS t
    ORDER BY
        e.total_exec_time DESC,
        e.calls DESC,
        e.dbid,
        e.userid,
        e.queryid,
        e.toplevel
    LIMIT GREATEST(COALESCE(result_limit, 0), 0);
$$;

COMMENT ON FUNCTION pg_slow(integer, integer) IS
    'Rank pg_stat_statements by total execution time across all databases (classic API)';

REVOKE ALL ON FUNCTION pg_slow(integer, integer) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION pg_slow(integer, integer) TO PUBLIC;

-- ---------------------------------------------------------------------------
-- Extended ranking API
-- Identity: (dbid, userid, queryid, toplevel). Default scope: current_database.
-- ---------------------------------------------------------------------------

CREATE FUNCTION pg_slow(
    result_limit integer,
    min_calls integer,
    rank_by text,
    scope text DEFAULT 'current_database'
)
RETURNS TABLE (
    datname name,
    queryid bigint,
    userid oid,
    toplevel boolean,
    query text,
    calls bigint,
    total_exec_time_ms double precision,
    mean_exec_time_ms double precision,
    min_exec_time_ms double precision,
    max_exec_time_ms double precision,
    stddev_exec_time_ms double precision,
    time_share_percent double precision,
    rows bigint,
    rows_per_call double precision,
    shared_blks_hit bigint,
    shared_blks_read bigint,
    shared_blks_dirtied bigint,
    shared_blks_written bigint,
    shared_blks_read_per_call double precision,
    shared_blks_hit_ratio double precision,
    temp_blks_read bigint,
    temp_blks_written bigint,
    temp_blks_per_call double precision,
    wal_records bigint,
    wal_bytes numeric,
    wal_bytes_per_call double precision,
    total_plan_time_ms double precision,
    mean_plan_time_ms double precision,
    stats_reset timestamp with time zone,
    impact_score text
)
LANGUAGE plpgsql
VOLATILE
PARALLEL SAFE
AS $$
DECLARE
    v_rank text;
    v_scope text;
    v_limit integer;
    v_min_calls integer;
    v_dbid oid;
    v_stats_reset timestamptz;
BEGIN
    IF result_limit IS NULL THEN
        RAISE EXCEPTION 'pg_slow: result_limit must not be NULL';
    END IF;
    IF result_limit < 0 THEN
        RAISE EXCEPTION 'pg_slow: result_limit must be >= 0';
    END IF;
    IF min_calls IS NULL THEN
        RAISE EXCEPTION 'pg_slow: min_calls must not be NULL';
    END IF;
    IF min_calls < 0 THEN
        RAISE EXCEPTION 'pg_slow: min_calls must be >= 0';
    END IF;
    IF rank_by IS NULL THEN
        RAISE EXCEPTION 'pg_slow: rank_by must not be NULL';
    END IF;
    IF scope IS NULL THEN
        RAISE EXCEPTION 'pg_slow: scope must not be NULL';
    END IF;

    v_rank := lower(btrim(rank_by));
    v_scope := lower(btrim(scope));
    v_limit := result_limit;
    v_min_calls := min_calls;

    SELECT d.oid
    INTO v_dbid
    FROM pg_catalog.pg_database AS d
    WHERE d.datname = pg_catalog.current_database();

    IF v_rank NOT IN (
        'total', 'mean', 'max', 'calls', 'io', 'temp', 'wal', 'variance', 'planning'
    ) THEN
        RAISE EXCEPTION
            'pg_slow: unsupported rank_by "%" (supported: total, mean, max, calls, io, temp, wal, variance, planning)',
            rank_by;
    END IF;

    IF v_scope NOT IN ('current_database', 'all_databases') THEN
        RAISE EXCEPTION
            'pg_slow: unsupported scope "%" (supported: current_database, all_databases)',
            scope;
    END IF;

    SELECT i.stats_reset
    INTO v_stats_reset
    FROM pg_stat_statements_info AS i;

    RETURN QUERY
    WITH base AS MATERIALIZED (
        SELECT
            s.dbid,
            d.datname AS stmt_datname,
            s.userid,
            s.queryid,
            s.toplevel,
            s.query,
            s.calls,
            s.total_exec_time,
            s.mean_exec_time,
            s.min_exec_time,
            s.max_exec_time,
            s.stddev_exec_time,
            s.rows,
            s.shared_blks_hit,
            s.shared_blks_read,
            s.shared_blks_dirtied,
            s.shared_blks_written,
            s.temp_blks_read,
            s.temp_blks_written,
            s.wal_records,
            s.wal_bytes,
            s.total_plan_time,
            s.mean_plan_time,
            (s.temp_blks_read + s.temp_blks_written) AS temp_blks_total
        FROM pg_stat_statements AS s
        LEFT JOIN pg_catalog.pg_database AS d ON d.oid = s.dbid
        WHERE s.queryid IS NOT NULL
          AND s.calls >= v_min_calls
          AND (
                v_scope = 'all_databases'
                OR s.dbid = v_dbid
              )
    ),
    totals AS MATERIALIZED (
        SELECT COALESCE(SUM(b.total_exec_time), 0::double precision) AS all_total
        FROM base AS b
    ),
    ranked AS (
        SELECT
            b.*,
            CASE
                WHEN t.all_total <= 0 THEN 0::double precision
                ELSE round((b.total_exec_time / t.all_total * 100.0)::numeric, 1)::double precision
            END AS share_pct,
            CASE
                WHEN t.all_total <= 0 THEN 'LOW'
                WHEN (b.total_exec_time / t.all_total * 100.0) >= 25 THEN 'CRITICAL'
                WHEN (b.total_exec_time / t.all_total * 100.0) >= 10 THEN 'HIGH'
                WHEN (b.total_exec_time / t.all_total * 100.0) >= 3 THEN 'MEDIUM'
                ELSE 'LOW'
            END AS impact,
            CASE v_rank
                WHEN 'total' THEN b.total_exec_time
                WHEN 'mean' THEN b.mean_exec_time
                WHEN 'max' THEN b.max_exec_time
                WHEN 'calls' THEN b.calls::double precision
                WHEN 'io' THEN b.shared_blks_read::double precision
                WHEN 'temp' THEN b.temp_blks_total::double precision
                WHEN 'wal' THEN b.wal_bytes::double precision
                WHEN 'variance' THEN b.stddev_exec_time
                WHEN 'planning' THEN b.total_plan_time
            END AS sort_metric
        FROM base AS b
        CROSS JOIN totals AS t
    )
    SELECT
        r.stmt_datname,
        r.queryid,
        r.userid,
        r.toplevel,
        r.query,
        r.calls,
        r.total_exec_time,
        r.mean_exec_time,
        r.min_exec_time,
        r.max_exec_time,
        r.stddev_exec_time,
        r.share_pct,
        r.rows,
        CASE WHEN r.calls > 0 THEN r.rows::double precision / r.calls ELSE NULL END,
        r.shared_blks_hit,
        r.shared_blks_read,
        r.shared_blks_dirtied,
        r.shared_blks_written,
        CASE WHEN r.calls > 0 THEN r.shared_blks_read::double precision / r.calls ELSE NULL END,
        CASE
            WHEN (r.shared_blks_hit + r.shared_blks_read) <= 0 THEN NULL
            ELSE round(
                (r.shared_blks_hit::numeric
                    / (r.shared_blks_hit + r.shared_blks_read)::numeric),
                6
            )::double precision
        END,
        r.temp_blks_read,
        r.temp_blks_written,
        CASE WHEN r.calls > 0 THEN r.temp_blks_total::double precision / r.calls ELSE NULL END,
        r.wal_records,
        r.wal_bytes,
        CASE WHEN r.calls > 0 THEN r.wal_bytes::double precision / r.calls ELSE NULL END,
        r.total_plan_time,
        r.mean_plan_time,
        v_stats_reset,
        r.impact
    FROM ranked AS r
    ORDER BY
        r.sort_metric DESC NULLS LAST,
        r.total_exec_time DESC,
        r.calls DESC,
        r.dbid,
        r.userid,
        r.queryid,
        r.toplevel
    LIMIT v_limit;
END;
$$;

COMMENT ON FUNCTION pg_slow(integer, integer, text, text) IS
    'Rank pg_stat_statements with selectable metric and database scope; identity is (dbid, userid, queryid, toplevel)';

REVOKE ALL ON FUNCTION pg_slow(integer, integer, text, text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION pg_slow(integer, integer, text, text) TO PUBLIC;

-- ---------------------------------------------------------------------------
-- Diagnostic API
--
-- Thresholds (deterministic; require documented absolute floors where noted):
--   HIGH_WORKLOAD_IMPACT      time_share_percent >= 10
--   HIGH_MEAN_LATENCY         mean_exec_time_ms >= 1000 AND calls >= 5
--   HIGH_BLOCK_READS          shared_blks_read >= 10000
--                             OR (calls >= 5 AND shared_blks_read/calls >= 100)
--   LOW_SHARED_BUFFER_HIT_RATIO
--                             hit_ratio < 0.90 AND (hit+read) >= 1000
--   TEMP_BLOCK_ACTIVITY       (temp_blks_read + temp_blks_written) >= 100
--   HIGH_EXECUTION_FREQUENCY  calls >= 10000
--   HIGH_LATENCY_VARIABILITY  calls >= 30 AND stddev_exec_time >= mean_exec_time
--                             AND mean_exec_time > 0
--   HIGH_WAL_GENERATION       wal_bytes >= 10485760  (10 MiB)
--   HIGH_PLANNING_OVERHEAD    total_plan_time_ms >= 100
--                             AND total_plan_time_ms >= 0.20 * total_exec_time_ms
--
-- Signals are observations that warrant investigation, not conclusions about
-- indexes, sequential scans, work_mem, CPU, or physical disk I/O.
-- ---------------------------------------------------------------------------

CREATE FUNCTION pg_slow_diagnose(
    result_limit integer DEFAULT 10,
    min_calls integer DEFAULT 5,
    scope text DEFAULT 'current_database'
)
RETURNS TABLE (
    datname name,
    queryid bigint,
    userid oid,
    toplevel boolean,
    query text,
    calls bigint,
    total_exec_time_ms double precision,
    mean_exec_time_ms double precision,
    stddev_exec_time_ms double precision,
    time_share_percent double precision,
    shared_blks_read bigint,
    shared_blks_hit_ratio double precision,
    temp_blks_total bigint,
    wal_bytes numeric,
    total_plan_time_ms double precision,
    signals text[],
    observations text,
    investigations text,
    stats_reset timestamp with time zone
)
LANGUAGE plpgsql
VOLATILE
PARALLEL SAFE
AS $$
DECLARE
    v_scope text;
    v_limit integer;
    v_min_calls integer;
    v_dbid oid;
    v_stats_reset timestamptz;
BEGIN
    IF result_limit IS NULL OR result_limit < 0 THEN
        RAISE EXCEPTION 'pg_slow_diagnose: result_limit must be >= 0';
    END IF;
    IF min_calls IS NULL OR min_calls < 0 THEN
        RAISE EXCEPTION 'pg_slow_diagnose: min_calls must be >= 0';
    END IF;
    IF scope IS NULL THEN
        RAISE EXCEPTION 'pg_slow_diagnose: scope must not be NULL';
    END IF;

    v_scope := lower(btrim(scope));
    v_limit := result_limit;
    v_min_calls := min_calls;

    SELECT d.oid
    INTO v_dbid
    FROM pg_catalog.pg_database AS d
    WHERE d.datname = pg_catalog.current_database();

    IF v_scope NOT IN ('current_database', 'all_databases') THEN
        RAISE EXCEPTION
            'pg_slow_diagnose: unsupported scope "%" (supported: current_database, all_databases)',
            scope;
    END IF;

    SELECT i.stats_reset
    INTO v_stats_reset
    FROM pg_stat_statements_info AS i;

    RETURN QUERY
    WITH base AS MATERIALIZED (
        SELECT
            s.dbid,
            d.datname AS stmt_datname,
            s.userid,
            s.queryid,
            s.toplevel,
            s.query,
            s.calls,
            s.total_exec_time,
            s.mean_exec_time,
            s.stddev_exec_time,
            s.shared_blks_hit,
            s.shared_blks_read,
            s.temp_blks_read,
            s.temp_blks_written,
            (s.temp_blks_read + s.temp_blks_written) AS temp_total,
            s.wal_bytes,
            s.total_plan_time
        FROM pg_stat_statements AS s
        LEFT JOIN pg_catalog.pg_database AS d ON d.oid = s.dbid
        WHERE s.queryid IS NOT NULL
          AND s.calls >= v_min_calls
          AND (
                v_scope = 'all_databases'
                OR s.dbid = v_dbid
              )
    ),
    totals AS MATERIALIZED (
        SELECT COALESCE(SUM(b.total_exec_time), 0::double precision) AS all_total
        FROM base AS b
    ),
    scored AS (
        SELECT
            b.*,
            CASE
                WHEN t.all_total <= 0 THEN 0::double precision
                ELSE round((b.total_exec_time / t.all_total * 100.0)::numeric, 1)::double precision
            END AS share_pct,
            CASE
                WHEN (b.shared_blks_hit + b.shared_blks_read) <= 0 THEN NULL
                ELSE (b.shared_blks_hit::double precision
                      / (b.shared_blks_hit + b.shared_blks_read)::double precision)
            END AS hit_ratio
        FROM base AS b
        CROSS JOIN totals AS t
    ),
    signaled AS (
        SELECT
            s.*,
            ARRAY_REMOVE(ARRAY[
                CASE WHEN s.share_pct >= 10
                     THEN 'HIGH_WORKLOAD_IMPACT' END,
                CASE WHEN s.mean_exec_time >= 1000 AND s.calls >= 5
                     THEN 'HIGH_MEAN_LATENCY' END,
                CASE WHEN s.shared_blks_read >= 10000
                       OR (s.calls >= 5 AND (s.shared_blks_read::double precision / s.calls) >= 100)
                     THEN 'HIGH_BLOCK_READS' END,
                CASE WHEN s.hit_ratio IS NOT NULL
                      AND s.hit_ratio < 0.90
                      AND (s.shared_blks_hit + s.shared_blks_read) >= 1000
                     THEN 'LOW_SHARED_BUFFER_HIT_RATIO' END,
                CASE WHEN s.temp_total >= 100
                     THEN 'TEMP_BLOCK_ACTIVITY' END,
                CASE WHEN s.calls >= 10000
                     THEN 'HIGH_EXECUTION_FREQUENCY' END,
                CASE WHEN s.calls >= 30
                       AND s.mean_exec_time > 0
                       AND s.stddev_exec_time >= s.mean_exec_time
                     THEN 'HIGH_LATENCY_VARIABILITY' END,
                CASE WHEN s.wal_bytes >= 10485760
                     THEN 'HIGH_WAL_GENERATION' END,
                CASE WHEN s.total_plan_time >= 100
                       AND s.total_exec_time > 0
                       AND s.total_plan_time >= (0.20 * s.total_exec_time)
                     THEN 'HIGH_PLANNING_OVERHEAD' END
            ], NULL) AS sigs
        FROM scored AS s
    )
    SELECT
        x.stmt_datname,
        x.queryid,
        x.userid,
        x.toplevel,
        x.query,
        x.calls,
        x.total_exec_time,
        x.mean_exec_time,
        x.stddev_exec_time,
        x.share_pct,
        x.shared_blks_read,
        CASE
            WHEN x.hit_ratio IS NULL THEN NULL
            ELSE round(x.hit_ratio::numeric, 6)::double precision
        END,
        x.temp_total,
        x.wal_bytes,
        x.total_plan_time,
        x.sigs,
        format(
            'share=%s%% calls=%s mean_ms=%s stddev_ms=%s shared_read=%s hit_ratio=%s temp_blks=%s wal_bytes=%s plan_ms=%s',
            x.share_pct,
            x.calls,
            round(x.mean_exec_time::numeric, 3),
            round(x.stddev_exec_time::numeric, 3),
            x.shared_blks_read,
            COALESCE(round(x.hit_ratio::numeric, 4)::text, 'n/a'),
            x.temp_total,
            x.wal_bytes,
            round(x.total_plan_time::numeric, 3)
        ),
        (
            SELECT string_agg(inv, ' ' ORDER BY sig)
            FROM (
                SELECT
                    sig,
                    CASE sig
                        WHEN 'HIGH_WORKLOAD_IMPACT' THEN
                            'HIGH_WORKLOAD_IMPACT: this statement accounts for a large share of scoped execution time; investigate why it dominates the workload.'
                        WHEN 'HIGH_MEAN_LATENCY' THEN
                            'HIGH_MEAN_LATENCY: mean execution time is high; inspect plans, predicates, and contention with EXPLAIN (ANALYZE, BUFFERS) offline.'
                        WHEN 'HIGH_BLOCK_READS' THEN
                            'HIGH_BLOCK_READS: elevated shared block reads observed (not necessarily physical disk I/O); inspect access paths, selectivity, and buffer usage.'
                        WHEN 'LOW_SHARED_BUFFER_HIT_RATIO' THEN
                            'LOW_SHARED_BUFFER_HIT_RATIO: many buffer misses relative to hits at meaningful volume; investigate working set and access patterns.'
                        WHEN 'TEMP_BLOCK_ACTIVITY' THEN
                            'TEMP_BLOCK_ACTIVITY: temporary block activity observed; investigate sorts, hashes, materialization, and related memory settings.'
                        WHEN 'HIGH_EXECUTION_FREQUENCY' THEN
                            'HIGH_EXECUTION_FREQUENCY: very high call count; investigate repeated queries, batching, or application-level caching.'
                        WHEN 'HIGH_LATENCY_VARIABILITY' THEN
                            'HIGH_LATENCY_VARIABILITY: execution time varies widely across calls; investigate plan instability, cache effects, or concurrency.'
                        WHEN 'HIGH_WAL_GENERATION' THEN
                            'HIGH_WAL_GENERATION: substantial WAL volume; investigate write amplification, update patterns, and index maintenance overhead.'
                        WHEN 'HIGH_PLANNING_OVERHEAD' THEN
                            'HIGH_PLANNING_OVERHEAD: planning time is large relative to execution; investigate planning complexity and prepared-statement behavior.'
                    END AS inv
                FROM unnest(x.sigs) AS sig
            ) suggestions
        ),
        v_stats_reset
    FROM signaled AS x
    WHERE cardinality(x.sigs) > 0
    ORDER BY
        x.share_pct DESC,
        x.total_exec_time DESC,
        x.calls DESC,
        x.dbid,
        x.userid,
        x.queryid,
        x.toplevel
    LIMIT v_limit;
END;
$$;

COMMENT ON FUNCTION pg_slow_diagnose(integer, integer, text) IS
    'Return scoped statements with deterministic diagnostic signals and conservative investigation suggestions';

REVOKE ALL ON FUNCTION pg_slow_diagnose(integer, integer, text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION pg_slow_diagnose(integer, integer, text) TO PUBLIC;

-- ---------------------------------------------------------------------------
-- Workload summary
-- Cumulative execution time can exceed wall-clock time due to concurrency.
-- stats_reset is the pg_stat_statements reset timestamp, not a guarantee that
-- every tracked statement was observed for the full interval since that time.
-- ---------------------------------------------------------------------------

CREATE FUNCTION pg_slow_summary(
    scope text DEFAULT 'current_database'
)
RETURNS TABLE (
    tracked_entries bigint,
    total_calls bigint,
    total_exec_time_ms double precision,
    total_plan_time_ms double precision,
    weighted_mean_exec_time_ms double precision,
    shared_blks_hit_ratio double precision,
    shared_blks_read bigint,
    temp_blks_total bigint,
    wal_bytes numeric,
    top1_time_share_percent double precision,
    top5_time_share_percent double precision,
    top10_time_share_percent double precision,
    stats_reset timestamp with time zone
)
LANGUAGE plpgsql
VOLATILE
PARALLEL SAFE
AS $$
DECLARE
    v_scope text;
    v_dbid oid;
    v_stats_reset timestamptz;
BEGIN
    IF scope IS NULL THEN
        RAISE EXCEPTION 'pg_slow_summary: scope must not be NULL';
    END IF;

    v_scope := lower(btrim(scope));

    SELECT d.oid
    INTO v_dbid
    FROM pg_catalog.pg_database AS d
    WHERE d.datname = pg_catalog.current_database();

    IF v_scope NOT IN ('current_database', 'all_databases') THEN
        RAISE EXCEPTION
            'pg_slow_summary: unsupported scope "%" (supported: current_database, all_databases)',
            scope;
    END IF;

    SELECT i.stats_reset
    INTO v_stats_reset
    FROM pg_stat_statements_info AS i;

    RETURN QUERY
    WITH base AS MATERIALIZED (
        SELECT
            s.dbid,
            s.userid,
            s.queryid,
            s.toplevel,
            s.calls,
            s.total_exec_time,
            s.total_plan_time,
            s.shared_blks_hit,
            s.shared_blks_read,
            s.temp_blks_read,
            s.temp_blks_written,
            s.wal_bytes
        FROM pg_stat_statements AS s
        WHERE s.queryid IS NOT NULL
          AND (
                v_scope = 'all_databases'
                OR s.dbid = v_dbid
              )
    ),
    agg AS (
        SELECT
            count(*)::bigint AS entries,
            COALESCE(SUM(b.calls), 0)::bigint AS calls,
            COALESCE(SUM(b.total_exec_time), 0::double precision) AS exec_time,
            COALESCE(SUM(b.total_plan_time), 0::double precision) AS plan_time,
            COALESCE(SUM(b.shared_blks_hit), 0)::bigint AS hits,
            COALESCE(SUM(b.shared_blks_read), 0)::bigint AS reads,
            COALESCE(SUM(b.temp_blks_read + b.temp_blks_written), 0)::bigint AS temp_total,
            COALESCE(SUM(b.wal_bytes), 0)::numeric AS wal
        FROM base AS b
    ),
    ordered AS (
        SELECT
            b.total_exec_time,
            row_number() OVER (
                ORDER BY
                    b.total_exec_time DESC,
                    b.calls DESC,
                    b.dbid,
                    b.userid,
                    b.queryid,
                    b.toplevel
            ) AS rn
        FROM base AS b
    ),
    tops AS (
        SELECT
            COALESCE(
                (SELECT SUM(o.total_exec_time) FROM ordered AS o WHERE o.rn <= 1),
                0::double precision
            ) AS top1,
            COALESCE(
                (SELECT SUM(o.total_exec_time) FROM ordered AS o WHERE o.rn <= 5),
                0::double precision
            ) AS top5,
            COALESCE(
                (SELECT SUM(o.total_exec_time) FROM ordered AS o WHERE o.rn <= 10),
                0::double precision
            ) AS top10
    )
    SELECT
        a.entries,
        a.calls,
        a.exec_time,
        a.plan_time,
        CASE
            WHEN a.calls > 0 THEN a.exec_time / a.calls::double precision
            ELSE NULL
        END,
        CASE
            WHEN (a.hits + a.reads) <= 0 THEN NULL
            ELSE round((a.hits::numeric / (a.hits + a.reads)::numeric), 6)::double precision
        END,
        a.reads,
        a.temp_total,
        a.wal,
        CASE
            WHEN a.exec_time <= 0 THEN 0::double precision
            ELSE round((tp.top1 / a.exec_time * 100.0)::numeric, 1)::double precision
        END,
        CASE
            WHEN a.exec_time <= 0 THEN 0::double precision
            ELSE round((tp.top5 / a.exec_time * 100.0)::numeric, 1)::double precision
        END,
        CASE
            WHEN a.exec_time <= 0 THEN 0::double precision
            ELSE round((tp.top10 / a.exec_time * 100.0)::numeric, 1)::double precision
        END,
        v_stats_reset
    FROM agg AS a
    CROSS JOIN tops AS tp;
END;
$$;

COMMENT ON FUNCTION pg_slow_summary(text) IS
    'Compact scoped workload summary from pg_stat_statements (weighted means; concurrent time may exceed wall clock)';

REVOKE ALL ON FUNCTION pg_slow_summary(text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION pg_slow_summary(text) TO PUBLIC;

/* pg_slow 0.3.0 additions — snapshots, deltas, regressions, storage
 *
 * Persistent snapshot tables are private by default (no PUBLIC grants).
 * Snapshot APIs are SECURITY INVOKER and require table privileges.
 * Query text in snapshots remains subject to the capturer's visibility;
 * unauthorized readers must not receive table SELECT grants.
 *
 * Capture is not a perfectly atomic workload-wide snapshot under concurrency.
 * Continuity uses stats_reset + dealloc from pg_stat_statements_info plus
 * per-statement counter monotonicity. Selective resets and eviction cannot
 * always be proven; uncertain cases are marked explicitly.
 */

-- ---------------------------------------------------------------------------
-- Storage
-- ---------------------------------------------------------------------------

CREATE TABLE pg_slow_snapshot (
    snapshot_id bigserial PRIMARY KEY,
    snapshot_name text,
    captured_at_start timestamptz NOT NULL,
    captured_at_end timestamptz NOT NULL,
    scope text NOT NULL,
    dbid oid,
    datname name,
    stats_reset timestamptz,
    dealloc bigint,
    entry_count bigint NOT NULL,
    created_by name NOT NULL,
    CONSTRAINT pg_slow_snapshot_scope_check
        CHECK (scope IN ('current_database', 'all_databases')),
    CONSTRAINT pg_slow_snapshot_name_nonempty_check
        CHECK (snapshot_name IS NULL OR length(btrim(snapshot_name)) > 0),
    CONSTRAINT pg_slow_snapshot_time_check
        CHECK (captured_at_end >= captured_at_start)
);

CREATE UNIQUE INDEX pg_slow_snapshot_name_uidx
    ON pg_slow_snapshot (snapshot_name)
    WHERE snapshot_name IS NOT NULL;

CREATE TABLE pg_slow_snapshot_stmt (
    snapshot_id bigint NOT NULL
        REFERENCES pg_slow_snapshot (snapshot_id) ON DELETE CASCADE,
    dbid oid NOT NULL,
    userid oid NOT NULL,
    queryid bigint NOT NULL,
    toplevel boolean NOT NULL,
    query text,
    calls bigint NOT NULL,
    total_exec_time double precision NOT NULL,
    total_plan_time double precision NOT NULL,
    plans bigint NOT NULL,
    rows bigint NOT NULL,
    shared_blks_hit bigint NOT NULL,
    shared_blks_read bigint NOT NULL,
    shared_blks_dirtied bigint NOT NULL,
    shared_blks_written bigint NOT NULL,
    temp_blks_read bigint NOT NULL,
    temp_blks_written bigint NOT NULL,
    wal_records bigint NOT NULL,
    wal_bytes numeric NOT NULL,
    PRIMARY KEY (snapshot_id, dbid, userid, queryid, toplevel)
);

COMMENT ON TABLE pg_slow_snapshot IS
    'Manual pg_slow workload snapshot metadata';
COMMENT ON TABLE pg_slow_snapshot_stmt IS
    'Per-statement counters captured in a pg_slow snapshot; identity is (dbid, userid, queryid, toplevel)';

REVOKE ALL ON TABLE pg_slow_snapshot FROM PUBLIC;
REVOKE ALL ON TABLE pg_slow_snapshot_stmt FROM PUBLIC;
REVOKE ALL ON SEQUENCE pg_slow_snapshot_snapshot_id_seq FROM PUBLIC;

SELECT pg_catalog.pg_extension_config_dump('pg_slow_snapshot', '');
SELECT pg_catalog.pg_extension_config_dump('pg_slow_snapshot_stmt', '');
SELECT pg_catalog.pg_extension_config_dump('pg_slow_snapshot_snapshot_id_seq', '');

-- ---------------------------------------------------------------------------
-- Snapshot resolution helpers
-- ---------------------------------------------------------------------------

CREATE FUNCTION pg_slow_resolve_snapshot(snapshot_ref text)
RETURNS bigint
LANGUAGE plpgsql
STABLE
STRICT
SET search_path FROM CURRENT
AS $$
DECLARE
    v_ref text := btrim(snapshot_ref);
    v_id bigint;
    n integer;
BEGIN
    IF v_ref IS NULL OR v_ref = '' THEN
        RAISE EXCEPTION 'pg_slow: snapshot reference must not be empty';
    END IF;

    IF v_ref ~ '^[0-9]+$' THEN
        v_id := v_ref::bigint;
        IF NOT EXISTS (
            SELECT 1 FROM pg_slow_snapshot s WHERE s.snapshot_id = v_id
        ) THEN
            RAISE EXCEPTION 'pg_slow: snapshot id % not found', v_id;
        END IF;
        RETURN v_id;
    END IF;

    SELECT count(*) INTO n
    FROM pg_slow_snapshot s
    WHERE s.snapshot_name = v_ref;

    IF n = 0 THEN
        RAISE EXCEPTION 'pg_slow: snapshot name "%" not found', v_ref;
    ELSIF n > 1 THEN
        RAISE EXCEPTION 'pg_slow: snapshot name "%" is ambiguous', v_ref;
    END IF;

    SELECT s.snapshot_id INTO v_id
    FROM pg_slow_snapshot s
    WHERE s.snapshot_name = v_ref;

    RETURN v_id;
END;
$$;

COMMENT ON FUNCTION pg_slow_resolve_snapshot(text) IS
    'Resolve a snapshot by unique name or numeric id text';

REVOKE ALL ON FUNCTION pg_slow_resolve_snapshot(text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION pg_slow_resolve_snapshot(text) TO PUBLIC;

-- ---------------------------------------------------------------------------
-- Capture / list / delete
-- ---------------------------------------------------------------------------

CREATE FUNCTION pg_slow_snapshot(
    snapshot_name text DEFAULT NULL,
    scope text DEFAULT 'current_database'
)
RETURNS bigint
LANGUAGE plpgsql
VOLATILE
SET search_path FROM CURRENT
AS $$
DECLARE
    v_scope text;
    v_name text;
    v_dbid oid;
    v_datname name;
    v_start timestamptz;
    v_end timestamptz;
    v_stats_reset timestamptz;
    v_dealloc bigint;
    v_id bigint;
    v_count bigint;
BEGIN
    IF scope IS NULL THEN
        RAISE EXCEPTION 'pg_slow_snapshot: scope must not be NULL';
    END IF;
    v_scope := lower(btrim(scope));
    IF v_scope NOT IN ('current_database', 'all_databases') THEN
        RAISE EXCEPTION
            'pg_slow_snapshot: unsupported scope "%" (supported: current_database, all_databases)',
            scope;
    END IF;

    IF snapshot_name IS NOT NULL THEN
        v_name := btrim(snapshot_name);
        IF v_name = '' THEN
            RAISE EXCEPTION 'pg_slow_snapshot: snapshot_name must not be empty';
        END IF;
        IF EXISTS (
            SELECT 1 FROM pg_slow_snapshot s WHERE s.snapshot_name = v_name
        ) THEN
            RAISE EXCEPTION 'pg_slow_snapshot: snapshot name "%" already exists', v_name;
        END IF;
    ELSE
        v_name := NULL;
    END IF;

    SELECT d.oid, d.datname
    INTO v_dbid, v_datname
    FROM pg_catalog.pg_database AS d
    WHERE d.datname = pg_catalog.current_database();

    v_start := clock_timestamp();

    SELECT i.stats_reset, i.dealloc
    INTO v_stats_reset, v_dealloc
    FROM pg_stat_statements_info AS i;

    INSERT INTO pg_slow_snapshot (
        snapshot_name,
        captured_at_start,
        captured_at_end,
        scope,
        dbid,
        datname,
        stats_reset,
        dealloc,
        entry_count,
        created_by
    )
    VALUES (
        v_name,
        v_start,
        v_start,
        v_scope,
        CASE WHEN v_scope = 'current_database' THEN v_dbid ELSE NULL END,
        CASE WHEN v_scope = 'current_database' THEN v_datname ELSE NULL END,
        v_stats_reset,
        v_dealloc,
        0,
        current_user
    )
    RETURNING snapshot_id INTO v_id;

    INSERT INTO pg_slow_snapshot_stmt (
        snapshot_id,
        dbid,
        userid,
        queryid,
        toplevel,
        query,
        calls,
        total_exec_time,
        total_plan_time,
        plans,
        rows,
        shared_blks_hit,
        shared_blks_read,
        shared_blks_dirtied,
        shared_blks_written,
        temp_blks_read,
        temp_blks_written,
        wal_records,
        wal_bytes
    )
    SELECT
        v_id,
        s.dbid,
        s.userid,
        s.queryid,
        s.toplevel,
        s.query,
        s.calls,
        s.total_exec_time,
        s.total_plan_time,
        s.plans,
        s.rows,
        s.shared_blks_hit,
        s.shared_blks_read,
        s.shared_blks_dirtied,
        s.shared_blks_written,
        s.temp_blks_read,
        s.temp_blks_written,
        s.wal_records,
        s.wal_bytes
    FROM pg_stat_statements AS s
    WHERE s.queryid IS NOT NULL
      AND (
            v_scope = 'all_databases'
            OR s.dbid = v_dbid
          );

    GET DIAGNOSTICS v_count = ROW_COUNT;
    v_end := clock_timestamp();

    UPDATE pg_slow_snapshot
    SET captured_at_end = v_end,
        entry_count = v_count
    WHERE snapshot_id = v_id;

    RETURN v_id;
END;
$$;

COMMENT ON FUNCTION pg_slow_snapshot(text, text) IS
    'Capture a manual workload snapshot from pg_stat_statements; returns snapshot_id';

REVOKE ALL ON FUNCTION pg_slow_snapshot(text, text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION pg_slow_snapshot(text, text) TO PUBLIC;

CREATE FUNCTION pg_slow_snapshots()
RETURNS TABLE (
    snapshot_id bigint,
    snapshot_name text,
    captured_at_start timestamptz,
    captured_at_end timestamptz,
    scope text,
    dbid oid,
    datname name,
    stats_reset timestamptz,
    dealloc bigint,
    entry_count bigint,
    created_by name
)
LANGUAGE sql
STABLE
SET search_path FROM CURRENT
AS $$
    SELECT
        s.snapshot_id,
        s.snapshot_name,
        s.captured_at_start,
        s.captured_at_end,
        s.scope,
        s.dbid,
        s.datname,
        s.stats_reset,
        s.dealloc,
        s.entry_count,
        s.created_by
    FROM pg_slow_snapshot AS s
    ORDER BY s.snapshot_id;
$$;

COMMENT ON FUNCTION pg_slow_snapshots() IS
    'List captured pg_slow snapshots visible to the caller';

REVOKE ALL ON FUNCTION pg_slow_snapshots() FROM PUBLIC;
GRANT EXECUTE ON FUNCTION pg_slow_snapshots() TO PUBLIC;

CREATE FUNCTION pg_slow_delete_snapshot(snapshot_ref text)
RETURNS bigint
LANGUAGE plpgsql
VOLATILE
STRICT
SET search_path FROM CURRENT
AS $$
DECLARE
    v_id bigint;
BEGIN
    v_id := pg_slow_resolve_snapshot(snapshot_ref);
    DELETE FROM pg_slow_snapshot s WHERE s.snapshot_id = v_id;
    RETURN v_id;
END;
$$;

COMMENT ON FUNCTION pg_slow_delete_snapshot(text) IS
    'Delete a snapshot and its statement rows by name or id; returns deleted snapshot_id';

REVOKE ALL ON FUNCTION pg_slow_delete_snapshot(text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION pg_slow_delete_snapshot(text) TO PUBLIC;

-- ---------------------------------------------------------------------------
-- Interval delta between two snapshots
-- ---------------------------------------------------------------------------

CREATE FUNCTION pg_slow_delta(
    start_ref text,
    end_ref text,
    result_limit integer DEFAULT 100
)
RETURNS TABLE (
    dbid oid,
    userid oid,
    queryid bigint,
    toplevel boolean,
    query text,
    status text,
    delta_calls bigint,
    delta_total_exec_time_ms double precision,
    delta_total_plan_time_ms double precision,
    delta_plans bigint,
    delta_rows bigint,
    delta_shared_blks_hit bigint,
    delta_shared_blks_read bigint,
    delta_shared_blks_dirtied bigint,
    delta_shared_blks_written bigint,
    delta_temp_blks_read bigint,
    delta_temp_blks_written bigint,
    delta_wal_records bigint,
    delta_wal_bytes numeric,
    interval_mean_exec_time_ms double precision,
    interval_mean_plan_time_ms double precision,
    calls_per_sec double precision,
    rows_per_sec double precision,
    rows_per_call double precision,
    shared_blks_read_per_call double precision,
    temp_blks_per_call double precision,
    wal_bytes_per_call double precision,
    shared_blks_hit_ratio double precision,
    time_share_percent double precision,
    interval_seconds double precision
)
LANGUAGE plpgsql
STABLE
SET search_path FROM CURRENT
AS $$
DECLARE
    v_start_id bigint;
    v_end_id bigint;
    v_start pg_slow_snapshot%ROWTYPE;
    v_end pg_slow_snapshot%ROWTYPE;
    v_limit integer;
    v_interval_seconds double precision;
    v_global_reset boolean := false;
    v_dealloc_increased boolean := false;
BEGIN
    IF start_ref IS NULL OR end_ref IS NULL THEN
        RAISE EXCEPTION 'pg_slow_delta: start_ref and end_ref must not be NULL';
    END IF;
    IF result_limit IS NULL OR result_limit < 0 THEN
        RAISE EXCEPTION 'pg_slow_delta: result_limit must be >= 0';
    END IF;
    v_limit := result_limit;

    v_start_id := pg_slow_resolve_snapshot(start_ref);
    v_end_id := pg_slow_resolve_snapshot(end_ref);

    SELECT * INTO v_start FROM pg_slow_snapshot s WHERE s.snapshot_id = v_start_id;
    SELECT * INTO v_end FROM pg_slow_snapshot s WHERE s.snapshot_id = v_end_id;

    IF v_end.captured_at_start < v_start.captured_at_start THEN
        RAISE EXCEPTION
            'pg_slow_delta: end snapshot % was captured before start snapshot %',
            v_end_id, v_start_id;
    END IF;

    IF v_start.scope IS DISTINCT FROM v_end.scope
       OR v_start.dbid IS DISTINCT FROM v_end.dbid THEN
        RAISE EXCEPTION
            'pg_slow_delta: snapshots have incompatible scopes (start scope=% dbid=%; end scope=% dbid=%)',
            v_start.scope, v_start.dbid, v_end.scope, v_end.dbid;
    END IF;

    v_interval_seconds := EXTRACT(EPOCH FROM (v_end.captured_at_end - v_start.captured_at_start));
    IF v_interval_seconds < 0 THEN
        v_interval_seconds := 0;
    END IF;

    IF v_start.stats_reset IS DISTINCT FROM v_end.stats_reset THEN
        v_global_reset := true;
    END IF;
    IF COALESCE(v_end.dealloc, 0) > COALESCE(v_start.dealloc, 0) THEN
        v_dealloc_increased := true;
    END IF;

    RETURN QUERY
    WITH
    flags AS (
        SELECT
            v_global_reset AS global_reset,
            v_dealloc_increased AS dealloc_increased,
            v_interval_seconds AS interval_seconds
    ),
    s AS (
        SELECT * FROM pg_slow_snapshot_stmt x WHERE x.snapshot_id = v_start_id
    ),
    e AS (
        SELECT * FROM pg_slow_snapshot_stmt x WHERE x.snapshot_id = v_end_id
    ),
    paired AS (
        SELECT
            COALESCE(e.dbid, s.dbid) AS dbid,
            COALESCE(e.userid, s.userid) AS userid,
            COALESCE(e.queryid, s.queryid) AS queryid,
            COALESCE(e.toplevel, s.toplevel) AS toplevel,
            COALESCE(e.query, s.query) AS query,
            s.snapshot_id IS NOT NULL AS in_start,
            e.snapshot_id IS NOT NULL AS in_end,
            s.calls AS s_calls,
            e.calls AS e_calls,
            s.total_exec_time AS s_exec,
            e.total_exec_time AS e_exec,
            s.total_plan_time AS s_plan,
            e.total_plan_time AS e_plan,
            s.plans AS s_plans,
            e.plans AS e_plans,
            s.rows AS s_rows,
            e.rows AS e_rows,
            s.shared_blks_hit AS s_hit,
            e.shared_blks_hit AS e_hit,
            s.shared_blks_read AS s_read,
            e.shared_blks_read AS e_read,
            s.shared_blks_dirtied AS s_dirt,
            e.shared_blks_dirtied AS e_dirt,
            s.shared_blks_written AS s_wrt,
            e.shared_blks_written AS e_wrt,
            s.temp_blks_read AS s_tr,
            e.temp_blks_read AS e_tr,
            s.temp_blks_written AS s_tw,
            e.temp_blks_written AS e_tw,
            s.wal_records AS s_wr,
            e.wal_records AS e_wr,
            s.wal_bytes AS s_wb,
            e.wal_bytes AS e_wb
        FROM s
        FULL OUTER JOIN e
          ON s.dbid = e.dbid
         AND s.userid = e.userid
         AND s.queryid = e.queryid
         AND s.toplevel = e.toplevel
    ),
    classified AS (
        SELECT
            p.*,
            CASE
                WHEN f.global_reset AND p.in_start AND p.in_end THEN 'COUNTER_RESET'
                WHEN f.global_reset AND p.in_end AND NOT p.in_start THEN 'UNCERTAIN'
                WHEN f.global_reset AND p.in_start AND NOT p.in_end THEN 'UNCERTAIN'
                WHEN p.in_end AND NOT p.in_start AND f.dealloc_increased THEN 'UNCERTAIN'
                WHEN p.in_start AND NOT p.in_end AND f.dealloc_increased THEN 'UNCERTAIN'
                WHEN p.in_end AND NOT p.in_start THEN 'NEW_ENTRY'
                WHEN p.in_start AND NOT p.in_end THEN 'MISSING_ENTRY'
                WHEN p.in_start AND p.in_end AND (
                    p.e_calls < p.s_calls
                    OR p.e_exec < p.s_exec
                    OR p.e_plan < p.s_plan
                    OR p.e_plans < p.s_plans
                    OR p.e_rows < p.s_rows
                    OR p.e_hit < p.s_hit
                    OR p.e_read < p.s_read
                    OR p.e_dirt < p.s_dirt
                    OR p.e_wrt < p.s_wrt
                    OR p.e_tr < p.s_tr
                    OR p.e_tw < p.s_tw
                    OR p.e_wr < p.s_wr
                    OR p.e_wb < p.s_wb
                ) THEN 'COUNTER_RESET'
                WHEN p.in_start AND p.in_end THEN 'VALID'
                ELSE 'INCOMPARABLE'
            END AS status,
            CASE WHEN p.in_start AND p.in_end
                 THEN p.e_calls - p.s_calls END AS d_calls,
            CASE WHEN p.in_start AND p.in_end
                 THEN p.e_exec - p.s_exec END AS d_exec,
            CASE WHEN p.in_start AND p.in_end
                 THEN p.e_plan - p.s_plan END AS d_plan,
            CASE WHEN p.in_start AND p.in_end
                 THEN p.e_plans - p.s_plans END AS d_plans,
            CASE WHEN p.in_start AND p.in_end
                 THEN p.e_rows - p.s_rows END AS d_rows,
            CASE WHEN p.in_start AND p.in_end
                 THEN p.e_hit - p.s_hit END AS d_hit,
            CASE WHEN p.in_start AND p.in_end
                 THEN p.e_read - p.s_read END AS d_read,
            CASE WHEN p.in_start AND p.in_end
                 THEN p.e_dirt - p.s_dirt END AS d_dirt,
            CASE WHEN p.in_start AND p.in_end
                 THEN p.e_wrt - p.s_wrt END AS d_wrt,
            CASE WHEN p.in_start AND p.in_end
                 THEN p.e_tr - p.s_tr END AS d_tr,
            CASE WHEN p.in_start AND p.in_end
                 THEN p.e_tw - p.s_tw END AS d_tw,
            CASE WHEN p.in_start AND p.in_end
                 THEN p.e_wr - p.s_wr END AS d_wr,
            CASE WHEN p.in_start AND p.in_end
                 THEN p.e_wb - p.s_wb END AS d_wb
        FROM paired p
        CROSS JOIN flags f
    ),
    valid_totals AS (
        SELECT COALESCE(SUM(c.d_exec) FILTER (WHERE c.status = 'VALID' AND c.d_exec > 0), 0::double precision) AS all_exec
        FROM classified c
    )
    SELECT
        c.dbid,
        c.userid,
        c.queryid,
        c.toplevel,
        c.query,
        c.status,
        c.d_calls,
        c.d_exec,
        c.d_plan,
        c.d_plans,
        c.d_rows,
        c.d_hit,
        c.d_read,
        c.d_dirt,
        c.d_wrt,
        c.d_tr,
        c.d_tw,
        c.d_wr,
        c.d_wb,
        CASE WHEN c.status = 'VALID' AND c.d_calls > 0
             THEN c.d_exec / c.d_calls::double precision END,
        CASE WHEN c.status = 'VALID' AND c.d_calls > 0
             THEN c.d_plan / c.d_calls::double precision END,
        CASE WHEN c.status = 'VALID' AND f.interval_seconds > 0 AND c.d_calls IS NOT NULL
             THEN c.d_calls::double precision / f.interval_seconds END,
        CASE WHEN c.status = 'VALID' AND f.interval_seconds > 0 AND c.d_rows IS NOT NULL
             THEN c.d_rows::double precision / f.interval_seconds END,
        CASE WHEN c.status = 'VALID' AND c.d_calls > 0
             THEN c.d_rows::double precision / c.d_calls::double precision END,
        CASE WHEN c.status = 'VALID' AND c.d_calls > 0
             THEN c.d_read::double precision / c.d_calls::double precision END,
        CASE WHEN c.status = 'VALID' AND c.d_calls > 0
             THEN (c.d_tr + c.d_tw)::double precision / c.d_calls::double precision END,
        CASE WHEN c.status = 'VALID' AND c.d_calls > 0
             THEN c.d_wb::double precision / c.d_calls::double precision END,
        CASE
            WHEN c.status = 'VALID' AND (c.d_hit + c.d_read) > 0
            THEN round((c.d_hit::numeric / (c.d_hit + c.d_read)::numeric), 6)::double precision
        END,
        CASE
            WHEN c.status = 'VALID' AND vt.all_exec > 0 AND c.d_exec > 0
            THEN round((c.d_exec / vt.all_exec * 100.0)::numeric, 1)::double precision
            WHEN c.status = 'VALID' THEN 0::double precision
        END,
        f.interval_seconds
    FROM classified c
    CROSS JOIN valid_totals vt
    CROSS JOIN flags f
    ORDER BY
        CASE c.status
            WHEN 'VALID' THEN 0
            WHEN 'COUNTER_RESET' THEN 1
            WHEN 'UNCERTAIN' THEN 2
            WHEN 'NEW_ENTRY' THEN 3
            WHEN 'MISSING_ENTRY' THEN 4
            ELSE 5
        END,
        c.d_exec DESC NULLS LAST,
        c.queryid,
        c.dbid,
        c.userid,
        c.toplevel
    LIMIT v_limit;
END;
$$;

COMMENT ON FUNCTION pg_slow_delta(text, text, integer) IS
    'Compute per-statement counter deltas between two snapshots with continuity status';

REVOKE ALL ON FUNCTION pg_slow_delta(text, text, integer) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION pg_slow_delta(text, text, integer) TO PUBLIC;

-- ---------------------------------------------------------------------------
-- Internal: materialize interval rows for regression comparison
-- ---------------------------------------------------------------------------

CREATE FUNCTION pg_slow_interval_rows(
    start_ref text,
    end_ref text
)
RETURNS TABLE (
    dbid oid,
    userid oid,
    queryid bigint,
    toplevel boolean,
    query text,
    status text,
    delta_calls bigint,
    delta_total_exec_time_ms double precision,
    delta_total_plan_time_ms double precision,
    delta_plans bigint,
    delta_rows bigint,
    delta_shared_blks_hit bigint,
    delta_shared_blks_read bigint,
    delta_shared_blks_dirtied bigint,
    delta_shared_blks_written bigint,
    delta_temp_blks_read bigint,
    delta_temp_blks_written bigint,
    delta_wal_records bigint,
    delta_wal_bytes numeric,
    interval_mean_exec_time_ms double precision,
    interval_seconds double precision
)
LANGUAGE sql
STABLE
SET search_path FROM CURRENT
AS $$
    SELECT
        d.dbid,
        d.userid,
        d.queryid,
        d.toplevel,
        d.query,
        d.status,
        d.delta_calls,
        d.delta_total_exec_time_ms,
        d.delta_total_plan_time_ms,
        d.delta_plans,
        d.delta_rows,
        d.delta_shared_blks_hit,
        d.delta_shared_blks_read,
        d.delta_shared_blks_dirtied,
        d.delta_shared_blks_written,
        d.delta_temp_blks_read,
        d.delta_temp_blks_written,
        d.delta_wal_records,
        d.delta_wal_bytes,
        d.interval_mean_exec_time_ms,
        d.interval_seconds
    FROM pg_slow_delta(start_ref, end_ref, 2147483647) AS d;
$$;

COMMENT ON FUNCTION pg_slow_interval_rows(text, text) IS
    'Internal helper: full interval delta set for regression comparison';

REVOKE ALL ON FUNCTION pg_slow_interval_rows(text, text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION pg_slow_interval_rows(text, text) TO PUBLIC;

-- ---------------------------------------------------------------------------
-- Regressions: compare two independent intervals
-- ---------------------------------------------------------------------------

CREATE FUNCTION pg_slow_regressions(
    baseline_start text,
    baseline_end text,
    current_start text,
    current_end text,
    result_limit integer DEFAULT 50,
    min_calls integer DEFAULT 20,
    relative_latency_threshold double precision DEFAULT 0.20,
    absolute_latency_threshold_ms double precision DEFAULT 1.0
)
RETURNS TABLE (
    dbid oid,
    userid oid,
    queryid bigint,
    toplevel boolean,
    query text,
    comparison_status text,
    classifications text[],
    resource_signals text[],
    baseline_calls bigint,
    current_calls bigint,
    baseline_mean_exec_time_ms double precision,
    current_mean_exec_time_ms double precision,
    abs_latency_diff_ms double precision,
    rel_latency_diff double precision,
    baseline_calls_per_sec double precision,
    current_calls_per_sec double precision,
    baseline_exec_time_per_sec double precision,
    current_exec_time_per_sec double precision,
    estimated_latency_impact_ms double precision,
    baseline_shared_blks_read_per_call double precision,
    current_shared_blks_read_per_call double precision,
    baseline_temp_blks_per_call double precision,
    current_temp_blks_per_call double precision,
    baseline_wal_bytes_per_call double precision,
    current_wal_bytes_per_call double precision,
    baseline_hit_ratio double precision,
    current_hit_ratio double precision,
    baseline_interval_seconds double precision,
    current_interval_seconds double precision
)
LANGUAGE plpgsql
STABLE
SET search_path FROM CURRENT
AS $$
DECLARE
    v_limit integer;
    v_min_calls integer;
    v_rel double precision;
    v_abs double precision;
BEGIN
    IF baseline_start IS NULL OR baseline_end IS NULL
       OR current_start IS NULL OR current_end IS NULL THEN
        RAISE EXCEPTION 'pg_slow_regressions: snapshot references must not be NULL';
    END IF;
    IF result_limit IS NULL OR result_limit < 0 THEN
        RAISE EXCEPTION 'pg_slow_regressions: result_limit must be >= 0';
    END IF;
    IF min_calls IS NULL OR min_calls < 0 THEN
        RAISE EXCEPTION 'pg_slow_regressions: min_calls must be >= 0';
    END IF;
    IF relative_latency_threshold IS NULL OR relative_latency_threshold < 0 THEN
        RAISE EXCEPTION 'pg_slow_regressions: relative_latency_threshold must be >= 0';
    END IF;
    IF absolute_latency_threshold_ms IS NULL OR absolute_latency_threshold_ms < 0 THEN
        RAISE EXCEPTION 'pg_slow_regressions: absolute_latency_threshold_ms must be >= 0';
    END IF;

    v_limit := result_limit;
    v_min_calls := min_calls;
    v_rel := relative_latency_threshold;
    v_abs := absolute_latency_threshold_ms;

    RETURN QUERY
    WITH
    b AS (
        SELECT * FROM pg_slow_interval_rows(baseline_start, baseline_end)
    ),
    c AS (
        SELECT * FROM pg_slow_interval_rows(current_start, current_end)
    ),
    joined AS (
        SELECT
            COALESCE(c.dbid, b.dbid) AS dbid,
            COALESCE(c.userid, b.userid) AS userid,
            COALESCE(c.queryid, b.queryid) AS queryid,
            COALESCE(c.toplevel, b.toplevel) AS toplevel,
            COALESCE(c.query, b.query) AS query,
            b.status AS b_status,
            c.status AS c_status,
            b.delta_calls AS b_calls,
            c.delta_calls AS c_calls,
            b.delta_total_exec_time_ms AS b_exec,
            c.delta_total_exec_time_ms AS c_exec,
            b.interval_mean_exec_time_ms AS b_mean,
            c.interval_mean_exec_time_ms AS c_mean,
            b.delta_shared_blks_hit AS b_hit,
            c.delta_shared_blks_hit AS c_hit,
            b.delta_shared_blks_read AS b_read,
            c.delta_shared_blks_read AS c_read,
            b.delta_temp_blks_read AS b_tr,
            c.delta_temp_blks_read AS c_tr,
            b.delta_temp_blks_written AS b_tw,
            c.delta_temp_blks_written AS c_tw,
            b.delta_wal_bytes AS b_wb,
            c.delta_wal_bytes AS c_wb,
            b.delta_total_plan_time_ms AS b_plan,
            c.delta_total_plan_time_ms AS c_plan,
            b.delta_rows AS b_rows,
            c.delta_rows AS c_rows,
            b.interval_seconds AS b_secs,
            c.interval_seconds AS c_secs
        FROM b
        FULL OUTER JOIN c
          ON b.dbid = c.dbid
         AND b.userid = c.userid
         AND b.queryid = c.queryid
         AND b.toplevel = c.toplevel
    ),
    scored AS (
        SELECT
            j.*,
            CASE
                WHEN j.b_status IS NULL AND j.c_status IN ('VALID', 'NEW_ENTRY') THEN 'NEW_ENTRY'
                WHEN j.c_status IS NULL AND j.b_status IN ('VALID', 'MISSING_ENTRY') THEN 'MISSING_ENTRY'
                WHEN j.b_status IS NOT NULL AND j.b_status <> 'VALID' THEN 'INCOMPARABLE'
                WHEN j.c_status IS NOT NULL AND j.c_status <> 'VALID' THEN 'INCOMPARABLE'
                WHEN j.b_status = 'VALID' AND j.c_status = 'VALID' THEN 'VALID'
                ELSE 'INCOMPARABLE'
            END AS comparison_status,
            CASE WHEN j.b_secs > 0 AND j.b_calls IS NOT NULL
                 THEN j.b_calls::double precision / j.b_secs END AS b_cps,
            CASE WHEN j.c_secs > 0 AND j.c_calls IS NOT NULL
                 THEN j.c_calls::double precision / j.c_secs END AS c_cps,
            CASE WHEN j.b_secs > 0 AND j.b_exec IS NOT NULL
                 THEN j.b_exec / j.b_secs END AS b_eps,
            CASE WHEN j.c_secs > 0 AND j.c_exec IS NOT NULL
                 THEN j.c_exec / j.c_secs END AS c_eps,
            CASE WHEN j.b_calls > 0 AND j.b_read IS NOT NULL
                 THEN j.b_read::double precision / j.b_calls END AS b_read_pc,
            CASE WHEN j.c_calls > 0 AND j.c_read IS NOT NULL
                 THEN j.c_read::double precision / j.c_calls END AS c_read_pc,
            CASE WHEN j.b_calls > 0 AND j.b_tr IS NOT NULL AND j.b_tw IS NOT NULL
                 THEN (j.b_tr + j.b_tw)::double precision / j.b_calls END AS b_temp_pc,
            CASE WHEN j.c_calls > 0 AND j.c_tr IS NOT NULL AND j.c_tw IS NOT NULL
                 THEN (j.c_tr + j.c_tw)::double precision / j.c_calls END AS c_temp_pc,
            CASE WHEN j.b_calls > 0 AND j.b_wb IS NOT NULL
                 THEN j.b_wb::double precision / j.b_calls END AS b_wal_pc,
            CASE WHEN j.c_calls > 0 AND j.c_wb IS NOT NULL
                 THEN j.c_wb::double precision / j.c_calls END AS c_wal_pc,
            CASE WHEN (COALESCE(j.b_hit,0) + COALESCE(j.b_read,0)) > 0
                 THEN j.b_hit::double precision / (j.b_hit + j.b_read)::double precision END AS b_hit_r,
            CASE WHEN (COALESCE(j.c_hit,0) + COALESCE(j.c_read,0)) > 0
                 THEN j.c_hit::double precision / (j.c_hit + j.c_read)::double precision END AS c_hit_r
        FROM joined j
    ),
    labeled AS (
        SELECT
            s.*,
            CASE WHEN s.comparison_status = 'VALID'
                      AND s.b_mean IS NOT NULL AND s.c_mean IS NOT NULL
                 THEN s.c_mean - s.b_mean END AS abs_lat,
            CASE WHEN s.comparison_status = 'VALID'
                      AND s.b_mean IS NOT NULL AND s.b_mean > 0 AND s.c_mean IS NOT NULL
                 THEN (s.c_mean - s.b_mean) / s.b_mean END AS rel_lat,
            CASE WHEN s.comparison_status = 'VALID'
                      AND s.b_mean IS NOT NULL AND s.c_mean IS NOT NULL AND s.c_calls IS NOT NULL
                 THEN (s.c_mean - s.b_mean) * s.c_calls::double precision END AS impact
        FROM scored s
    ),
    classified AS (
        SELECT
            l.*,
            ARRAY_REMOVE(ARRAY[
                CASE
                    WHEN l.comparison_status = 'NEW_ENTRY' THEN 'NEWLY_OBSERVED'
                    WHEN l.comparison_status = 'MISSING_ENTRY' THEN 'NOT_OBSERVED'
                    WHEN l.comparison_status = 'INCOMPARABLE' THEN 'INCOMPARABLE'
                    WHEN l.comparison_status = 'UNCERTAIN' THEN 'INSUFFICIENT_DATA'
                    WHEN l.comparison_status = 'VALID'
                         AND (COALESCE(l.b_calls,0) < v_min_calls OR COALESCE(l.c_calls,0) < v_min_calls)
                        THEN 'INSUFFICIENT_DATA'
                    WHEN l.comparison_status = 'VALID'
                         AND l.abs_lat IS NOT NULL AND l.rel_lat IS NOT NULL
                         AND l.abs_lat >= v_abs AND l.rel_lat >= v_rel
                        THEN 'LATENCY_REGRESSION'
                    WHEN l.comparison_status = 'VALID'
                         AND l.abs_lat IS NOT NULL AND l.rel_lat IS NOT NULL
                         AND l.abs_lat <= -v_abs AND l.rel_lat <= -v_rel
                        THEN 'LATENCY_IMPROVEMENT'
                END,
                CASE
                    WHEN l.comparison_status = 'VALID'
                         AND COALESCE(l.b_calls,0) >= v_min_calls
                         AND COALESCE(l.c_calls,0) >= v_min_calls
                         AND l.b_cps IS NOT NULL AND l.c_cps IS NOT NULL
                         AND l.b_cps > 0
                         AND (l.c_cps - l.b_cps) / l.b_cps >= v_rel
                         AND NOT (
                             l.abs_lat IS NOT NULL AND l.rel_lat IS NOT NULL
                             AND l.abs_lat >= v_abs AND l.rel_lat >= v_rel
                         )
                        THEN 'VOLUME_INCREASE'
                    WHEN l.comparison_status = 'VALID'
                         AND COALESCE(l.b_calls,0) >= v_min_calls
                         AND COALESCE(l.c_calls,0) >= v_min_calls
                         AND l.b_cps IS NOT NULL AND l.c_cps IS NOT NULL
                         AND l.b_cps > 0
                         AND (l.c_cps - l.b_cps) / l.b_cps <= -v_rel
                         AND NOT (
                             l.abs_lat IS NOT NULL AND l.rel_lat IS NOT NULL
                             AND l.abs_lat <= -v_abs AND l.rel_lat <= -v_rel
                         )
                        THEN 'VOLUME_DECREASE'
                END,
                CASE
                    WHEN l.comparison_status = 'VALID'
                         AND COALESCE(l.b_calls,0) >= v_min_calls
                         AND COALESCE(l.c_calls,0) >= v_min_calls
                         AND (
                             (l.b_read_pc IS NOT NULL AND l.c_read_pc IS NOT NULL
                              AND l.b_read_pc >= 10 AND l.c_read_pc >= l.b_read_pc * (1 + v_rel)
                              AND (l.c_read_pc - l.b_read_pc) >= 5)
                             OR
                             (l.b_temp_pc IS NOT NULL AND l.c_temp_pc IS NOT NULL
                              AND l.b_temp_pc >= 1 AND l.c_temp_pc >= l.b_temp_pc * (1 + v_rel)
                              AND (l.c_temp_pc - l.b_temp_pc) >= 1)
                             OR
                             (l.b_wal_pc IS NOT NULL AND l.c_wal_pc IS NOT NULL
                              AND l.b_wal_pc >= 1024 AND l.c_wal_pc >= l.b_wal_pc * (1 + v_rel))
                         )
                        THEN 'RESOURCE_REGRESSION'
                END,
                CASE
                    WHEN l.comparison_status = 'VALID'
                         AND COALESCE(l.b_calls,0) >= v_min_calls
                         AND COALESCE(l.c_calls,0) >= v_min_calls
                         AND l.abs_lat IS NOT NULL AND l.rel_lat IS NOT NULL
                         AND abs(l.abs_lat) < v_abs
                         AND abs(l.rel_lat) < v_rel
                         AND l.b_cps IS NOT NULL AND l.c_cps IS NOT NULL
                         AND l.b_cps > 0
                         AND abs((l.c_cps - l.b_cps) / l.b_cps) < v_rel
                        THEN 'STABLE'
                END
            ], NULL) AS classifications,
            ARRAY_REMOVE(ARRAY[
                CASE WHEN l.comparison_status = 'VALID'
                          AND COALESCE(l.b_calls,0) >= v_min_calls
                          AND COALESCE(l.c_calls,0) >= v_min_calls
                          AND l.b_read_pc IS NOT NULL AND l.c_read_pc IS NOT NULL
                          AND l.b_read_pc >= 10
                          AND l.c_read_pc >= l.b_read_pc * (1 + v_rel)
                          AND (l.c_read_pc - l.b_read_pc) >= 5
                     THEN 'BLOCK_READS_INCREASE' END,
                CASE WHEN l.comparison_status = 'VALID'
                          AND COALESCE(l.b_calls,0) >= v_min_calls
                          AND COALESCE(l.c_calls,0) >= v_min_calls
                          AND l.b_temp_pc IS NOT NULL AND l.c_temp_pc IS NOT NULL
                          AND l.b_temp_pc >= 1
                          AND l.c_temp_pc >= l.b_temp_pc * (1 + v_rel)
                          AND (l.c_temp_pc - l.b_temp_pc) >= 1
                     THEN 'TEMP_ACTIVITY_INCREASE' END,
                CASE WHEN l.comparison_status = 'VALID'
                          AND COALESCE(l.b_calls,0) >= v_min_calls
                          AND COALESCE(l.c_calls,0) >= v_min_calls
                          AND l.b_wal_pc IS NOT NULL AND l.c_wal_pc IS NOT NULL
                          AND l.b_wal_pc >= 1024
                          AND l.c_wal_pc >= l.b_wal_pc * (1 + v_rel)
                     THEN 'WAL_INCREASE' END,
                CASE WHEN l.comparison_status = 'VALID'
                          AND COALESCE(l.b_calls,0) >= v_min_calls
                          AND COALESCE(l.c_calls,0) >= v_min_calls
                          AND l.b_exec > 0 AND l.c_exec > 0
                          AND l.b_plan IS NOT NULL AND l.c_plan IS NOT NULL
                          AND (l.c_plan / NULLIF(l.c_exec,0)) >= (l.b_plan / NULLIF(l.b_exec,0)) * (1 + v_rel)
                          AND (l.c_plan / NULLIF(l.c_calls,0)) - (l.b_plan / NULLIF(l.b_calls,0)) >= 0.5
                     THEN 'PLANNING_OVERHEAD_INCREASE' END,
                CASE WHEN l.comparison_status = 'VALID'
                          AND COALESCE(l.b_calls,0) >= v_min_calls
                          AND COALESCE(l.c_calls,0) >= v_min_calls
                          AND l.b_rows IS NOT NULL AND l.c_rows IS NOT NULL
                          AND l.b_calls > 0 AND l.c_calls > 0
                          AND abs((l.c_rows::double precision / l.c_calls)
                                  - (l.b_rows::double precision / l.b_calls))
                              / NULLIF(l.b_rows::double precision / l.b_calls, 0) >= v_rel
                          AND abs((l.c_rows::double precision / l.c_calls)
                                  - (l.b_rows::double precision / l.b_calls)) >= 1
                     THEN 'ROWS_PER_CALL_CHANGE' END,
                CASE WHEN l.comparison_status = 'VALID'
                          AND COALESCE(l.b_calls,0) >= v_min_calls
                          AND COALESCE(l.c_calls,0) >= v_min_calls
                          AND l.b_hit_r IS NOT NULL AND l.c_hit_r IS NOT NULL
                          AND (COALESCE(l.b_hit,0) + COALESCE(l.b_read,0)) >= 1000
                          AND (COALESCE(l.c_hit,0) + COALESCE(l.c_read,0)) >= 1000
                          AND l.c_hit_r <= l.b_hit_r - 0.05
                     THEN 'BUFFER_HIT_RATIO_DECREASE' END
            ], NULL) AS resource_signals
        FROM labeled l
    )
    SELECT
        x.dbid,
        x.userid,
        x.queryid,
        x.toplevel,
        x.query,
        x.comparison_status,
        x.classifications,
        x.resource_signals,
        x.b_calls,
        x.c_calls,
        x.b_mean,
        x.c_mean,
        x.abs_lat,
        x.rel_lat,
        x.b_cps,
        x.c_cps,
        x.b_eps,
        x.c_eps,
        x.impact,
        x.b_read_pc,
        x.c_read_pc,
        x.b_temp_pc,
        x.c_temp_pc,
        x.b_wal_pc,
        x.c_wal_pc,
        CASE WHEN x.b_hit_r IS NULL THEN NULL ELSE round(x.b_hit_r::numeric, 6)::double precision END,
        CASE WHEN x.c_hit_r IS NULL THEN NULL ELSE round(x.c_hit_r::numeric, 6)::double precision END,
        x.b_secs,
        x.c_secs
    FROM classified x
    ORDER BY
        x.impact DESC NULLS LAST,
        x.c_exec DESC NULLS LAST,
        x.queryid,
        x.dbid,
        x.userid,
        x.toplevel
    LIMIT v_limit;
END;
$$;

COMMENT ON FUNCTION pg_slow_regressions(text, text, text, text, integer, integer, double precision, double precision) IS
    'Compare two independent snapshot intervals; rank by estimated execution-time impact';

REVOKE ALL ON FUNCTION pg_slow_regressions(text, text, text, text, integer, integer, double precision, double precision) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION pg_slow_regressions(text, text, text, text, integer, integer, double precision, double precision) TO PUBLIC;

-- ---------------------------------------------------------------------------
-- Comparison summary
-- ---------------------------------------------------------------------------

CREATE FUNCTION pg_slow_compare_summary(
    baseline_start text,
    baseline_end text,
    current_start text,
    current_end text,
    min_calls integer DEFAULT 20,
    relative_latency_threshold double precision DEFAULT 0.20,
    absolute_latency_threshold_ms double precision DEFAULT 1.0
)
RETURNS TABLE (
    baseline_interval_seconds double precision,
    current_interval_seconds double precision,
    baseline_total_calls bigint,
    current_total_calls bigint,
    baseline_calls_per_sec double precision,
    current_calls_per_sec double precision,
    baseline_weighted_mean_exec_time_ms double precision,
    current_weighted_mean_exec_time_ms double precision,
    baseline_exec_time_per_sec double precision,
    current_exec_time_per_sec double precision,
    comparable_statements bigint,
    regressions bigint,
    improvements bigint,
    newly_observed bigint,
    missing_entries bigint,
    uncertain_or_incomparable bigint,
    estimated_latency_impact_ms double precision
)
LANGUAGE plpgsql
STABLE
SET search_path FROM CURRENT
AS $$
BEGIN
    RETURN QUERY
    WITH r AS (
        SELECT *
        FROM pg_slow_regressions(
            baseline_start, baseline_end, current_start, current_end,
            2147483647, min_calls, relative_latency_threshold, absolute_latency_threshold_ms
        )
    ),
    b AS (
        SELECT * FROM pg_slow_interval_rows(baseline_start, baseline_end)
        WHERE status = 'VALID'
    ),
    c AS (
        SELECT * FROM pg_slow_interval_rows(current_start, current_end)
        WHERE status = 'VALID'
    ),
    bagg AS (
        SELECT
            COALESCE(MAX(interval_seconds), 0::double precision) AS secs,
            COALESCE(SUM(delta_calls), 0)::bigint AS calls,
            COALESCE(SUM(delta_total_exec_time_ms), 0::double precision) AS exec
        FROM b
    ),
    cagg AS (
        SELECT
            COALESCE(MAX(interval_seconds), 0::double precision) AS secs,
            COALESCE(SUM(delta_calls), 0)::bigint AS calls,
            COALESCE(SUM(delta_total_exec_time_ms), 0::double precision) AS exec
        FROM c
    )
    SELECT
        ba.secs,
        ca.secs,
        ba.calls,
        ca.calls,
        CASE WHEN ba.secs > 0 THEN ba.calls::double precision / ba.secs END,
        CASE WHEN ca.secs > 0 THEN ca.calls::double precision / ca.secs END,
        CASE WHEN ba.calls > 0 THEN ba.exec / ba.calls::double precision END,
        CASE WHEN ca.calls > 0 THEN ca.exec / ca.calls::double precision END,
        CASE WHEN ba.secs > 0 THEN ba.exec / ba.secs END,
        CASE WHEN ca.secs > 0 THEN ca.exec / ca.secs END,
        (SELECT count(*) FROM r WHERE r.comparison_status = 'VALID')::bigint,
        (SELECT count(*) FROM r WHERE 'LATENCY_REGRESSION' = ANY (r.classifications))::bigint,
        (SELECT count(*) FROM r WHERE 'LATENCY_IMPROVEMENT' = ANY (r.classifications))::bigint,
        (SELECT count(*) FROM r WHERE 'NEWLY_OBSERVED' = ANY (r.classifications))::bigint,
        (SELECT count(*) FROM r WHERE 'NOT_OBSERVED' = ANY (r.classifications))::bigint,
        (SELECT count(*) FROM r
          WHERE r.comparison_status IN ('INCOMPARABLE', 'UNCERTAIN')
             OR 'INSUFFICIENT_DATA' = ANY (r.classifications)
             OR 'INCOMPARABLE' = ANY (r.classifications))::bigint,
        (SELECT COALESCE(SUM(r.estimated_latency_impact_ms), 0::double precision)
         FROM r
         WHERE r.comparison_status = 'VALID'
           AND r.estimated_latency_impact_ms IS NOT NULL)
    FROM bagg ba
    CROSS JOIN cagg ca;
END;
$$;

COMMENT ON FUNCTION pg_slow_compare_summary(text, text, text, text, integer, double precision, double precision) IS
    'Workload-wide summary of two interval comparisons with regression counts and estimated impact';

REVOKE ALL ON FUNCTION pg_slow_compare_summary(text, text, text, text, integer, double precision, double precision) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION pg_slow_compare_summary(text, text, text, text, integer, double precision, double precision) TO PUBLIC;

-- ---------------------------------------------------------------------------
-- Storage inspection and pruning
-- ---------------------------------------------------------------------------

CREATE FUNCTION pg_slow_storage()
RETURNS TABLE (
    snapshot_count bigint,
    statement_row_count bigint,
    snapshots_bytes bigint,
    statements_bytes bigint,
    total_bytes bigint,
    snapshots_pretty text,
    statements_pretty text,
    total_pretty text
)
LANGUAGE sql
STABLE
SET search_path FROM CURRENT
AS $$
    SELECT
        (SELECT count(*) FROM pg_slow_snapshot)::bigint,
        (SELECT count(*) FROM pg_slow_snapshot_stmt)::bigint,
        pg_catalog.pg_total_relation_size('pg_slow_snapshot'::regclass),
        pg_catalog.pg_total_relation_size('pg_slow_snapshot_stmt'::regclass),
        pg_catalog.pg_total_relation_size('pg_slow_snapshot'::regclass)
            + pg_catalog.pg_total_relation_size('pg_slow_snapshot_stmt'::regclass),
        pg_catalog.pg_size_pretty(pg_catalog.pg_total_relation_size('pg_slow_snapshot'::regclass)),
        pg_catalog.pg_size_pretty(pg_catalog.pg_total_relation_size('pg_slow_snapshot_stmt'::regclass)),
        pg_catalog.pg_size_pretty(
            pg_catalog.pg_total_relation_size('pg_slow_snapshot'::regclass)
            + pg_catalog.pg_total_relation_size('pg_slow_snapshot_stmt'::regclass)
        );
$$;

COMMENT ON FUNCTION pg_slow_storage() IS
    'Report snapshot table row counts and physical relation sizes via pg_total_relation_size';

REVOKE ALL ON FUNCTION pg_slow_storage() FROM PUBLIC;
GRANT EXECUTE ON FUNCTION pg_slow_storage() TO PUBLIC;

CREATE FUNCTION pg_slow_prune_snapshots(
    keep_last integer,
    dry_run boolean DEFAULT false
)
RETURNS TABLE (
    deleted_count bigint,
    deleted_snapshot_ids bigint[],
    dry_run_mode boolean
)
LANGUAGE plpgsql
VOLATILE
SET search_path FROM CURRENT
AS $$
DECLARE
    v_ids bigint[];
    v_deleted bigint := 0;
BEGIN
    IF keep_last IS NULL OR keep_last < 0 THEN
        RAISE EXCEPTION 'pg_slow_prune_snapshots: keep_last must be >= 0';
    END IF;
    IF dry_run IS NULL THEN
        RAISE EXCEPTION 'pg_slow_prune_snapshots: dry_run must not be NULL';
    END IF;

    SELECT coalesce(array_agg(s.snapshot_id ORDER BY s.snapshot_id), ARRAY[]::bigint[])
    INTO v_ids
    FROM (
        SELECT sn.snapshot_id
        FROM pg_slow_snapshot sn
        ORDER BY sn.snapshot_id DESC
        OFFSET keep_last
    ) s;

    IF dry_run THEN
        RETURN QUERY SELECT coalesce(cardinality(v_ids), 0)::bigint, v_ids, true;
        RETURN;
    END IF;

    IF cardinality(v_ids) > 0 THEN
        DELETE FROM pg_slow_snapshot sn WHERE sn.snapshot_id = ANY (v_ids);
        GET DIAGNOSTICS v_deleted = ROW_COUNT;
    END IF;

    RETURN QUERY SELECT v_deleted, v_ids, false;
END;
$$;

COMMENT ON FUNCTION pg_slow_prune_snapshots(integer, boolean) IS
    'Delete oldest snapshots beyond keep_last (by snapshot_id); dry_run previews without deleting';

REVOKE ALL ON FUNCTION pg_slow_prune_snapshots(integer, boolean) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION pg_slow_prune_snapshots(integer, boolean) TO PUBLIC;

/* pg_slow 0.4.0 additions — live lock / wait / contention diagnostics
 *
 * Read-only SECURITY INVOKER helpers over pg_stat_activity, pg_locks,
 * pg_blocking_pids(), replication/prepared-xact catalogs, and settings.
 * No new persistent tables. No session cancel/terminate wrappers.
 *
 * Observations are point-in-time and not guaranteed atomic under concurrency.
 * Call pg_blocking_pids() only for Lock wait candidates; materialize edges once.
 */

-- ---------------------------------------------------------------------------
-- Helpers
-- ---------------------------------------------------------------------------

CREATE FUNCTION pg_slow_activity_scope_ok(
    activity_datname name,
    scope text
)
RETURNS boolean
LANGUAGE sql
STABLE
PARALLEL SAFE
SET search_path FROM CURRENT
AS $$
    SELECT CASE
        WHEN lower(btrim(scope)) = 'all_databases' THEN true
        WHEN activity_datname IS NULL THEN true
        ELSE activity_datname = pg_catalog.current_database()
    END;
$$;

COMMENT ON FUNCTION pg_slow_activity_scope_ok(name, text) IS
    'True when a pg_stat_activity.datname matches the requested diagnostic scope';

REVOKE ALL ON FUNCTION pg_slow_activity_scope_ok(name, text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION pg_slow_activity_scope_ok(name, text) TO PUBLIC;

CREATE FUNCTION pg_slow_relation_label(
    lock_database oid,
    lock_relation oid
)
RETURNS text
LANGUAGE sql
STABLE
PARALLEL SAFE
SET search_path FROM CURRENT
AS $$
    SELECT CASE
        WHEN lock_relation IS NULL THEN NULL
        WHEN lock_database IS DISTINCT FROM (
            SELECT d.oid FROM pg_catalog.pg_database d
            WHERE d.datname = pg_catalog.current_database()
        ) THEN NULL
        ELSE lock_relation::pg_catalog.regclass::text
    END;
$$;

COMMENT ON FUNCTION pg_slow_relation_label(oid, oid) IS
    'Relation name only when the lock database is the current database; else NULL';

REVOKE ALL ON FUNCTION pg_slow_relation_label(oid, oid) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION pg_slow_relation_label(oid, oid) TO PUBLIC;

-- ---------------------------------------------------------------------------
-- Blocking edges (authoritative via pg_blocking_pids)
-- ---------------------------------------------------------------------------

CREATE FUNCTION pg_slow_blocking(
    scope text DEFAULT 'current_database'
)
RETURNS TABLE (
    datname name,
    blocked_pid integer,
    blocking_pid integer,
    blocked_user name,
    blocking_user name,
    blocked_application_name text,
    blocking_application_name text,
    blocked_query text,
    blocking_query text,
    blocked_state text,
    blocking_state text,
    wait_event_type text,
    wait_event text,
    blocked_query_age interval,
    blocking_xact_age interval,
    lock_wait_age interval,
    blocked_backend_type text,
    blocking_backend_type text,
    relation_name text,
    locktype text,
    lock_mode text,
    observation_status text
)
LANGUAGE plpgsql
STABLE
SET search_path FROM CURRENT
AS $$
DECLARE
    v_scope text;
BEGIN
    IF scope IS NULL THEN
        RAISE EXCEPTION 'pg_slow_blocking: scope must not be NULL';
    END IF;
    v_scope := lower(btrim(scope));
    IF v_scope NOT IN ('current_database', 'all_databases') THEN
        RAISE EXCEPTION
            'pg_slow_blocking: unsupported scope "%" (supported: current_database, all_databases)',
            scope;
    END IF;

    RETURN QUERY
    WITH
    candidates AS (
        SELECT a.*
        FROM pg_catalog.pg_stat_activity AS a
        WHERE a.pid IS DISTINCT FROM pg_catalog.pg_backend_pid()
          AND a.wait_event_type = 'Lock'
          AND pg_slow_activity_scope_ok(a.datname, v_scope)
    ),
    edges AS MATERIALIZED (
        SELECT
            c.pid AS blocked_pid,
            b.blocker_pid AS blocking_pid
        FROM candidates AS c
        CROSS JOIN LATERAL pg_catalog.unnest(pg_catalog.pg_blocking_pids(c.pid))
            AS b(blocker_pid)
    ),
    blocked_lock AS (
        SELECT DISTINCT ON (l.pid)
            l.pid,
            l.locktype,
            l.mode,
            l.relation,
            l.database,
            l.waitstart
        FROM pg_catalog.pg_locks AS l
        WHERE NOT l.granted
          AND l.pid IN (SELECT e.blocked_pid FROM edges e)
        ORDER BY l.pid, l.waitstart NULLS LAST
    )
    SELECT
        ba.datname,
        e.blocked_pid,
        e.blocking_pid,
        ba.usename,
        bl.usename,
        ba.application_name,
        bl.application_name,
        ba.query,
        CASE
            WHEN e.blocking_pid = 0 THEN NULL
            ELSE bl.query
        END,
        ba.state,
        CASE
            WHEN e.blocking_pid = 0 THEN 'prepared transaction'
            ELSE bl.state
        END,
        ba.wait_event_type,
        ba.wait_event,
        CASE WHEN ba.query_start IS NULL THEN NULL
             ELSE pg_catalog.now() - ba.query_start END,
        CASE
            WHEN e.blocking_pid = 0 THEN NULL
            WHEN bl.xact_start IS NULL THEN NULL
            ELSE pg_catalog.now() - bl.xact_start
        END,
        CASE WHEN lk.waitstart IS NULL THEN NULL
             ELSE pg_catalog.now() - lk.waitstart END,
        ba.backend_type,
        CASE
            WHEN e.blocking_pid = 0 THEN 'prepared transaction'
            ELSE bl.backend_type
        END,
        pg_slow_relation_label(lk.database, lk.relation),
        lk.locktype,
        lk.mode,
        CASE
            WHEN e.blocking_pid = 0 THEN 'PREPARED_TRANSACTION_BLOCKER'
            WHEN bl.pid IS NULL THEN 'BLOCKER_GONE'
            ELSE 'OBSERVED'
        END
    FROM edges AS e
    JOIN pg_catalog.pg_stat_activity AS ba ON ba.pid = e.blocked_pid
    LEFT JOIN pg_catalog.pg_stat_activity AS bl
           ON bl.pid = e.blocking_pid AND e.blocking_pid <> 0
    LEFT JOIN blocked_lock AS lk ON lk.pid = e.blocked_pid
    ORDER BY
        e.blocking_pid,
        e.blocked_pid;
END;
$$;

COMMENT ON FUNCTION pg_slow_blocking(text) IS
    'Point-in-time blocked/blocking pairs from pg_blocking_pids(); wait age from pg_locks.waitstart when available';

REVOKE ALL ON FUNCTION pg_slow_blocking(text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION pg_slow_blocking(text) TO PUBLIC;

-- ---------------------------------------------------------------------------
-- Blocking tree / chains
-- ---------------------------------------------------------------------------

CREATE FUNCTION pg_slow_blocking_tree(
    scope text DEFAULT 'current_database',
    max_depth integer DEFAULT 16
)
RETURNS TABLE (
    root_blocking_pid integer,
    blocking_pid integer,
    blocked_pid integer,
    chain_depth integer,
    blocking_path text,
    direct_blocked_count bigint,
    transitive_blocked_count bigint,
    root_state text,
    root_xact_age interval,
    longest_lock_wait interval,
    blocking_classification text,
    observation_status text
)
LANGUAGE plpgsql
STABLE
SET search_path FROM CURRENT
AS $$
DECLARE
    v_scope text;
    v_max_depth integer;
BEGIN
    IF scope IS NULL THEN
        RAISE EXCEPTION 'pg_slow_blocking_tree: scope must not be NULL';
    END IF;
    v_scope := lower(btrim(scope));
    IF v_scope NOT IN ('current_database', 'all_databases') THEN
        RAISE EXCEPTION
            'pg_slow_blocking_tree: unsupported scope "%" (supported: current_database, all_databases)',
            scope;
    END IF;
    IF max_depth IS NULL OR max_depth < 1 THEN
        RAISE EXCEPTION 'pg_slow_blocking_tree: max_depth must be >= 1';
    END IF;
    IF max_depth > 64 THEN
        RAISE EXCEPTION 'pg_slow_blocking_tree: max_depth must be <= 64';
    END IF;
    v_max_depth := max_depth;

    RETURN QUERY
    WITH RECURSIVE
    edges AS MATERIALIZED (
        SELECT
            b.blocked_pid,
            b.blocking_pid,
            b.lock_wait_age,
            b.blocking_state,
            b.blocking_xact_age,
            b.observation_status
        FROM pg_slow_blocking(v_scope) AS b
    ),
    walk AS (
        SELECT
            e.blocking_pid AS root_blocking_pid,
            e.blocking_pid,
            e.blocked_pid,
            1 AS chain_depth,
            ARRAY[e.blocking_pid, e.blocked_pid] AS path_arr,
            e.lock_wait_age,
            false AS truncated,
            false AS cyclic
        FROM edges AS e
        WHERE NOT EXISTS (
            SELECT 1 FROM edges AS x WHERE x.blocked_pid = e.blocking_pid
        )
        UNION ALL
        SELECT
            w.root_blocking_pid,
            e.blocking_pid,
            e.blocked_pid,
            w.chain_depth + 1,
            w.path_arr || e.blocked_pid,
            e.lock_wait_age,
            (w.chain_depth + 1) >= v_max_depth AS truncated,
            e.blocked_pid = ANY (w.path_arr) AS cyclic
        FROM walk AS w
        JOIN edges AS e ON e.blocking_pid = w.blocked_pid
        WHERE w.chain_depth < v_max_depth
          AND NOT w.cyclic
          AND NOT (e.blocked_pid = ANY (w.path_arr))
    ),
    direct AS (
        SELECT e.blocking_pid, count(DISTINCT e.blocked_pid) AS direct_cnt
        FROM edges AS e
        GROUP BY e.blocking_pid
    ),
    roots AS (
        SELECT DISTINCT w.root_blocking_pid
        FROM walk AS w
    ),
    transitive AS (
        SELECT
            w.root_blocking_pid,
            count(DISTINCT w.blocked_pid) AS transitive_cnt,
            max(w.lock_wait_age) AS longest_wait,
            bool_or(w.truncated) AS truncated_any
        FROM walk AS w
        GROUP BY w.root_blocking_pid
    )
    SELECT
        w.root_blocking_pid,
        w.blocking_pid,
        w.blocked_pid,
        w.chain_depth,
        array_to_string(w.path_arr, ' -> '),
        COALESCE(d.direct_cnt, 0),
        COALESCE(t.transitive_cnt, 0),
        COALESCE(
            (SELECT e.blocking_state FROM edges e
             WHERE e.blocking_pid = w.root_blocking_pid LIMIT 1),
            CASE WHEN w.root_blocking_pid = 0 THEN 'prepared transaction' END
        ),
        (SELECT e.blocking_xact_age FROM edges e
         WHERE e.blocking_pid = w.root_blocking_pid LIMIT 1),
        t.longest_wait,
        CASE
            WHEN w.root_blocking_pid = 0 THEN 'PREPARED_TRANSACTION_ROOT'
            WHEN EXISTS (
                SELECT 1 FROM edges e
                WHERE e.blocking_pid = w.root_blocking_pid
                  AND e.observation_status = 'BLOCKER_GONE'
            ) THEN 'ROOT_GONE'
            ELSE 'ROOT_BLOCKER'
        END,
        CASE
            WHEN COALESCE(t.truncated_any, false) THEN 'TRAVERSAL_LIMIT_REACHED'
            WHEN w.cyclic THEN 'CYCLE_OBSERVED'
            ELSE 'COMPLETE'
        END
    FROM walk AS w
    LEFT JOIN direct AS d ON d.blocking_pid = w.blocking_pid
    LEFT JOIN transitive AS t ON t.root_blocking_pid = w.root_blocking_pid
    ORDER BY
        COALESCE(t.transitive_cnt, 0) DESC,
        t.longest_wait DESC NULLS LAST,
        w.root_blocking_pid,
        w.chain_depth,
        w.blocked_pid;
END;
$$;

COMMENT ON FUNCTION pg_slow_blocking_tree(text, integer) IS
    'Bounded blocking chains from a single materialized pg_blocking_pids observation; not a deadlock detector';

REVOKE ALL ON FUNCTION pg_slow_blocking_tree(text, integer) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION pg_slow_blocking_tree(text, integer) TO PUBLIC;

-- ---------------------------------------------------------------------------
-- Root blockers (incident-oriented)
-- ---------------------------------------------------------------------------

CREATE FUNCTION pg_slow_root_blockers(
    scope text DEFAULT 'current_database'
)
RETURNS TABLE (
    blocking_pid integer,
    datname name,
    usename name,
    application_name text,
    backend_type text,
    state text,
    xact_age interval,
    query_age interval,
    direct_blocked_sessions bigint,
    transitive_blocked_sessions bigint,
    longest_downstream_lock_wait interval,
    query text,
    signals text[],
    investigations text
)
LANGUAGE plpgsql
STABLE
SET search_path FROM CURRENT
AS $$
DECLARE
    v_scope text;
BEGIN
    IF scope IS NULL THEN
        RAISE EXCEPTION 'pg_slow_root_blockers: scope must not be NULL';
    END IF;
    v_scope := lower(btrim(scope));
    IF v_scope NOT IN ('current_database', 'all_databases') THEN
        RAISE EXCEPTION
            'pg_slow_root_blockers: unsupported scope "%" (supported: current_database, all_databases)',
            scope;
    END IF;

    RETURN QUERY
    WITH
    tree AS MATERIALIZED (
        SELECT * FROM pg_slow_blocking_tree(v_scope, 16)
    ),
    roots AS (
        SELECT
            t.root_blocking_pid AS blocking_pid,
            max(t.direct_blocked_count) AS direct_blocked_sessions,
            max(t.transitive_blocked_count) AS transitive_blocked_sessions,
            max(t.longest_lock_wait) AS longest_downstream_lock_wait,
            max(t.root_xact_age) AS xact_age,
            max(t.root_state) AS state
        FROM tree AS t
        GROUP BY t.root_blocking_pid
    )
    SELECT
        r.blocking_pid,
        a.datname,
        a.usename,
        a.application_name,
        COALESCE(a.backend_type,
                 CASE WHEN r.blocking_pid = 0 THEN 'prepared transaction' END),
        COALESCE(a.state, r.state),
        COALESCE(
            CASE WHEN a.xact_start IS NULL THEN NULL
                 ELSE pg_catalog.now() - a.xact_start END,
            r.xact_age
        ),
        CASE WHEN a.query_start IS NULL THEN NULL
             ELSE pg_catalog.now() - a.query_start END,
        r.direct_blocked_sessions,
        r.transitive_blocked_sessions,
        r.longest_downstream_lock_wait,
        a.query,
        ARRAY_REMOVE(ARRAY[
            'BLOCKING_CHAIN',
            CASE WHEN COALESCE(a.state, r.state) LIKE 'idle in transaction%'
                 THEN 'IDLE_TRANSACTION_BLOCKER' END,
            CASE WHEN r.longest_downstream_lock_wait >= interval '5 seconds'
                 THEN 'LONG_LOCK_WAIT' END,
            CASE WHEN r.blocking_pid = 0
                 THEN 'PREPARED_TRANSACTION_BLOCKER' END
        ], NULL),
        format(
            'Root blocker PID %s affects %s session(s) transitively (direct=%s). Review the transaction before considering cancel/terminate outside pg_slow.',
            r.blocking_pid,
            r.transitive_blocked_sessions,
            r.direct_blocked_sessions
        )
    FROM roots AS r
    LEFT JOIN pg_catalog.pg_stat_activity AS a
           ON a.pid = r.blocking_pid AND r.blocking_pid <> 0
    ORDER BY
        r.transitive_blocked_sessions DESC,
        r.longest_downstream_lock_wait DESC NULLS LAST,
        r.xact_age DESC NULLS LAST,
        r.blocking_pid;
END;
$$;

COMMENT ON FUNCTION pg_slow_root_blockers(text) IS
    'Compact root-blocker view ranked by transitive impact, wait age, and xact age';

REVOKE ALL ON FUNCTION pg_slow_root_blockers(text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION pg_slow_root_blockers(text) TO PUBLIC;

-- ---------------------------------------------------------------------------
-- Long-running transactions
-- ---------------------------------------------------------------------------

CREATE FUNCTION pg_slow_transactions(
    min_xact_age interval DEFAULT interval '5 minutes',
    scope text DEFAULT 'current_database'
)
RETURNS TABLE (
    pid integer,
    datname name,
    usename name,
    application_name text,
    state text,
    xact_start timestamptz,
    xact_age interval,
    query_start timestamptz,
    query_age interval,
    state_change timestamptz,
    state_age interval,
    backend_xid xid,
    backend_xmin xid,
    backend_xid_age integer,
    backend_xmin_age integer,
    wait_event_type text,
    wait_event text,
    is_blocked boolean,
    affected_sessions bigint,
    query text,
    signals text[],
    investigations text
)
LANGUAGE plpgsql
STABLE
SET search_path FROM CURRENT
AS $$
DECLARE
    v_scope text;
    v_min interval;
BEGIN
    IF min_xact_age IS NULL THEN
        RAISE EXCEPTION 'pg_slow_transactions: min_xact_age must not be NULL';
    END IF;
    IF scope IS NULL THEN
        RAISE EXCEPTION 'pg_slow_transactions: scope must not be NULL';
    END IF;
    v_min := min_xact_age;
    v_scope := lower(btrim(scope));
    IF v_scope NOT IN ('current_database', 'all_databases') THEN
        RAISE EXCEPTION
            'pg_slow_transactions: unsupported scope "%" (supported: current_database, all_databases)',
            scope;
    END IF;

    RETURN QUERY
    WITH
    edges AS MATERIALIZED (
        SELECT * FROM pg_slow_blocking(v_scope)
    ),
    act AS (
        SELECT a.*
        FROM pg_catalog.pg_stat_activity AS a
        WHERE a.pid IS DISTINCT FROM pg_catalog.pg_backend_pid()
          AND a.xact_start IS NOT NULL
          AND (pg_catalog.now() - a.xact_start) >= v_min
          AND pg_slow_activity_scope_ok(a.datname, v_scope)
    )
    SELECT
        a.pid,
        a.datname,
        a.usename,
        a.application_name,
        a.state,
        a.xact_start,
        pg_catalog.now() - a.xact_start,
        a.query_start,
        CASE WHEN a.query_start IS NULL THEN NULL
             ELSE pg_catalog.now() - a.query_start END,
        a.state_change,
        CASE WHEN a.state_change IS NULL THEN NULL
             ELSE pg_catalog.now() - a.state_change END,
        a.backend_xid,
        a.backend_xmin,
        CASE WHEN a.backend_xid IS NULL THEN NULL
             ELSE pg_catalog.age(a.backend_xid) END,
        CASE WHEN a.backend_xmin IS NULL THEN NULL
             ELSE pg_catalog.age(a.backend_xmin) END,
        a.wait_event_type,
        a.wait_event,
        EXISTS (SELECT 1 FROM edges e WHERE e.blocked_pid = a.pid),
        (SELECT count(DISTINCT e.blocked_pid) FROM edges e WHERE e.blocking_pid = a.pid),
        a.query,
        ARRAY_REMOVE(ARRAY[
            'LONG_RUNNING_TRANSACTION',
            CASE WHEN a.state = 'idle in transaction' THEN 'IDLE_IN_TRANSACTION' END,
            CASE WHEN a.state = 'idle in transaction (aborted)' THEN 'ABORTED_IDLE_TRANSACTION' END,
            CASE WHEN a.backend_xmin IS NOT NULL AND pg_catalog.age(a.backend_xmin) > 100000
                 THEN 'OLD_BACKEND_XMIN' END,
            CASE WHEN EXISTS (SELECT 1 FROM edges e WHERE e.blocking_pid = a.pid)
                 THEN 'BLOCKING_OTHER_SESSIONS' END,
            CASE WHEN a.wait_event_type = 'Lock' THEN 'WAITING_FOR_LOCK' END
        ], NULL),
        CASE
            WHEN a.state LIKE 'idle in transaction%' THEN
                'IDLE_IN_TRANSACTION: review the application transaction boundary; backups/analytics may be legitimate.'
            WHEN EXISTS (SELECT 1 FROM edges e WHERE e.blocking_pid = a.pid) THEN
                'BLOCKING_OTHER_SESSIONS: inspect blockers via pg_slow_root_blockers() before any manual intervention.'
            ELSE
                'LONG_RUNNING_TRANSACTION: verify whether the workload is expected (ETL, maintenance, analytics).'
        END
    FROM act AS a
    ORDER BY (pg_catalog.now() - a.xact_start) DESC, a.pid;
END;
$$;

COMMENT ON FUNCTION pg_slow_transactions(interval, text) IS
    'Long-running / idle-in-transaction backends with optional blocking signals; thresholds are investigative defaults';

REVOKE ALL ON FUNCTION pg_slow_transactions(interval, text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION pg_slow_transactions(interval, text) TO PUBLIC;

-- ---------------------------------------------------------------------------
-- Vacuum / xmin horizon candidates
-- ---------------------------------------------------------------------------

CREATE FUNCTION pg_slow_vacuum_horizon(
    min_xid_age integer DEFAULT 100000
)
RETURNS TABLE (
    source_type text,
    source_id text,
    datname name,
    xid_or_xmin text,
    xid_age integer,
    xact_age interval,
    state text,
    slot_name name,
    plugin name,
    signals text[],
    investigations text
)
LANGUAGE plpgsql
STABLE
SET search_path FROM CURRENT
AS $$
DECLARE
    v_min integer;
BEGIN
    IF min_xid_age IS NULL OR min_xid_age < 0 THEN
        RAISE EXCEPTION 'pg_slow_vacuum_horizon: min_xid_age must be >= 0';
    END IF;
    v_min := min_xid_age;

    RETURN QUERY
    WITH
    backends AS (
        SELECT
            'backend'::text AS source_type,
            a.pid::text AS source_id,
            a.datname,
            COALESCE(a.backend_xmin::text, a.backend_xid::text) AS xid_or_xmin,
            CASE
                WHEN a.backend_xmin IS NOT NULL THEN pg_catalog.age(a.backend_xmin)
                WHEN a.backend_xid IS NOT NULL THEN pg_catalog.age(a.backend_xid)
            END AS xid_age,
            CASE WHEN a.xact_start IS NULL THEN NULL
                 ELSE pg_catalog.now() - a.xact_start END AS xact_age,
            a.state,
            NULL::name AS slot_name,
            NULL::name AS plugin,
            CASE
                WHEN a.backend_xmin IS NOT NULL THEN 'OLD_BACKEND_XMIN'
                WHEN a.backend_xid IS NOT NULL THEN 'OLD_BACKEND_XID'
            END AS signal
        FROM pg_catalog.pg_stat_activity AS a
        WHERE a.pid IS DISTINCT FROM pg_catalog.pg_backend_pid()
          AND (
                (a.backend_xmin IS NOT NULL AND pg_catalog.age(a.backend_xmin) >= v_min)
             OR (a.backend_xid IS NOT NULL AND pg_catalog.age(a.backend_xid) >= v_min)
          )
    ),
    prepared AS (
        SELECT
            'prepared_xact'::text,
            p.gid::text,
            p.database::name,
            p.transaction::text,
            pg_catalog.age(p.transaction),
            pg_catalog.now() - p.prepared,
            'prepared'::text,
            NULL::name,
            NULL::name,
            'OLD_PREPARED_TRANSACTION'::text
        FROM pg_catalog.pg_prepared_xacts AS p
        WHERE pg_catalog.age(p.transaction) >= v_min
    ),
    slots AS (
        SELECT
            'replication_slot'::text,
            s.slot_name::text,
            s.database,
            COALESCE(s.xmin::text, s.catalog_xmin::text),
            CASE
                WHEN s.xmin IS NOT NULL THEN pg_catalog.age(s.xmin)
                WHEN s.catalog_xmin IS NOT NULL THEN pg_catalog.age(s.catalog_xmin)
            END,
            NULL::interval,
            s.slot_type::text,
            s.slot_name,
            s.plugin,
            CASE
                WHEN s.xmin IS NOT NULL AND pg_catalog.age(s.xmin) >= v_min
                    THEN 'REPLICATION_SLOT_XMIN_RETENTION'
                WHEN s.catalog_xmin IS NOT NULL AND pg_catalog.age(s.catalog_xmin) >= v_min
                    THEN 'REPLICATION_SLOT_CATALOG_XMIN_RETENTION'
            END
        FROM pg_catalog.pg_replication_slots AS s
        WHERE (
                (s.xmin IS NOT NULL AND pg_catalog.age(s.xmin) >= v_min)
             OR (s.catalog_xmin IS NOT NULL AND pg_catalog.age(s.catalog_xmin) >= v_min)
          )
    ),
    all_rows AS (
        SELECT * FROM backends
        UNION ALL
        SELECT * FROM prepared
        UNION ALL
        SELECT * FROM slots
    )
    SELECT
        r.source_type,
        r.source_id,
        r.datname,
        r.xid_or_xmin,
        r.xid_age,
        r.xact_age,
        r.state,
        r.slot_name,
        r.plugin,
        ARRAY[r.signal],
        CASE r.signal
            WHEN 'OLD_BACKEND_XMIN' THEN
                'OLD_BACKEND_XMIN: an old snapshot xmin may delay tuple cleanup; inspect the session workload. Do not assume a specific table is blocked.'
            WHEN 'OLD_BACKEND_XID' THEN
                'OLD_BACKEND_XID: an old backend XID is retained; verify whether the transaction is still expected.'
            WHEN 'OLD_PREPARED_TRANSACTION' THEN
                'OLD_PREPARED_TRANSACTION: inspect prepared transactions; do not roll back/commit automatically from pg_slow.'
            WHEN 'REPLICATION_SLOT_XMIN_RETENTION' THEN
                'REPLICATION_SLOT_XMIN_RETENTION: slot xmin retention can delay cleanup; inspect consumers before altering slots.'
            WHEN 'REPLICATION_SLOT_CATALOG_XMIN_RETENTION' THEN
                'REPLICATION_SLOT_CATALOG_XMIN_RETENTION: catalog_xmin retention differs from WAL retention; inspect logical decoding consumers.'
            ELSE 'Investigate the retention source carefully.'
        END
    FROM all_rows AS r
    WHERE r.signal IS NOT NULL
    ORDER BY r.xid_age DESC NULLS LAST, r.source_type, r.source_id;
END;
$$;

COMMENT ON FUNCTION pg_slow_vacuum_horizon(integer) IS
    'Candidates that may retain xids/xmins (backends, prepared xacts, replication slots); not proof of a specific vacuum failure';

REVOKE ALL ON FUNCTION pg_slow_vacuum_horizon(integer) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION pg_slow_vacuum_horizon(integer) TO PUBLIC;

-- ---------------------------------------------------------------------------
-- Wait-event snapshot
-- ---------------------------------------------------------------------------

CREATE FUNCTION pg_slow_waits(
    scope text DEFAULT 'current_database'
)
RETURNS TABLE (
    datname name,
    wait_event_type text,
    wait_event text,
    backend_type text,
    application_name text,
    session_count bigint,
    active_count bigint,
    waiting_count bigint,
    pct_of_observed numeric,
    max_query_age interval,
    max_xact_age interval,
    interpretation text
)
LANGUAGE plpgsql
STABLE
SET search_path FROM CURRENT
AS $$
DECLARE
    v_scope text;
    v_total bigint;
BEGIN
    IF scope IS NULL THEN
        RAISE EXCEPTION 'pg_slow_waits: scope must not be NULL';
    END IF;
    v_scope := lower(btrim(scope));
    IF v_scope NOT IN ('current_database', 'all_databases') THEN
        RAISE EXCEPTION
            'pg_slow_waits: unsupported scope "%" (supported: current_database, all_databases)',
            scope;
    END IF;

    SELECT count(*) INTO v_total
    FROM pg_catalog.pg_stat_activity AS a
    WHERE a.pid IS DISTINCT FROM pg_catalog.pg_backend_pid()
      AND pg_slow_activity_scope_ok(a.datname, v_scope);

    RETURN QUERY
    WITH base AS (
        SELECT
            a.datname,
            COALESCE(a.wait_event_type, '(none)') AS wait_event_type,
            COALESCE(a.wait_event, '(none)') AS wait_event,
            a.backend_type,
            COALESCE(a.application_name, '') AS application_name,
            a.state,
            a.wait_event_type IS NOT NULL AS is_waiting,
            a.query_start,
            a.xact_start
        FROM pg_catalog.pg_stat_activity AS a
        WHERE a.pid IS DISTINCT FROM pg_catalog.pg_backend_pid()
          AND pg_slow_activity_scope_ok(a.datname, v_scope)
    )
    SELECT
        b.datname,
        b.wait_event_type,
        b.wait_event,
        b.backend_type,
        NULLIF(b.application_name, ''),
        count(*)::bigint,
        count(*) FILTER (WHERE b.state = 'active')::bigint,
        count(*) FILTER (WHERE b.is_waiting)::bigint,
        CASE WHEN v_total > 0
             THEN round((count(*)::numeric * 100.0) / v_total::numeric, 1)
             ELSE 0 END,
        max(CASE WHEN b.query_start IS NULL THEN NULL
                 ELSE pg_catalog.now() - b.query_start END),
        max(CASE WHEN b.xact_start IS NULL THEN NULL
                 ELSE pg_catalog.now() - b.xact_start END),
        CASE
            WHEN b.wait_event_type = 'Lock' THEN
                'Lock waits observed; inspect pg_slow_root_blockers() if active sessions are waiting.'
            WHEN b.wait_event_type = 'LWLock' THEN
                'LWLock waits are point-in-time; investigate the named LWLock family if concentrated among active sessions.'
            WHEN b.wait_event_type = 'IO' THEN
                'IO waits among active sessions may indicate buffer/storage pressure; not cumulative IO time.'
            WHEN b.wait_event_type = 'Client' AND b.wait_event = 'ClientRead' THEN
                'ClientRead is often normal for idle clients waiting for the next command.'
            WHEN b.wait_event_type = '(none)'
                 AND count(*) FILTER (WHERE b.state = 'active') > 0 THEN
                'Active without a wait event is not confirmed CPU usage; the backend may be runnable or uninstrumented.'
            ELSE
                'Point-in-time wait-event observation only; not historical wait duration.'
        END
    FROM base AS b
    GROUP BY
        b.datname,
        b.wait_event_type,
        b.wait_event,
        b.backend_type,
        b.application_name
    ORDER BY count(*) DESC, b.wait_event_type, b.wait_event;
END;
$$;

COMMENT ON FUNCTION pg_slow_waits(text) IS
    'Aggregate current wait-event observations; does not fabricate wait durations';

REVOKE ALL ON FUNCTION pg_slow_waits(text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION pg_slow_waits(text) TO PUBLIC;

-- ---------------------------------------------------------------------------
-- Connections
-- ---------------------------------------------------------------------------

CREATE FUNCTION pg_slow_connections()
RETURNS TABLE (
    max_connections integer,
    superuser_reserved_connections integer,
    reserved_connections integer,
    observed_client_backends bigint,
    active_client_backends bigint,
    idle_client_backends bigint,
    idle_in_transaction_backends bigint,
    aborted_idle_in_transaction_backends bigint,
    waiting_active_client_backends bigint,
    connection_utilization_pct numeric,
    nonclient_backends bigint,
    parallel_workers bigint,
    autovacuum_workers bigint,
    wal_senders bigint,
    background_workers bigint,
    by_database jsonb,
    by_application jsonb,
    by_user jsonb,
    signals text[],
    investigations text
)
LANGUAGE plpgsql
STABLE
SET search_path FROM CURRENT
AS $$
DECLARE
    v_max integer;
    v_super integer;
    v_reserved integer;
BEGIN
    v_max := current_setting('max_connections')::integer;
    v_super := current_setting('superuser_reserved_connections')::integer;
    SELECT s.setting::integer
    INTO v_reserved
    FROM pg_catalog.pg_settings AS s
    WHERE s.name = 'reserved_connections';
    v_reserved := COALESCE(v_reserved, 0);

    RETURN QUERY
    WITH
    act AS (
        SELECT *
        FROM pg_catalog.pg_stat_activity AS a
        WHERE a.pid IS DISTINCT FROM pg_catalog.pg_backend_pid()
    ),
    clients AS (
        SELECT *
        FROM act AS a
        WHERE a.backend_type = 'client backend'
    ),
    agg AS (
        SELECT
            count(*)::bigint AS client_total,
            count(*) FILTER (WHERE state = 'active')::bigint AS active_n,
            count(*) FILTER (WHERE state = 'idle')::bigint AS idle_n,
            count(*) FILTER (WHERE state = 'idle in transaction')::bigint AS idle_xact_n,
            count(*) FILTER (WHERE state = 'idle in transaction (aborted)')::bigint AS aborted_n,
            count(*) FILTER (WHERE state = 'active' AND wait_event_type IS NOT NULL)::bigint AS waiting_active_n
        FROM clients
    ),
    nonclient AS (
        SELECT
            count(*) FILTER (WHERE backend_type IS DISTINCT FROM 'client backend')::bigint AS nonclient_n,
            count(*) FILTER (WHERE backend_type = 'parallel worker')::bigint AS parallel_n,
            count(*) FILTER (WHERE backend_type LIKE 'autovacuum%')::bigint AS av_n,
            count(*) FILTER (WHERE backend_type = 'walsender')::bigint AS wal_n,
            count(*) FILTER (WHERE backend_type = 'background worker')::bigint AS bgw_n
        FROM act
    ),
    by_db AS (
        SELECT COALESCE(jsonb_object_agg(COALESCE(datname::text, '(none)'), cnt), '{}'::jsonb) AS j
        FROM (
            SELECT datname, count(*)::bigint AS cnt
            FROM clients
            GROUP BY datname
        ) s
    ),
    by_app AS (
        SELECT COALESCE(jsonb_object_agg(COALESCE(application_name, '(none)'), cnt), '{}'::jsonb) AS j
        FROM (
            SELECT application_name, count(*)::bigint AS cnt
            FROM clients
            GROUP BY application_name
        ) s
    ),
    by_user AS (
        SELECT COALESCE(jsonb_object_agg(COALESCE(usename::text, '(none)'), cnt), '{}'::jsonb) AS j
        FROM (
            SELECT usename, count(*)::bigint AS cnt
            FROM clients
            GROUP BY usename
        ) s
    )
    SELECT
        v_max,
        v_super,
        v_reserved,
        a.client_total,
        a.active_n,
        a.idle_n,
        a.idle_xact_n,
        a.aborted_n,
        a.waiting_active_n,
        CASE WHEN v_max > 0
             THEN round((a.client_total::numeric * 100.0) / v_max::numeric, 1)
             ELSE NULL END,
        n.nonclient_n,
        n.parallel_n,
        n.av_n,
        n.wal_n,
        n.bgw_n,
        d.j,
        ap.j,
        u.j,
        ARRAY_REMOVE(ARRAY[
            CASE WHEN v_max > 0 AND (a.client_total::numeric / v_max::numeric) >= 0.80
                 THEN 'HIGH_CONNECTION_UTILIZATION' END,
            CASE WHEN a.client_total >= 20 AND a.idle_n::numeric / NULLIF(a.client_total, 0) >= 0.70
                 THEN 'MANY_IDLE_CONNECTIONS' END,
            CASE WHEN a.idle_xact_n + a.aborted_n >= 5
                 THEN 'MANY_IDLE_TRANSACTIONS' END,
            CASE WHEN a.waiting_active_n >= 5
                 THEN 'MANY_WAITING_SESSIONS' END
        ], NULL),
        'Connection capacity is instance-wide; role/database limits and reserved slots can reduce practical availability. Do not raise max_connections automatically.'
    FROM agg AS a
    CROSS JOIN nonclient AS n
    CROSS JOIN by_db AS d
    CROSS JOIN by_app AS ap
    CROSS JOIN by_user AS u;
END;
$$;

COMMENT ON FUNCTION pg_slow_connections() IS
    'Client connection utilization versus max_connections; distinguishes non-client backends';

REVOKE ALL ON FUNCTION pg_slow_connections() FROM PUBLIC;
GRANT EXECUTE ON FUNCTION pg_slow_connections() TO PUBLIC;

-- ---------------------------------------------------------------------------
-- Incident summary
-- ---------------------------------------------------------------------------

CREATE FUNCTION pg_slow_incident(
    scope text DEFAULT 'current_database'
)
RETURNS TABLE (
    observed_at timestamptz,
    analysis_scope text,
    client_sessions bigint,
    active_sessions bigint,
    idle_sessions bigint,
    waiting_active_sessions bigint,
    lock_waiting_sessions bigint,
    blocking_relationships bigint,
    root_blockers bigint,
    blocked_sessions bigint,
    long_running_transactions bigint,
    idle_in_transaction_sessions bigint,
    aborted_idle_in_transaction_sessions bigint,
    old_xmin_candidates bigint,
    connection_utilization_pct numeric,
    dominant_wait_event_types text[],
    signals text[],
    investigations text[],
    observation_status text
)
LANGUAGE plpgsql
STABLE
SET search_path FROM CURRENT
AS $$
DECLARE
    v_scope text;
BEGIN
    IF scope IS NULL THEN
        RAISE EXCEPTION 'pg_slow_incident: scope must not be NULL';
    END IF;
    v_scope := lower(btrim(scope));
    IF v_scope NOT IN ('current_database', 'all_databases') THEN
        RAISE EXCEPTION
            'pg_slow_incident: unsupported scope "%" (supported: current_database, all_databases)',
            scope;
    END IF;

    RETURN QUERY
    WITH
    act AS MATERIALIZED (
        SELECT *
        FROM pg_catalog.pg_stat_activity AS a
        WHERE a.pid IS DISTINCT FROM pg_catalog.pg_backend_pid()
          AND pg_slow_activity_scope_ok(a.datname, v_scope)
    ),
    clients AS (
        SELECT * FROM act a WHERE a.backend_type = 'client backend'
    ),
    -- Single capture of blocking relationships for this incident sample.
    edges AS MATERIALIZED (
        SELECT * FROM pg_slow_blocking(v_scope)
    ),
    root_pids AS (
        SELECT DISTINCT e.blocking_pid AS blocking_pid
        FROM edges AS e
        WHERE NOT EXISTS (
            SELECT 1 FROM edges AS x WHERE x.blocked_pid = e.blocking_pid
        )
    ),
    idle_root AS (
        SELECT EXISTS (
            SELECT 1
            FROM root_pids AS r
            JOIN pg_catalog.pg_stat_activity AS a
              ON a.pid = r.blocking_pid AND r.blocking_pid <> 0
            WHERE a.state LIKE 'idle in transaction%'
        ) AS present
    ),
    con AS MATERIALIZED (
        SELECT * FROM pg_slow_connections()
    ),
    wait_groups AS (
        SELECT
            COALESCE(c.wait_event_type, '(none)') AS wait_event_type,
            count(*) FILTER (WHERE c.wait_event_type IS NOT NULL)::bigint AS waiting_n
        FROM clients AS c
        GROUP BY COALESCE(c.wait_event_type, '(none)')
    ),
    top_waits AS (
        SELECT w.wait_event_type, w.waiting_n
        FROM wait_groups AS w
        WHERE w.wait_event_type IS DISTINCT FROM '(none)'
        ORDER BY w.waiting_n DESC, w.wait_event_type
        LIMIT 5
    ),
    vac AS (
        SELECT count(*)::bigint AS n FROM pg_slow_vacuum_horizon(100000)
    ),
    stats AS (
        SELECT
            (SELECT count(*) FROM clients)::bigint AS client_sessions,
            (SELECT count(*) FROM clients c WHERE c.state = 'active')::bigint AS active_sessions,
            (SELECT count(*) FROM clients c WHERE c.state = 'idle')::bigint AS idle_sessions,
            (SELECT count(*) FROM clients c WHERE c.state = 'active' AND c.wait_event_type IS NOT NULL)::bigint AS waiting_active_sessions,
            (SELECT count(*) FROM clients c WHERE c.wait_event_type = 'Lock')::bigint AS lock_waiting_sessions,
            (SELECT count(*) FROM edges)::bigint AS blocking_relationships,
            (SELECT count(*) FROM root_pids)::bigint AS root_blockers,
            (SELECT count(DISTINCT e.blocked_pid) FROM edges e)::bigint AS blocked_sessions,
            (SELECT count(*) FROM act a WHERE a.xact_start IS NOT NULL
                AND (pg_catalog.now() - a.xact_start) >= interval '5 minutes')::bigint AS long_running_transactions,
            (SELECT count(*) FROM act a WHERE a.state = 'idle in transaction')::bigint AS idle_in_transaction_sessions,
            (SELECT count(*) FROM act a WHERE a.state = 'idle in transaction (aborted)')::bigint AS aborted_idle_in_transaction_sessions,
            (SELECT n FROM vac)::bigint AS old_xmin_candidates,
            (SELECT c.connection_utilization_pct FROM con c LIMIT 1) AS connection_utilization_pct,
            (SELECT present FROM idle_root) AS idle_transaction_blocker
    )
    SELECT
        pg_catalog.now(),
        v_scope,
        s.client_sessions,
        s.active_sessions,
        s.idle_sessions,
        s.waiting_active_sessions,
        s.lock_waiting_sessions,
        s.blocking_relationships,
        s.root_blockers,
        s.blocked_sessions,
        s.long_running_transactions,
        s.idle_in_transaction_sessions,
        s.aborted_idle_in_transaction_sessions,
        s.old_xmin_candidates,
        s.connection_utilization_pct,
        COALESCE(
            (SELECT array_agg(t.wait_event_type ORDER BY t.waiting_n DESC, t.wait_event_type)
             FROM top_waits t),
            ARRAY[]::text[]
        ),
        ARRAY_REMOVE(ARRAY[
            CASE WHEN s.lock_waiting_sessions >= 2 OR s.blocking_relationships >= 1
                 THEN 'LOCK_CONTENTION' END,
            CASE WHEN s.root_blockers >= 1 THEN 'BLOCKING_CHAIN' END,
            CASE WHEN s.idle_transaction_blocker THEN 'IDLE_TRANSACTION_BLOCKER' END,
            CASE WHEN s.long_running_transactions >= 1 THEN 'LONG_RUNNING_TRANSACTION' END,
            CASE WHEN s.old_xmin_candidates >= 1 THEN 'OLD_SNAPSHOT_CANDIDATE' END,
            CASE WHEN s.connection_utilization_pct >= 80 THEN 'CONNECTION_PRESSURE' END,
            CASE WHEN EXISTS (SELECT 1 FROM top_waits w WHERE w.wait_event_type = 'IO' AND w.waiting_n >= 3)
                 THEN 'IO_WAIT_CONCENTRATION' END,
            CASE WHEN EXISTS (SELECT 1 FROM top_waits w WHERE w.wait_event_type = 'LWLock' AND w.waiting_n >= 3)
                 THEN 'LWLOCK_WAIT_CONCENTRATION' END,
            CASE WHEN EXISTS (SELECT 1 FROM top_waits w WHERE w.wait_event_type = 'Client' AND w.waiting_n >= 5)
                 THEN 'CLIENT_WAIT_CONCENTRATION' END,
            CASE WHEN s.blocking_relationships = 0
                  AND s.lock_waiting_sessions = 0
                  AND s.long_running_transactions = 0
                  AND COALESCE(s.connection_utilization_pct, 0) < 80
                 THEN 'NO_SIGNIFICANT_SIGNAL_OBSERVED' END
        ], NULL),
        ARRAY_REMOVE(ARRAY[
            CASE WHEN s.lock_waiting_sessions >= 2 OR s.blocking_relationships >= 1 THEN
                'LOCK_CONTENTION: inspect pg_slow_root_blockers() and pg_slow_blocking_tree().' END,
            CASE WHEN s.idle_transaction_blocker THEN
                'IDLE_TRANSACTION_BLOCKER: inspect the idle transaction and application behavior.' END,
            CASE WHEN s.connection_utilization_pct >= 80 THEN
                'CONNECTION_PRESSURE: inspect pg_slow_connections() pooling and distribution.' END,
            CASE WHEN s.old_xmin_candidates >= 1 THEN
                'OLD_SNAPSHOT_CANDIDATE: inspect pg_slow_vacuum_horizon().' END,
            CASE WHEN EXISTS (SELECT 1 FROM top_waits w WHERE w.wait_event_type IN ('IO','LWLock') AND w.waiting_n >= 3) THEN
                'RESOURCE_WAIT_CONCENTRATION: inspect pg_slow_waits() for the dominant wait-event category.' END
        ], NULL),
        'POINT_IN_TIME'
    FROM stats AS s;
END;
$$;

COMMENT ON FUNCTION pg_slow_incident(text) IS
    'Compact point-in-time incident overview; observations and investigation hints only, not automatic root-cause proof';

REVOKE ALL ON FUNCTION pg_slow_incident(text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION pg_slow_incident(text) TO PUBLIC;
