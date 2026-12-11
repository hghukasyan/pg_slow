/* pg_slow--1.0.0.sql — stable release; equivalent to 0.9.0 + frozen contracts */
/* pg_slow--0.8.0.sql - includes 0.7.0 APIs with performance-hardened replacements */
/* pg_slow--0.7.0.sql - includes 0.6.0 APIs plus unified investigation engine */
/* pg_slow--0.6.0.sql - includes 0.5.0 APIs plus configuration diagnostics */
/* pg_slow--0.5.0.sql - includes 0.4.0 APIs plus structural index/table diagnostics */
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

/* pg_slow 0.5.0 additions — index & table structural diagnostics
 *
 * Read-only SECURITY INVOKER catalog/statistics helpers.
 * No new persistent tables. No DROP/CREATE INDEX, VACUUM, ANALYZE, or REINDEX.
 * Observations identify investigation candidates, not safe automated changes.
 */

-- ---------------------------------------------------------------------------
-- Shared helpers
-- ---------------------------------------------------------------------------

CREATE FUNCTION pg_slow_is_system_namespace(nsp name)
RETURNS boolean
LANGUAGE sql
STABLE
PARALLEL SAFE
SET search_path FROM CURRENT
AS $$
    SELECT nsp IN ('pg_catalog', 'information_schema', 'pg_toast')
        OR nsp LIKE 'pg_temp_%'
        OR nsp LIKE 'pg_toast_temp_%';
$$;

COMMENT ON FUNCTION pg_slow_is_system_namespace(name) IS
    'True for catalogs, information_schema, toast, and temp namespaces';

REVOKE ALL ON FUNCTION pg_slow_is_system_namespace(name) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION pg_slow_is_system_namespace(name) TO PUBLIC;

CREATE FUNCTION pg_slow_reloptions_float(reloptions text[], opt_name text, default_value double precision)
RETURNS double precision
LANGUAGE plpgsql
STABLE
SET search_path FROM CURRENT
AS $$
#variable_conflict use_column
DECLARE
    opt text;
    prefix text := opt_name || '=';
BEGIN
    IF reloptions IS NULL THEN
        RETURN default_value;
    END IF;
    FOREACH opt IN ARRAY reloptions LOOP
        IF opt LIKE prefix || '%' THEN
            BEGIN
                RETURN substring(opt FROM length(prefix) + 1)::double precision;
            EXCEPTION WHEN others THEN
                RETURN default_value;
            END;
        END IF;
    END LOOP;
    RETURN default_value;
END;
$$;

COMMENT ON FUNCTION pg_slow_reloptions_float(text[], text, double precision) IS
    'Parse a numeric storage parameter from pg_class.reloptions';

REVOKE ALL ON FUNCTION pg_slow_reloptions_float(text[], text, double precision) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION pg_slow_reloptions_float(text[], text, double precision) TO PUBLIC;

CREATE FUNCTION pg_slow_reloptions_bool(reloptions text[], opt_name text, default_value boolean)
RETURNS boolean
LANGUAGE plpgsql
STABLE
SET search_path FROM CURRENT
AS $$
#variable_conflict use_column
DECLARE
    opt text;
    prefix text := opt_name || '=';
    raw text;
BEGIN
    IF reloptions IS NULL THEN
        RETURN default_value;
    END IF;
    FOREACH opt IN ARRAY reloptions LOOP
        IF opt LIKE prefix || '%' THEN
            raw := lower(substring(opt FROM length(prefix) + 1));
            IF raw IN ('true', 'on', '1', 'yes') THEN
                RETURN true;
            ELSIF raw IN ('false', 'off', '0', 'no') THEN
                RETURN false;
            END IF;
        END IF;
    END LOOP;
    RETURN default_value;
END;
$$;

COMMENT ON FUNCTION pg_slow_reloptions_bool(text[], text, boolean) IS
    'Parse a boolean storage parameter from pg_class.reloptions';

REVOKE ALL ON FUNCTION pg_slow_reloptions_bool(text[], text, boolean) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION pg_slow_reloptions_bool(text[], text, boolean) TO PUBLIC;

CREATE FUNCTION pg_slow_safe_ratio(numer double precision, denom double precision)
RETURNS double precision
LANGUAGE sql
IMMUTABLE
PARALLEL SAFE
SET search_path FROM CURRENT
AS $$
    SELECT CASE
        WHEN numer IS NULL OR denom IS NULL OR denom = 0 THEN NULL
        ELSE numer / denom
    END;
$$;

REVOKE ALL ON FUNCTION pg_slow_safe_ratio(double precision, double precision) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION pg_slow_safe_ratio(double precision, double precision) TO PUBLIC;

CREATE FUNCTION pg_slow_index_key_atts(index_oid oid)
RETURNS smallint[]
LANGUAGE sql
STABLE
PARALLEL SAFE
SET search_path FROM CURRENT
AS $$
    SELECT COALESCE(
        (
            SELECT array_agg(x.attnum ORDER BY x.ord)
            FROM (
                SELECT u.ord, i.indkey[u.ord] AS attnum
                FROM pg_catalog.pg_index AS i
                CROSS JOIN LATERAL generate_subscripts(i.indkey, 1) AS u(ord)
                WHERE i.indexrelid = index_oid
                  AND u.ord < i.indnkeyatts
            ) AS x
            WHERE x.attnum > 0
        ),
        ARRAY[]::smallint[]
    );
$$;

COMMENT ON FUNCTION pg_slow_index_key_atts(oid) IS
    'Key attribute numbers for an index (excludes INCLUDE / expression zeros)';

REVOKE ALL ON FUNCTION pg_slow_index_key_atts(oid) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION pg_slow_index_key_atts(oid) TO PUBLIC;

-- ---------------------------------------------------------------------------
-- Index inventory
-- ---------------------------------------------------------------------------

CREATE FUNCTION pg_slow_indexes(
    schema_name text DEFAULT NULL,
    table_name text DEFAULT NULL,
    min_index_bytes bigint DEFAULT 0,
    result_limit integer DEFAULT 100,
    include_system boolean DEFAULT false
)
RETURNS TABLE (
    nspname name,
    relname name,
    indexrelname name,
    reloid oid,
    indexrelid oid,
    amname name,
    index_bytes bigint,
    table_bytes bigint,
    index_to_table_ratio numeric,
    idx_scan bigint,
    idx_tup_read bigint,
    idx_tup_fetch bigint,
    idx_blks_read bigint,
    idx_blks_hit bigint,
    shared_hit_ratio numeric,
    is_unique boolean,
    is_primary boolean,
    is_exclusion boolean,
    is_partial boolean,
    is_expression boolean,
    has_include boolean,
    indisvalid boolean,
    indisready boolean,
    constraint_names text[],
    replica_identity text,
    is_partitioned_index boolean,
    stats_reset timestamptz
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
        RAISE EXCEPTION 'pg_slow_indexes: result_limit must be >= 1';
    END IF;
    IF min_index_bytes IS NULL OR min_index_bytes < 0 THEN
        RAISE EXCEPTION 'pg_slow_indexes: min_index_bytes must be >= 0';
    END IF;
    v_limit := result_limit;

    RETURN QUERY
    WITH
    idx AS (
        SELECT
            n.nspname,
            c.relname,
            ic.relname AS indexrelname,
            c.oid AS reloid,
            i.indexrelid,
            a.amname,
            i.indisunique,
            i.indisprimary,
            i.indisexclusion,
            i.indpred IS NOT NULL AS is_partial,
            i.indexprs IS NOT NULL AS is_expression,
            (i.indnatts > i.indnkeyatts) AS has_include,
            i.indisvalid,
            i.indisready,
            ic.relkind = 'I' AS is_partitioned_index,
            pg_catalog.pg_relation_size(i.indexrelid) AS index_bytes,
            pg_catalog.pg_relation_size(c.oid) AS table_bytes
        FROM pg_catalog.pg_index AS i
        JOIN pg_catalog.pg_class AS ic ON ic.oid = i.indexrelid
        JOIN pg_catalog.pg_class AS c ON c.oid = i.indrelid
        JOIN pg_catalog.pg_namespace AS n ON n.oid = c.relnamespace
        JOIN pg_catalog.pg_am AS a ON a.oid = ic.relam
        WHERE c.relkind IN ('r', 'p', 'm')
          AND (include_system OR NOT pg_slow_is_system_namespace(n.nspname))
          AND (schema_name IS NULL OR n.nspname = schema_name::name)
          AND (table_name IS NULL OR c.relname = table_name::name)
    ),
    sized AS (
        SELECT *
        FROM idx
        WHERE index_bytes >= min_index_bytes
    ),
    cons AS (
        SELECT
            con.conindid AS indexrelid,
            array_agg(con.conname::text ORDER BY con.conname) AS constraint_names
        FROM pg_catalog.pg_constraint AS con
        WHERE con.conindid <> 0
        GROUP BY con.conindid
    ),
    stats AS (
        SELECT
            s.indexrelid,
            s.idx_scan,
            s.idx_tup_read,
            s.idx_tup_fetch
        FROM pg_catalog.pg_stat_user_indexes AS s
        UNION ALL
        SELECT
            s.indexrelid,
            s.idx_scan,
            s.idx_tup_read,
            s.idx_tup_fetch
        FROM pg_catalog.pg_stat_sys_indexes AS s
        WHERE include_system
    ),
    iostats AS (
        SELECT
            s.indexrelid,
            s.idx_blks_read,
            s.idx_blks_hit
        FROM pg_catalog.pg_statio_user_indexes AS s
        UNION ALL
        SELECT
            s.indexrelid,
            s.idx_blks_read,
            s.idx_blks_hit
        FROM pg_catalog.pg_statio_sys_indexes AS s
        WHERE include_system
    ),
    reset AS (
        SELECT d.stats_reset
        FROM pg_catalog.pg_stat_database AS d
        WHERE d.datname = pg_catalog.current_database()
    )
    SELECT
        x.nspname,
        x.relname,
        x.indexrelname,
        x.reloid,
        x.indexrelid,
        x.amname,
        x.index_bytes,
        x.table_bytes,
        round(pg_slow_safe_ratio(x.index_bytes::double precision, NULLIF(x.table_bytes, 0)::double precision)::numeric, 3),
        COALESCE(st.idx_scan, 0),
        COALESCE(st.idx_tup_read, 0),
        COALESCE(st.idx_tup_fetch, 0),
        COALESCE(io.idx_blks_read, 0),
        COALESCE(io.idx_blks_hit, 0),
        round(
            pg_slow_safe_ratio(
                COALESCE(io.idx_blks_hit, 0)::double precision,
                (COALESCE(io.idx_blks_hit, 0) + COALESCE(io.idx_blks_read, 0))::double precision
            )::numeric,
            4
        ),
        x.indisunique,
        x.indisprimary,
        x.indisexclusion,
        x.is_partial,
        x.is_expression,
        x.has_include,
        x.indisvalid,
        x.indisready,
        COALESCE(cs.constraint_names, ARRAY[]::text[]),
        CASE c.relreplident
            WHEN 'd' THEN 'default'
            WHEN 'n' THEN 'nothing'
            WHEN 'f' THEN 'full'
            WHEN 'i' THEN 'index'
            ELSE c.relreplident::text
        END,
        x.is_partitioned_index,
        (SELECT r.stats_reset FROM reset r)
    FROM sized AS x
    JOIN pg_catalog.pg_class AS c ON c.oid = x.reloid
    LEFT JOIN stats AS st ON st.indexrelid = x.indexrelid
    LEFT JOIN iostats AS io ON io.indexrelid = x.indexrelid
    LEFT JOIN cons AS cs ON cs.indexrelid = x.indexrelid
    ORDER BY x.index_bytes DESC, x.nspname, x.relname, x.indexrelname
    LIMIT v_limit;
END;
$$;

COMMENT ON FUNCTION pg_slow_indexes(text, text, bigint, integer, boolean) IS
    'User index inventory with sizes and observed scan counters; idx_scan is not an application query count';

REVOKE ALL ON FUNCTION pg_slow_indexes(text, text, bigint, integer, boolean) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION pg_slow_indexes(text, text, bigint, integer, boolean) TO PUBLIC;

-- ---------------------------------------------------------------------------
-- Unused / low-usage indexes
-- ---------------------------------------------------------------------------

CREATE FUNCTION pg_slow_unused_indexes(
    schema_name text DEFAULT NULL,
    min_index_bytes bigint DEFAULT 1048576,
    max_idx_scan bigint DEFAULT 0,
    result_limit integer DEFAULT 50,
    include_system boolean DEFAULT false
)
RETURNS TABLE (
    nspname name,
    relname name,
    indexrelname name,
    index_bytes bigint,
    idx_scan bigint,
    table_modifications bigint,
    stats_reset timestamptz,
    constraint_names text[],
    replica_identity text,
    classification text,
    evidence text,
    investigations text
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
        RAISE EXCEPTION 'pg_slow_unused_indexes: result_limit must be >= 1';
    END IF;
    IF min_index_bytes IS NULL OR min_index_bytes < 0 THEN
        RAISE EXCEPTION 'pg_slow_unused_indexes: min_index_bytes must be >= 0';
    END IF;
    IF max_idx_scan IS NULL OR max_idx_scan < 0 THEN
        RAISE EXCEPTION 'pg_slow_unused_indexes: max_idx_scan must be >= 0';
    END IF;
    v_limit := result_limit;

    RETURN QUERY
    WITH
    base AS (
        SELECT
            i.nspname,
            i.relname,
            i.indexrelname,
            i.indexrelid,
            i.reloid,
            i.index_bytes,
            i.idx_scan,
            i.is_unique,
            i.is_primary,
            i.is_exclusion,
            i.indisvalid,
            i.is_partitioned_index,
            i.constraint_names,
            i.replica_identity,
            i.stats_reset
        FROM pg_slow_indexes(schema_name, NULL, min_index_bytes, 100000, include_system) AS i
        WHERE i.idx_scan <= max_idx_scan
    ),
    mods AS (
        SELECT
            t.relid,
            (COALESCE(t.n_tup_ins, 0) + COALESCE(t.n_tup_upd, 0) + COALESCE(t.n_tup_del, 0))::bigint AS modifications
        FROM pg_catalog.pg_stat_user_tables AS t
    ),
    ri AS (
        SELECT c.oid AS reloid, c.relreplident, i.indexrelid AS ri_index
        FROM pg_catalog.pg_class AS c
        LEFT JOIN pg_catalog.pg_index AS i
               ON i.indrelid = c.oid AND c.relreplident = 'i' AND i.indisreplident
    )
    SELECT
        b.nspname,
        b.relname,
        b.indexrelname,
        b.index_bytes,
        b.idx_scan,
        COALESCE(m.modifications, 0),
        b.stats_reset,
        b.constraint_names,
        b.replica_identity,
        CASE
            WHEN NOT b.indisvalid THEN 'INVALID_INDEX_REQUIRES_REVIEW'
            WHEN EXISTS (
                SELECT 1 FROM ri
                WHERE ri.reloid = b.reloid
                  AND ri.relreplident = 'i'
                  AND ri.ri_index = b.indexrelid
            ) THEN 'REPLICA_IDENTITY_PROTECTED'
            WHEN b.is_primary OR b.is_unique OR b.is_exclusion
                 OR cardinality(b.constraint_names) > 0 THEN 'CONSTRAINT_PROTECTED'
            WHEN b.is_partitioned_index THEN 'PARTITION_USAGE_REQUIRES_REVIEW'
            WHEN b.stats_reset IS NULL THEN 'INSUFFICIENT_OBSERVATION'
            WHEN b.idx_scan = 0 AND COALESCE(m.modifications, 0) = 0 THEN 'INSUFFICIENT_OBSERVATION'
            WHEN b.idx_scan = 0 AND b.index_bytes >= GREATEST(min_index_bytes, 10485760) THEN 'LARGE_LOW_USAGE_INDEX'
            WHEN b.idx_scan = 0 THEN 'NO_USAGE_OBSERVED'
            ELSE 'LOW_USAGE_OBSERVED'
        END,
        format(
            'idx_scan=%s index_bytes=%s table_modifications=%s stats_reset=%s constraints=%s',
            b.idx_scan,
            b.index_bytes,
            COALESCE(m.modifications, 0),
            COALESCE(b.stats_reset::text, 'NULL'),
            COALESCE(array_to_string(b.constraint_names, ','), '')
        ),
        CASE
            WHEN EXISTS (
                SELECT 1 FROM ri
                WHERE ri.reloid = b.reloid
                  AND ri.relreplident = 'i'
                  AND ri.ri_index = b.indexrelid
            ) THEN
                'Replica-identity index: required for logical decoding / replica identity; not a drop candidate.'
            WHEN b.is_primary OR b.is_unique OR b.is_exclusion
                 OR cardinality(b.constraint_names) > 0 THEN
                'Constraint-backed index: do not treat as a drop candidate based on idx_scan alone.'
            WHEN b.stats_reset IS NULL OR (b.idx_scan = 0 AND COALESCE(m.modifications, 0) = 0) THEN
                'Observation window is uncertain or quiet; absence of idx_scan is not proof the index is unused (replicas, rare jobs, resets).'
            ELSE
                'Low observed usage: review application/replica/batch workloads before any manual DROP INDEX outside pg_slow. Never auto-drop.'
        END
    FROM base AS b
    LEFT JOIN mods AS m ON m.relid = b.reloid
    ORDER BY
        CASE
            WHEN NOT b.indisvalid THEN 0
            WHEN b.is_primary OR b.is_unique OR b.is_exclusion OR cardinality(b.constraint_names) > 0 THEN 3
            ELSE 1
        END,
        b.index_bytes DESC,
        b.nspname,
        b.relname,
        b.indexrelname
    LIMIT v_limit;
END;
$$;

COMMENT ON FUNCTION pg_slow_unused_indexes(text, bigint, bigint, integer, boolean) IS
    'Low/zero idx_scan candidates with constraint/replica protections; never emits DROP INDEX';

REVOKE ALL ON FUNCTION pg_slow_unused_indexes(text, bigint, bigint, integer, boolean) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION pg_slow_unused_indexes(text, bigint, bigint, integer, boolean) TO PUBLIC;

-- ---------------------------------------------------------------------------
-- Duplicate / overlapping indexes
-- ---------------------------------------------------------------------------

CREATE FUNCTION pg_slow_duplicate_indexes(
    schema_name text DEFAULT NULL,
    result_limit integer DEFAULT 50,
    include_system boolean DEFAULT false
)
RETURNS TABLE (
    nspname name,
    relname name,
    index_a name,
    index_b name,
    index_a_bytes bigint,
    index_b_bytes bigint,
    amname name,
    classification text,
    evidence text,
    investigations text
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
        RAISE EXCEPTION 'pg_slow_duplicate_indexes: result_limit must be >= 1';
    END IF;
    v_limit := result_limit;

    RETURN QUERY
    WITH
    idx AS (
        SELECT
            n.nspname,
            c.relname,
            ic.relname AS indexrelname,
            i.indexrelid,
            i.indrelid,
            a.amname,
            i.indisunique,
            i.indisprimary,
            i.indisexclusion,
            i.indisvalid,
            i.indnkeyatts,
            i.indnatts,
            i.indkey,
            i.indcollation,
            i.indclass,
            i.indoption,
            i.indexprs,
            i.indpred,
            COALESCE((to_jsonb(i) ->> 'indnullsnotdistinct')::boolean, false) AS indnullsnotdistinct,
            pg_catalog.pg_relation_size(i.indexrelid) AS index_bytes,
            pg_catalog.pg_get_expr(i.indexprs, i.indrelid) AS expr_text,
            pg_catalog.pg_get_expr(i.indpred, i.indrelid) AS pred_text,
            EXISTS (
                SELECT 1 FROM pg_catalog.pg_constraint con
                WHERE con.conindid = i.indexrelid
            ) AS has_constraint,
            EXISTS (
                SELECT 1 FROM pg_catalog.pg_class tc
                WHERE tc.oid = i.indrelid AND tc.relreplident = 'i' AND i.indisreplident
            ) AS is_replica_identity
        FROM pg_catalog.pg_index AS i
        JOIN pg_catalog.pg_class AS ic ON ic.oid = i.indexrelid
        JOIN pg_catalog.pg_class AS c ON c.oid = i.indrelid
        JOIN pg_catalog.pg_namespace AS n ON n.oid = c.relnamespace
        JOIN pg_catalog.pg_am AS a ON a.oid = ic.relam
        WHERE c.relkind IN ('r', 'p', 'm')
          AND (include_system OR NOT pg_slow_is_system_namespace(n.nspname))
          AND (schema_name IS NULL OR n.nspname = schema_name::name)
    ),
    pairs AS (
        SELECT
            a.nspname,
            a.relname,
            a.indexrelname AS index_a,
            b.indexrelname AS index_b,
            a.index_bytes AS index_a_bytes,
            b.index_bytes AS index_b_bytes,
            a.amname,
            a.indexrelid AS a_oid,
            b.indexrelid AS b_oid,
            a.has_constraint OR a.is_replica_identity OR a.indisprimary OR a.indisunique OR a.indisexclusion AS a_protected,
            b.has_constraint OR b.is_replica_identity OR b.indisprimary OR b.indisunique OR b.indisexclusion AS b_protected,
            CASE
                WHEN a.amname IS DISTINCT FROM b.amname THEN NULL
                -- Same key identity (atts/collation/opclass/options/expr/pred)
                WHEN a.indkey = b.indkey
                 AND a.indnkeyatts = b.indnkeyatts
                 AND a.indnatts = b.indnatts
                 AND a.indcollation = b.indcollation
                 AND a.indclass = b.indclass
                 AND a.indoption = b.indoption
                 AND a.indexprs IS NOT DISTINCT FROM b.indexprs
                 AND a.indpred IS NOT DISTINCT FROM b.indpred
                THEN CASE
                    WHEN a.indisunique IS DISTINCT FROM b.indisunique
                      OR a.indnullsnotdistinct IS DISTINCT FROM b.indnullsnotdistinct
                    THEN 'UNIQUE_CONSTRAINT_DIFFERENCE'
                    ELSE 'STRUCTURALLY_EQUIVALENT'
                END
                WHEN a.indpred IS DISTINCT FROM b.indpred
                 AND a.indkey[0:LEAST(a.indnkeyatts,b.indnkeyatts)-1]
                     = b.indkey[0:LEAST(a.indnkeyatts,b.indnkeyatts)-1]
                THEN 'PREDICATE_DIFFERENCE'
                WHEN a.indexprs IS DISTINCT FROM b.indexprs
                 AND a.indkey = b.indkey
                THEN 'EXPRESSION_DIFFERENCE'
                WHEN a.indnkeyatts <= b.indnkeyatts
                 AND a.indnkeyatts >= 1
                 AND a.indkey[0:a.indnkeyatts-1] = b.indkey[0:a.indnkeyatts-1]
                 AND a.indcollation[0:a.indnkeyatts-1] = b.indcollation[0:a.indnkeyatts-1]
                 AND a.indclass[0:a.indnkeyatts-1] = b.indclass[0:a.indnkeyatts-1]
                 AND a.indoption[0:a.indnkeyatts-1] = b.indoption[0:a.indnkeyatts-1]
                 AND a.indexprs IS NOT DISTINCT FROM b.indexprs
                 AND a.indpred IS NOT DISTINCT FROM b.indpred
                THEN CASE
                    WHEN a.indnkeyatts = b.indnkeyatts
                     AND a.indnatts IS DISTINCT FROM b.indnatts
                    THEN 'INCLUDE_COLUMN_DIFFERENCE'
                    WHEN a.indnkeyatts < b.indnkeyatts
                    THEN 'POTENTIAL_PREFIX_OVERLAP'
                    ELSE 'INCLUDE_COLUMN_DIFFERENCE'
                END
                WHEN b.indnkeyatts <= a.indnkeyatts
                 AND b.indnkeyatts >= 1
                 AND b.indkey[0:b.indnkeyatts-1] = a.indkey[0:b.indnkeyatts-1]
                 AND b.indcollation[0:b.indnkeyatts-1] = a.indcollation[0:b.indnkeyatts-1]
                 AND b.indclass[0:b.indnkeyatts-1] = a.indclass[0:b.indnkeyatts-1]
                 AND b.indoption[0:b.indnkeyatts-1] = a.indoption[0:b.indnkeyatts-1]
                 AND a.indexprs IS NOT DISTINCT FROM b.indexprs
                 AND a.indpred IS NOT DISTINCT FROM b.indpred
                THEN CASE
                    WHEN a.indnkeyatts = b.indnkeyatts
                     AND a.indnatts IS DISTINCT FROM b.indnatts
                    THEN 'INCLUDE_COLUMN_DIFFERENCE'
                    WHEN b.indnkeyatts < a.indnkeyatts
                    THEN 'POTENTIAL_PREFIX_OVERLAP'
                    ELSE 'INCLUDE_COLUMN_DIFFERENCE'
                END
                ELSE NULL
            END AS classification
        FROM idx AS a
        JOIN idx AS b
          ON a.indrelid = b.indrelid
         AND a.indexrelid < b.indexrelid
    )
    SELECT
        p.nspname,
        p.relname,
        p.index_a,
        p.index_b,
        p.index_a_bytes,
        p.index_b_bytes,
        p.amname,
        p.classification,
        format(
            'compare %s (%s bytes) vs %s (%s bytes); protected_a=%s protected_b=%s',
            p.index_a, p.index_a_bytes, p.index_b, p.index_b_bytes, p.a_protected, p.b_protected
        ),
        CASE p.classification
            WHEN 'STRUCTURALLY_EQUIVALENT' THEN
                'Structural equivalence observed; still verify constraints/replica identity and workload before any manual drop. Prefix-smaller indexes can remain useful.'
            WHEN 'POTENTIAL_PREFIX_OVERLAP' THEN
                'Potential B-tree prefix overlap: the wider index may serve some queries of the narrower one, but not vice versa; do not auto-remove either.'
            WHEN 'INCLUDE_COLUMN_DIFFERENCE' THEN
                'Key prefix matches with INCLUDE/key-count differences; review covering-query needs.'
            WHEN 'UNIQUE_CONSTRAINT_DIFFERENCE' THEN
                'Uniqueness / NULLS NOT DISTINCT semantics differ; not interchangeable.'
            WHEN 'PREDICATE_DIFFERENCE' THEN
                'Partial predicates differ; not equivalent.'
            WHEN 'EXPRESSION_DIFFERENCE' THEN
                'Index expressions differ; do not infer semantic equivalence from text similarity.'
            ELSE
                'Access method or other semantics differ; not interchangeable.'
        END
    FROM pairs AS p
    WHERE p.classification IS NOT NULL
    ORDER BY
        CASE p.classification
            WHEN 'STRUCTURALLY_EQUIVALENT' THEN 0
            WHEN 'POTENTIAL_PREFIX_OVERLAP' THEN 1
            ELSE 2
        END,
        GREATEST(p.index_a_bytes, p.index_b_bytes) DESC,
        p.nspname,
        p.relname,
        p.index_a,
        p.index_b
    LIMIT v_limit;
END;
$$;

COMMENT ON FUNCTION pg_slow_duplicate_indexes(text, integer, boolean) IS
    'Same-relation structural/prefix index comparisons; never declares indexes safe to drop';

REVOKE ALL ON FUNCTION pg_slow_duplicate_indexes(text, integer, boolean) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION pg_slow_duplicate_indexes(text, integer, boolean) TO PUBLIC;

-- ---------------------------------------------------------------------------
-- Foreign key index coverage
-- ---------------------------------------------------------------------------

CREATE FUNCTION pg_slow_foreign_keys(
    schema_name text DEFAULT NULL,
    result_limit integer DEFAULT 50,
    include_system boolean DEFAULT false
)
RETURNS TABLE (
    referencing_schema name,
    referencing_table name,
    referenced_schema name,
    referenced_table name,
    constraint_name name,
    referencing_columns name[],
    referenced_columns name[],
    referencing_table_bytes bigint,
    referencing_modifications bigint,
    constraint_validated boolean,
    candidate_indexes text[],
    coverage_classification text,
    evidence text,
    investigations text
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
        RAISE EXCEPTION 'pg_slow_foreign_keys: result_limit must be >= 1';
    END IF;
    v_limit := result_limit;

    RETURN QUERY
    WITH
    fks AS (
        SELECT
            con.oid AS conoid,
            con.conname,
            con.conrelid,
            con.confrelid,
            con.conkey,
            con.confkey,
            con.convalidated,
            rn.nspname AS referencing_schema,
            rc.relname AS referencing_table,
            fn.nspname AS referenced_schema,
            fc.relname AS referenced_table,
            pg_catalog.pg_relation_size(rc.oid) AS referencing_table_bytes
        FROM pg_catalog.pg_constraint AS con
        JOIN pg_catalog.pg_class AS rc ON rc.oid = con.conrelid
        JOIN pg_catalog.pg_namespace AS rn ON rn.oid = rc.relnamespace
        JOIN pg_catalog.pg_class AS fc ON fc.oid = con.confrelid
        JOIN pg_catalog.pg_namespace AS fn ON fn.oid = fc.relnamespace
        WHERE con.contype = 'f'
          AND (include_system OR NOT pg_slow_is_system_namespace(rn.nspname))
          AND (schema_name IS NULL OR rn.nspname = schema_name::name)
    ),
    cols AS (
        SELECT
            f.conoid,
            array_agg(a.attname ORDER BY u.ord) AS referencing_columns,
            array_agg(fa.attname ORDER BY u.ord) AS referenced_columns,
            array_agg(f.conkey[u.ord] ORDER BY u.ord) AS ref_attnums
        FROM fks AS f
        CROSS JOIN LATERAL generate_subscripts(f.conkey, 1) AS u(ord)
        JOIN pg_catalog.pg_attribute AS a
          ON a.attrelid = f.conrelid AND a.attnum = f.conkey[u.ord]
        JOIN pg_catalog.pg_attribute AS fa
          ON fa.attrelid = f.confrelid AND fa.attnum = f.confkey[u.ord]
        GROUP BY f.conoid
    ),
    idx AS (
        SELECT
            i.indrelid,
            i.indexrelid,
            ic.relname AS indexrelname,
            i.indisvalid,
            i.indisready,
            i.indpred IS NOT NULL AS is_partial,
            i.indexprs IS NOT NULL AS is_expression,
            i.indnkeyatts,
            pg_slow_index_key_atts(i.indexrelid) AS key_atts,
            a.amname
        FROM pg_catalog.pg_index AS i
        JOIN pg_catalog.pg_class AS ic ON ic.oid = i.indexrelid
        JOIN pg_catalog.pg_am AS a ON a.oid = ic.relam
        WHERE a.amname = 'btree'
    ),
    coverage AS (
        SELECT
            f.conoid,
            array_agg(DISTINCT i.indexrelname::text) FILTER (WHERE i.indexrelid IS NOT NULL) AS candidate_indexes,
            bool_or(i.indisvalid AND i.indisready AND NOT i.is_partial AND NOT i.is_expression
                    AND (SELECT count(*) FROM unnest(c.ref_attnums) x(att)
                         WHERE x.att = ANY (i.key_atts[1:cardinality(c.ref_attnums)]))
                        = cardinality(c.ref_attnums)
                    AND cardinality(i.key_atts) >= cardinality(c.ref_attnums)
            ) AS fully_covered,
            bool_or(i.is_partial AND i.indisvalid) AS has_partial,
            bool_or(i.is_expression AND i.indisvalid) AS has_expr,
            bool_or(NOT i.indisvalid) AS has_invalid,
            bool_or(i.indexrelid IS NOT NULL) AS has_any
        FROM fks AS f
        JOIN cols AS c ON c.conoid = f.conoid
        LEFT JOIN idx AS i
          ON i.indrelid = f.conrelid
         AND cardinality(i.key_atts) >= cardinality(c.ref_attnums)
         AND (SELECT count(*) FROM unnest(c.ref_attnums) x(att)
              WHERE x.att = ANY (i.key_atts[1:cardinality(c.ref_attnums)]))
             = cardinality(c.ref_attnums)
        GROUP BY f.conoid
    ),
    mods AS (
        SELECT
            t.relid,
            (COALESCE(t.n_tup_ins,0)+COALESCE(t.n_tup_upd,0)+COALESCE(t.n_tup_del,0))::bigint AS modifications
        FROM pg_catalog.pg_stat_user_tables AS t
    )
    SELECT
        f.referencing_schema,
        f.referencing_table,
        f.referenced_schema,
        f.referenced_table,
        f.conname,
        c.referencing_columns,
        c.referenced_columns,
        f.referencing_table_bytes,
        COALESCE(m.modifications, 0),
        f.convalidated,
        COALESCE(cv.candidate_indexes, ARRAY[]::text[]),
        CASE
            WHEN COALESCE(cv.fully_covered, false) THEN 'COVERED'
            WHEN COALESCE(cv.has_partial, false) THEN 'PARTIAL_INDEX_REQUIRES_REVIEW'
            WHEN COALESCE(cv.has_expr, false) THEN 'EXPRESSION_INDEX_REQUIRES_REVIEW'
            WHEN COALESCE(cv.has_invalid, false) AND COALESCE(cv.has_any, false) THEN 'INVALID_INDEX'
            WHEN COALESCE(cv.has_any, false) THEN 'POTENTIALLY_COVERED'
            ELSE 'NO_SUITABLE_INDEX_OBSERVED'
        END,
        format(
            'fk_cols=%s candidates=%s table_bytes=%s mods=%s',
            array_to_string(c.referencing_columns, ','),
            COALESCE(array_to_string(cv.candidate_indexes, ','), ''),
            f.referencing_table_bytes,
            COALESCE(m.modifications, 0)
        ),
        CASE
            WHEN COALESCE(cv.fully_covered, false) THEN
                'Leading btree key columns cover the FK; still verify delete/update parent paths in production plans.'
            WHEN COALESCE(cv.has_partial, false) THEN
                'Only partial indexes observed; they may not cover all FK checks. Review carefully; do not auto-create indexes.'
            ELSE
                'No suitable non-partial btree leading-key coverage observed. FK indexing can affect parent deletes/updates and lock duration; inspect workload before creating indexes manually.'
        END
    FROM fks AS f
    JOIN cols AS c ON c.conoid = f.conoid
    LEFT JOIN coverage AS cv ON cv.conoid = f.conoid
    LEFT JOIN mods AS m ON m.relid = f.conrelid
    ORDER BY
        CASE
            WHEN COALESCE(cv.fully_covered, false) THEN 2
            ELSE 0
        END,
        f.referencing_table_bytes DESC,
        COALESCE(m.modifications, 0) DESC,
        f.referencing_schema,
        f.referencing_table,
        f.conname
    LIMIT v_limit;
END;
$$;

COMMENT ON FUNCTION pg_slow_foreign_keys(text, integer, boolean) IS
    'FK referencing-side btree coverage candidates; never auto-creates indexes';

REVOKE ALL ON FUNCTION pg_slow_foreign_keys(text, integer, boolean) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION pg_slow_foreign_keys(text, integer, boolean) TO PUBLIC;

-- ---------------------------------------------------------------------------
-- Table access patterns
-- ---------------------------------------------------------------------------

CREATE FUNCTION pg_slow_tables(
    schema_name text DEFAULT NULL,
    result_limit integer DEFAULT 100,
    include_system boolean DEFAULT false
)
RETURNS TABLE (
    nspname name,
    relname name,
    relkind "char",
    n_live_tup bigint,
    n_dead_tup bigint,
    seq_scan bigint,
    seq_tup_read bigint,
    idx_scan bigint,
    idx_tup_fetch bigint,
    n_tup_ins bigint,
    n_tup_upd bigint,
    n_tup_del bigint,
    n_tup_hot_upd bigint,
    n_tup_nonhot_upd bigint,
    heap_blks_read bigint,
    heap_blks_hit bigint,
    shared_hit_ratio numeric,
    table_bytes bigint,
    index_bytes bigint,
    toast_bytes bigint,
    total_bytes bigint,
    last_vacuum timestamptz,
    last_autovacuum timestamptz,
    last_analyze timestamptz,
    last_autoanalyze timestamptz,
    n_mod_since_analyze bigint,
    vacuum_count bigint,
    autovacuum_count bigint,
    analyze_count bigint,
    autoanalyze_count bigint,
    is_partitioned boolean,
    is_partition boolean,
    seq_scan_share numeric,
    avg_seq_tup_read numeric,
    hot_update_ratio numeric,
    dead_tuple_ratio numeric,
    index_to_table_ratio numeric,
    mods_to_live_ratio numeric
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
        RAISE EXCEPTION 'pg_slow_tables: result_limit must be >= 1';
    END IF;
    v_limit := result_limit;

    RETURN QUERY
    WITH
    rels AS (
        SELECT
            n.nspname,
            c.relname,
            c.oid AS reloid,
            c.relkind,
            c.relispartition,
            c.relkind = 'p' AS is_partitioned,
            pg_catalog.pg_relation_size(c.oid) AS table_bytes,
            pg_catalog.pg_indexes_size(c.oid) AS index_bytes,
            CASE WHEN c.reltoastrelid <> 0
                 THEN pg_catalog.pg_relation_size(c.reltoastrelid)
                 ELSE 0 END AS toast_bytes,
            pg_catalog.pg_total_relation_size(c.oid) AS total_bytes
        FROM pg_catalog.pg_class AS c
        JOIN pg_catalog.pg_namespace AS n ON n.oid = c.relnamespace
        WHERE c.relkind IN ('r', 'p', 'm')
          AND (include_system OR NOT pg_slow_is_system_namespace(n.nspname))
          AND (schema_name IS NULL OR n.nspname = schema_name::name)
    ),
    st AS (
        SELECT * FROM pg_catalog.pg_stat_all_tables
    ),
    io AS (
        SELECT * FROM pg_catalog.pg_statio_all_tables
    )
    SELECT
        r.nspname,
        r.relname,
        r.relkind,
        COALESCE(s.n_live_tup, 0),
        COALESCE(s.n_dead_tup, 0),
        COALESCE(s.seq_scan, 0),
        COALESCE(s.seq_tup_read, 0),
        COALESCE(s.idx_scan, 0),
        COALESCE(s.idx_tup_fetch, 0),
        COALESCE(s.n_tup_ins, 0),
        COALESCE(s.n_tup_upd, 0),
        COALESCE(s.n_tup_del, 0),
        COALESCE(s.n_tup_hot_upd, 0),
        GREATEST(COALESCE(s.n_tup_upd, 0) - COALESCE(s.n_tup_hot_upd, 0), 0),
        COALESCE(i.heap_blks_read, 0),
        COALESCE(i.heap_blks_hit, 0),
        round(
            pg_slow_safe_ratio(
                COALESCE(i.heap_blks_hit, 0)::double precision,
                (COALESCE(i.heap_blks_hit, 0) + COALESCE(i.heap_blks_read, 0))::double precision
            )::numeric, 4),
        r.table_bytes,
        r.index_bytes,
        r.toast_bytes,
        r.total_bytes,
        s.last_vacuum,
        s.last_autovacuum,
        s.last_analyze,
        s.last_autoanalyze,
        COALESCE(s.n_mod_since_analyze, 0),
        COALESCE(s.vacuum_count, 0),
        COALESCE(s.autovacuum_count, 0),
        COALESCE(s.analyze_count, 0),
        COALESCE(s.autoanalyze_count, 0),
        r.is_partitioned,
        r.relispartition,
        round(
            pg_slow_safe_ratio(
                COALESCE(s.seq_scan, 0)::double precision,
                (COALESCE(s.seq_scan, 0) + COALESCE(s.idx_scan, 0))::double precision
            )::numeric, 4),
        round(
            pg_slow_safe_ratio(
                COALESCE(s.seq_tup_read, 0)::double precision,
                NULLIF(COALESCE(s.seq_scan, 0), 0)::double precision
            )::numeric, 2),
        round(
            pg_slow_safe_ratio(
                COALESCE(s.n_tup_hot_upd, 0)::double precision,
                NULLIF(COALESCE(s.n_tup_upd, 0), 0)::double precision
            )::numeric, 4),
        round(
            pg_slow_safe_ratio(
                COALESCE(s.n_dead_tup, 0)::double precision,
                NULLIF(COALESCE(s.n_live_tup, 0) + COALESCE(s.n_dead_tup, 0), 0)::double precision
            )::numeric, 4),
        round(
            pg_slow_safe_ratio(
                r.index_bytes::double precision,
                NULLIF(r.table_bytes, 0)::double precision
            )::numeric, 3),
        round(
            pg_slow_safe_ratio(
                (COALESCE(s.n_tup_ins,0)+COALESCE(s.n_tup_upd,0)+COALESCE(s.n_tup_del,0))::double precision,
                NULLIF(COALESCE(s.n_live_tup, 0), 0)::double precision
            )::numeric, 3)
    FROM rels AS r
    LEFT JOIN st AS s ON s.relid = r.reloid
    LEFT JOIN io AS i ON i.relid = r.reloid
    ORDER BY r.total_bytes DESC, r.nspname, r.relname
    LIMIT v_limit;
END;
$$;

COMMENT ON FUNCTION pg_slow_tables(text, integer, boolean) IS
    'Table access/size/maintenance counters from catalogs; estimates are not exact counts';

REVOKE ALL ON FUNCTION pg_slow_tables(text, integer, boolean) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION pg_slow_tables(text, integer, boolean) TO PUBLIC;

-- ---------------------------------------------------------------------------
-- Sequential scan candidates
-- ---------------------------------------------------------------------------

CREATE FUNCTION pg_slow_scan_candidates(
    schema_name text DEFAULT NULL,
    min_table_bytes bigint DEFAULT 10485760,
    min_seq_scan bigint DEFAULT 50,
    min_avg_seq_tup_read double precision DEFAULT 10000,
    result_limit integer DEFAULT 50,
    include_system boolean DEFAULT false
)
RETURNS TABLE (
    nspname name,
    relname name,
    table_bytes bigint,
    seq_scan bigint,
    seq_tup_read bigint,
    avg_seq_tup_read numeric,
    idx_scan bigint,
    signals text[],
    evidence text,
    investigations text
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
        RAISE EXCEPTION 'pg_slow_scan_candidates: result_limit must be >= 1';
    END IF;
    v_limit := result_limit;

    RETURN QUERY
    SELECT
        t.nspname,
        t.relname,
        t.table_bytes,
        t.seq_scan,
        t.seq_tup_read,
        t.avg_seq_tup_read,
        t.idx_scan,
        ARRAY_REMOVE(ARRAY[
            CASE WHEN t.table_bytes >= min_table_bytes AND t.seq_scan >= min_seq_scan
                 THEN 'LARGE_TABLE_SCAN_ACTIVITY' END,
            CASE WHEN t.seq_tup_read >= (min_avg_seq_tup_read * min_seq_scan)
                 THEN 'HIGH_SEQUENTIAL_TUPLES_READ' END,
            CASE WHEN t.seq_scan >= min_seq_scan
                  AND COALESCE(t.avg_seq_tup_read, 0) >= min_avg_seq_tup_read
                 THEN 'REPEATED_LARGE_SCANS' END,
            CASE WHEN t.seq_scan >= min_seq_scan AND t.idx_scan = 0
                 THEN 'LOW_INDEX_ACCESS_ACTIVITY' END,
            CASE WHEN t.last_analyze IS NULL AND t.last_autoanalyze IS NULL
                 THEN 'INSUFFICIENT_STATISTICS' END
        ], NULL),
        format(
            'table_bytes=%s seq_scan=%s seq_tup_read=%s avg_seq_tup=%s idx_scan=%s',
            t.table_bytes, t.seq_scan, t.seq_tup_read, t.avg_seq_tup_read, t.idx_scan
        ),
        'Table-level counters alone cannot prove a missing index. Inspect query patterns, selectivity, and EXPLAIN plans before considering indexes. Large sequential scans can be appropriate.'
    FROM pg_slow_tables(schema_name, 100000, include_system) AS t
    WHERE t.relkind IN ('r', 'm')
      AND t.table_bytes >= min_table_bytes
      AND (
            t.seq_scan >= min_seq_scan
         OR t.seq_tup_read >= (min_avg_seq_tup_read * GREATEST(min_seq_scan, 1))
      )
    ORDER BY t.seq_tup_read DESC, t.table_bytes DESC
    LIMIT v_limit;
END;
$$;

COMMENT ON FUNCTION pg_slow_scan_candidates(text, bigint, bigint, double precision, integer, boolean) IS
    'Large-table sequential scan investigation candidates; not automatic index advice';

REVOKE ALL ON FUNCTION pg_slow_scan_candidates(text, bigint, bigint, double precision, integer, boolean) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION pg_slow_scan_candidates(text, bigint, bigint, double precision, integer, boolean) TO PUBLIC;

-- ---------------------------------------------------------------------------
-- HOT updates
-- ---------------------------------------------------------------------------

CREATE FUNCTION pg_slow_hot_updates(
    schema_name text DEFAULT NULL,
    min_updates bigint DEFAULT 1000,
    max_hot_ratio double precision DEFAULT 0.50,
    result_limit integer DEFAULT 50,
    include_system boolean DEFAULT false
)
RETURNS TABLE (
    nspname name,
    relname name,
    n_tup_upd bigint,
    n_tup_hot_upd bigint,
    n_tup_nonhot_upd bigint,
    hot_update_ratio numeric,
    fillfactor double precision,
    n_live_tup bigint,
    n_dead_tup bigint,
    table_bytes bigint,
    index_bytes bigint,
    index_count bigint,
    signals text[],
    investigations text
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
        RAISE EXCEPTION 'pg_slow_hot_updates: result_limit must be >= 1';
    END IF;
    v_limit := result_limit;

    RETURN QUERY
    WITH
    rels AS (
        SELECT
            n.nspname,
            c.relname,
            c.oid AS reloid,
            c.reloptions,
            pg_catalog.pg_relation_size(c.oid) AS table_bytes,
            pg_catalog.pg_indexes_size(c.oid) AS index_bytes,
            pg_slow_reloptions_float(c.reloptions, 'fillfactor', 100) AS fillfactor
        FROM pg_catalog.pg_class AS c
        JOIN pg_catalog.pg_namespace AS n ON n.oid = c.relnamespace
        WHERE c.relkind IN ('r', 'm')
          AND (include_system OR NOT pg_slow_is_system_namespace(n.nspname))
          AND (schema_name IS NULL OR n.nspname = schema_name::name)
    ),
    st AS (
        SELECT
            s.relid,
            COALESCE(s.n_tup_upd, 0) AS n_tup_upd,
            COALESCE(s.n_tup_hot_upd, 0) AS n_tup_hot_upd,
            COALESCE(s.n_live_tup, 0) AS n_live_tup,
            COALESCE(s.n_dead_tup, 0) AS n_dead_tup
        FROM pg_catalog.pg_stat_all_tables AS s
    ),
    idxcnt AS (
        SELECT i.indrelid, count(*)::bigint AS index_count
        FROM pg_catalog.pg_index AS i
        GROUP BY i.indrelid
    )
    SELECT
        r.nspname,
        r.relname,
        s.n_tup_upd,
        s.n_tup_hot_upd,
        GREATEST(s.n_tup_upd - s.n_tup_hot_upd, 0),
        round(pg_slow_safe_ratio(s.n_tup_hot_upd::double precision, NULLIF(s.n_tup_upd, 0)::double precision)::numeric, 4),
        r.fillfactor,
        s.n_live_tup,
        s.n_dead_tup,
        r.table_bytes,
        r.index_bytes,
        COALESCE(ic.index_count, 0),
        ARRAY_REMOVE(ARRAY[
            CASE WHEN s.n_tup_upd >= min_updates THEN 'HIGH_UPDATE_ACTIVITY' END,
            CASE WHEN s.n_tup_upd >= min_updates
                  AND pg_slow_safe_ratio(s.n_tup_hot_upd::double precision, NULLIF(s.n_tup_upd, 0)::double precision) <= max_hot_ratio
                 THEN 'LOW_HOT_UPDATE_RATIO' END,
            CASE WHEN (s.n_tup_upd - s.n_tup_hot_upd) >= min_updates
                 THEN 'HIGH_NON_HOT_UPDATE_ACTIVITY' END,
            CASE WHEN COALESCE(ic.index_count, 0) >= 3
                  AND s.n_tup_upd >= min_updates
                  AND pg_slow_safe_ratio(s.n_tup_hot_upd::double precision, NULLIF(s.n_tup_upd, 0)::double precision) <= max_hot_ratio
                 THEN 'HIGH_INDEX_MAINTENANCE_CANDIDATE' END,
            CASE WHEN r.fillfactor < 100 THEN 'LOW_FILLFACTOR_REQUIRES_REVIEW' END,
            CASE WHEN s.n_tup_upd < min_updates THEN 'INSUFFICIENT_UPDATE_ACTIVITY' END
        ], NULL),
        'Low HOT ratio is not proof of insufficient fillfactor. Updates to indexed columns (and some expression indexes) are not HOT-eligible. Investigate updated columns and index set before changing fillfactor or dropping indexes.'
    FROM rels AS r
    JOIN st AS s ON s.relid = r.reloid
    LEFT JOIN idxcnt AS ic ON ic.indrelid = r.reloid
    WHERE s.n_tup_upd >= min_updates
      AND COALESCE(
            pg_slow_safe_ratio(s.n_tup_hot_upd::double precision, NULLIF(s.n_tup_upd, 0)::double precision),
            1
          ) <= max_hot_ratio
    ORDER BY (s.n_tup_upd - s.n_tup_hot_upd) DESC, s.n_tup_upd DESC
    LIMIT v_limit;
END;
$$;

COMMENT ON FUNCTION pg_slow_hot_updates(text, bigint, double precision, integer, boolean) IS
    'Tables with meaningful updates and low HOT ratios; investigation only';

REVOKE ALL ON FUNCTION pg_slow_hot_updates(text, bigint, double precision, integer, boolean) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION pg_slow_hot_updates(text, bigint, double precision, integer, boolean) TO PUBLIC;

-- ---------------------------------------------------------------------------
-- Vacuum / autovacuum
-- ---------------------------------------------------------------------------

CREATE FUNCTION pg_slow_vacuum(
    schema_name text DEFAULT NULL,
    result_limit integer DEFAULT 50,
    include_system boolean DEFAULT false
)
RETURNS TABLE (
    nspname name,
    relname name,
    n_live_tup bigint,
    n_dead_tup bigint,
    dead_tuple_ratio numeric,
    reltuples real,
    n_ins_since_vacuum bigint,
    last_vacuum timestamptz,
    last_autovacuum timestamptz,
    vacuum_count bigint,
    autovacuum_count bigint,
    autovacuum_enabled boolean,
    effective_vacuum_threshold double precision,
    effective_vacuum_scale_factor double precision,
    estimated_vacuum_trigger_threshold double precision,
    estimated_insert_trigger_threshold double precision,
    xid_age integer,
    mxid_age integer,
    vacuum_in_progress boolean,
    signals text[],
    investigations text
)
LANGUAGE plpgsql
STABLE
SET search_path FROM CURRENT
AS $$
#variable_conflict use_column
DECLARE
    v_limit integer;
    v_thresh double precision;
    v_scale double precision;
    v_ins_thresh double precision;
    v_ins_scale double precision;
    v_enabled boolean;
BEGIN
    IF result_limit IS NULL OR result_limit < 1 THEN
        RAISE EXCEPTION 'pg_slow_vacuum: result_limit must be >= 1';
    END IF;
    v_limit := result_limit;
    v_thresh := current_setting('autovacuum_vacuum_threshold')::double precision;
    v_scale := current_setting('autovacuum_vacuum_scale_factor')::double precision;
    BEGIN
        v_ins_thresh := current_setting('autovacuum_vacuum_insert_threshold')::double precision;
    EXCEPTION WHEN undefined_object THEN
        v_ins_thresh := NULL;
    END;
    BEGIN
        v_ins_scale := current_setting('autovacuum_vacuum_insert_scale_factor')::double precision;
    EXCEPTION WHEN undefined_object THEN
        v_ins_scale := NULL;
    END;
    v_enabled := current_setting('autovacuum')::boolean;

    RETURN QUERY
    WITH
    rels AS (
        SELECT
            n.nspname,
            c.relname,
            c.oid AS reloid,
            c.reltuples,
            c.reloptions,
            c.relfrozenxid,
            c.relminmxid
        FROM pg_catalog.pg_class AS c
        JOIN pg_catalog.pg_namespace AS n ON n.oid = c.relnamespace
        WHERE c.relkind IN ('r', 'm')
          AND (include_system OR NOT pg_slow_is_system_namespace(n.nspname))
          AND (schema_name IS NULL OR n.nspname = schema_name::name)
    ),
    st AS (
        SELECT * FROM pg_catalog.pg_stat_all_tables
    ),
    prog AS (
        SELECT p.relid
        FROM pg_catalog.pg_stat_progress_vacuum AS p
    )
    SELECT
        r.nspname,
        r.relname,
        COALESCE(s.n_live_tup, 0),
        COALESCE(s.n_dead_tup, 0),
        round(
            pg_slow_safe_ratio(
                COALESCE(s.n_dead_tup, 0)::double precision,
                NULLIF(COALESCE(s.n_live_tup, 0) + COALESCE(s.n_dead_tup, 0), 0)::double precision
            )::numeric, 4),
        r.reltuples,
        COALESCE(s.n_ins_since_vacuum, 0),
        s.last_vacuum,
        s.last_autovacuum,
        COALESCE(s.vacuum_count, 0),
        COALESCE(s.autovacuum_count, 0),
        CASE
            WHEN NOT v_enabled THEN false
            ELSE pg_slow_reloptions_bool(r.reloptions, 'autovacuum_enabled', true)
        END,
        pg_slow_reloptions_float(r.reloptions, 'autovacuum_vacuum_threshold', v_thresh),
        pg_slow_reloptions_float(r.reloptions, 'autovacuum_vacuum_scale_factor', v_scale),
        pg_slow_reloptions_float(r.reloptions, 'autovacuum_vacuum_threshold', v_thresh)
          + pg_slow_reloptions_float(r.reloptions, 'autovacuum_vacuum_scale_factor', v_scale)
            * GREATEST(r.reltuples, 0)::double precision,
        CASE
            WHEN v_ins_thresh IS NULL THEN NULL
            ELSE pg_slow_reloptions_float(r.reloptions, 'autovacuum_vacuum_insert_threshold', v_ins_thresh)
               + COALESCE(pg_slow_reloptions_float(r.reloptions, 'autovacuum_vacuum_insert_scale_factor', COALESCE(v_ins_scale, 0)), 0)
                 * GREATEST(r.reltuples, 0)::double precision
        END,
        pg_catalog.age(r.relfrozenxid),
        pg_catalog.mxid_age(r.relminmxid),
        EXISTS (SELECT 1 FROM prog p WHERE p.relid = r.reloid),
        ARRAY_REMOVE(ARRAY[
            CASE WHEN COALESCE(s.n_dead_tup, 0) >= 10000
                  AND pg_slow_safe_ratio(
                        COALESCE(s.n_dead_tup, 0)::double precision,
                        NULLIF(COALESCE(s.n_live_tup, 0) + COALESCE(s.n_dead_tup, 0), 0)::double precision
                     ) >= 0.10
                 THEN 'HIGH_DEAD_TUPLE_ESTIMATE' END,
            CASE WHEN COALESCE(s.n_dead_tup, 0) >=
                      (pg_slow_reloptions_float(r.reloptions, 'autovacuum_vacuum_threshold', v_thresh)
                       + pg_slow_reloptions_float(r.reloptions, 'autovacuum_vacuum_scale_factor', v_scale)
                         * GREATEST(r.reltuples, 0)::double precision)
                 THEN 'ESTIMATED_VACUUM_THRESHOLD_EXCEEDED' END,
            CASE WHEN (NOT v_enabled)
                   OR (NOT pg_slow_reloptions_bool(r.reloptions, 'autovacuum_enabled', true))
                 THEN 'AUTOVACUUM_DISABLED' END,
            CASE WHEN pg_catalog.age(r.relfrozenxid) >= 500000000 THEN 'HIGH_XID_AGE' END,
            CASE WHEN pg_catalog.mxid_age(r.relminmxid) >= 500000000 THEN 'HIGH_MULTIXACT_AGE' END,
            CASE WHEN EXISTS (SELECT 1 FROM prog p WHERE p.relid = r.reloid)
                 THEN 'VACUUM_IN_PROGRESS' END,
            CASE WHEN v_ins_thresh IS NOT NULL
                  AND COALESCE(s.n_ins_since_vacuum, 0) >=
                      COALESCE(
                        pg_slow_reloptions_float(r.reloptions, 'autovacuum_vacuum_insert_threshold', v_ins_thresh)
                        + COALESCE(pg_slow_reloptions_float(r.reloptions, 'autovacuum_vacuum_insert_scale_factor', COALESCE(v_ins_scale,0)),0)
                          * GREATEST(r.reltuples,0)::double precision,
                        0)
                 THEN 'HIGH_INSERT_ACTIVITY_SINCE_VACUUM' END
        ], NULL),
        'Estimated thresholds are investigative approximations, not scheduling guarantees. Disabled autovacuum does not stop anti-wraparound vacuum. Do not run VACUUM from pg_slow. Also see pg_slow_vacuum_horizon() for xmin retention.'
    FROM rels AS r
    LEFT JOIN st AS s ON s.relid = r.reloid
    ORDER BY COALESCE(s.n_dead_tup, 0) DESC, pg_catalog.age(r.relfrozenxid) DESC
    LIMIT v_limit;
END;
$$;

COMMENT ON FUNCTION pg_slow_vacuum(text, integer, boolean) IS
    'Vacuum/autovacuum investigation candidates with version-aware threshold estimates';

REVOKE ALL ON FUNCTION pg_slow_vacuum(text, integer, boolean) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION pg_slow_vacuum(text, integer, boolean) TO PUBLIC;

-- ---------------------------------------------------------------------------
-- Statistics freshness
-- ---------------------------------------------------------------------------

CREATE FUNCTION pg_slow_statistics(
    schema_name text DEFAULT NULL,
    result_limit integer DEFAULT 50,
    include_system boolean DEFAULT false
)
RETURNS TABLE (
    nspname name,
    relname name,
    n_live_tup bigint,
    n_mod_since_analyze bigint,
    last_analyze timestamptz,
    last_autoanalyze timestamptz,
    analyze_count bigint,
    autoanalyze_count bigint,
    effective_analyze_threshold double precision,
    effective_analyze_scale_factor double precision,
    estimated_analyze_trigger_threshold double precision,
    default_statistics_target integer,
    has_extended_stats boolean,
    is_partitioned boolean,
    signals text[],
    investigations text
)
LANGUAGE plpgsql
STABLE
SET search_path FROM CURRENT
AS $$
#variable_conflict use_column
DECLARE
    v_limit integer;
    v_thresh double precision;
    v_scale double precision;
    v_enabled boolean;
    v_default_target integer;
BEGIN
    IF result_limit IS NULL OR result_limit < 1 THEN
        RAISE EXCEPTION 'pg_slow_statistics: result_limit must be >= 1';
    END IF;
    v_limit := result_limit;
    v_thresh := current_setting('autovacuum_analyze_threshold')::double precision;
    v_scale := current_setting('autovacuum_analyze_scale_factor')::double precision;
    v_enabled := current_setting('autovacuum')::boolean;
    v_default_target := current_setting('default_statistics_target')::integer;

    RETURN QUERY
    WITH
    rels AS (
        SELECT
            n.nspname,
            c.relname,
            c.oid AS reloid,
            c.relkind,
            c.reltuples,
            c.reloptions,
            c.relkind = 'p' AS is_partitioned
        FROM pg_catalog.pg_class AS c
        JOIN pg_catalog.pg_namespace AS n ON n.oid = c.relnamespace
        WHERE c.relkind IN ('r', 'p', 'm')
          AND (include_system OR NOT pg_slow_is_system_namespace(n.nspname))
          AND (schema_name IS NULL OR n.nspname = schema_name::name)
    ),
    st AS (
        SELECT * FROM pg_catalog.pg_stat_all_tables
    ),
    ext AS (
        SELECT s.stxrelid, true AS has_ext
        FROM pg_catalog.pg_statistic_ext AS s
        GROUP BY s.stxrelid
    )
    SELECT
        r.nspname,
        r.relname,
        COALESCE(s.n_live_tup, 0),
        COALESCE(s.n_mod_since_analyze, 0),
        s.last_analyze,
        s.last_autoanalyze,
        COALESCE(s.analyze_count, 0),
        COALESCE(s.autoanalyze_count, 0),
        pg_slow_reloptions_float(r.reloptions, 'autovacuum_analyze_threshold', v_thresh),
        pg_slow_reloptions_float(r.reloptions, 'autovacuum_analyze_scale_factor', v_scale),
        pg_slow_reloptions_float(r.reloptions, 'autovacuum_analyze_threshold', v_thresh)
          + pg_slow_reloptions_float(r.reloptions, 'autovacuum_analyze_scale_factor', v_scale)
            * GREATEST(r.reltuples, 0)::double precision,
        v_default_target,
        COALESCE(e.has_ext, false),
        r.is_partitioned,
        ARRAY_REMOVE(ARRAY[
            CASE WHEN COALESCE(s.n_mod_since_analyze, 0) >= 1000 THEN 'HIGH_MODIFICATIONS_SINCE_ANALYZE' END,
            CASE WHEN COALESCE(s.n_mod_since_analyze, 0) >=
                      (pg_slow_reloptions_float(r.reloptions, 'autovacuum_analyze_threshold', v_thresh)
                       + pg_slow_reloptions_float(r.reloptions, 'autovacuum_analyze_scale_factor', v_scale)
                         * GREATEST(r.reltuples, 0)::double precision)
                 THEN 'ESTIMATED_ANALYZE_THRESHOLD_EXCEEDED' END,
            CASE WHEN s.last_analyze IS NULL AND s.last_autoanalyze IS NULL
                  AND COALESCE(s.n_live_tup, 0) > 0
                 THEN 'NO_ANALYZE_OBSERVED' END,
            CASE WHEN r.is_partitioned THEN 'PARTITIONED_PARENT_STATISTICS_REVIEW' END,
            CASE WHEN (NOT v_enabled)
                   OR (NOT pg_slow_reloptions_bool(r.reloptions, 'autovacuum_enabled', true))
                 THEN 'AUTOVACUUM_DISABLED' END
        ], NULL),
        'Stale statistics may affect plans but are not proof of a specific bad plan without EXPLAIN evidence. Do not auto-run ANALYZE or change statistics targets from pg_slow.'
    FROM rels AS r
    LEFT JOIN st AS s ON s.relid = r.reloid
    LEFT JOIN ext AS e ON e.stxrelid = r.reloid
    WHERE COALESCE(s.n_mod_since_analyze, 0) > 0
       OR (s.last_analyze IS NULL AND s.last_autoanalyze IS NULL AND COALESCE(s.n_live_tup, 0) > 0)
       OR r.is_partitioned
    ORDER BY COALESCE(s.n_mod_since_analyze, 0) DESC, r.nspname, r.relname
    LIMIT v_limit;
END;
$$;

COMMENT ON FUNCTION pg_slow_statistics(text, integer, boolean) IS
    'ANALYZE freshness investigation candidates; does not expose sensitive pg_stats MCVs/histograms';

REVOKE ALL ON FUNCTION pg_slow_statistics(text, integer, boolean) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION pg_slow_statistics(text, integer, boolean) TO PUBLIC;

-- ---------------------------------------------------------------------------
-- Storage health (not exact bloat %)
-- ---------------------------------------------------------------------------

CREATE FUNCTION pg_slow_storage_health(
    schema_name text DEFAULT NULL,
    result_limit integer DEFAULT 50,
    include_system boolean DEFAULT false
)
RETURNS TABLE (
    nspname name,
    relname name,
    table_bytes bigint,
    index_bytes bigint,
    toast_bytes bigint,
    total_bytes bigint,
    n_live_tup bigint,
    n_dead_tup bigint,
    dead_tuple_ratio numeric,
    relpages bigint,
    index_to_table_ratio numeric,
    bytes_per_live_tup numeric,
    fillfactor double precision,
    signals text[],
    investigations text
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
        RAISE EXCEPTION 'pg_slow_storage_health: result_limit must be >= 1';
    END IF;
    v_limit := result_limit;

    RETURN QUERY
    SELECT
        t.nspname,
        t.relname,
        t.table_bytes,
        t.index_bytes,
        t.toast_bytes,
        t.total_bytes,
        t.n_live_tup,
        t.n_dead_tup,
        t.dead_tuple_ratio,
        c.relpages::bigint,
        t.index_to_table_ratio,
        round(
            pg_slow_safe_ratio(
                t.table_bytes::double precision,
                NULLIF(t.n_live_tup, 0)::double precision
            )::numeric, 2),
        pg_slow_reloptions_float(c.reloptions, 'fillfactor', 100),
        ARRAY_REMOVE(ARRAY[
            CASE WHEN COALESCE(t.dead_tuple_ratio, 0) >= 0.20
                  AND t.n_dead_tup >= 10000
                 THEN 'HIGH_DEAD_TUPLE_ESTIMATE' END,
            CASE WHEN COALESCE(t.index_to_table_ratio, 0) >= 2.0
                  AND t.index_bytes >= 10485760
                 THEN 'LARGE_INDEX_FOOTPRINT' END,
            CASE WHEN t.toast_bytes >= GREATEST(t.table_bytes, 1)
                  AND t.toast_bytes >= 10485760
                 THEN 'LARGE_TOAST_FOOTPRINT' END,
            CASE WHEN t.n_live_tup > 0
                  AND pg_slow_safe_ratio(t.table_bytes::double precision, t.n_live_tup::double precision) >= 2048
                 THEN 'LOW_ESTIMATED_LIVE_TUPLE_DENSITY' END,
            CASE WHEN t.total_bytes >= 104857600 THEN 'STORAGE_INVESTIGATION_CANDIDATE' END
        ], NULL),
        'Dead-tuple ratio is NOT physical bloat percentage. bytes/live_tup is not reclaimable space. Do not treat these as VACUUM FULL/REINDEX mandates. Accurate physical bloat needs separate measurement (e.g. optional pgstattuple) outside pg_slow.'
    FROM pg_slow_tables(schema_name, 100000, include_system) AS t
    JOIN pg_catalog.pg_namespace AS n ON n.nspname = t.nspname
    JOIN pg_catalog.pg_class AS c ON c.relnamespace = n.oid AND c.relname = t.relname
    WHERE t.relkind IN ('r', 'm')
    ORDER BY t.total_bytes DESC
    LIMIT v_limit;
END;
$$;

COMMENT ON FUNCTION pg_slow_storage_health(text, integer, boolean) IS
    'Structural storage observations; deliberately does not report exact bloat percentages';

REVOKE ALL ON FUNCTION pg_slow_storage_health(text, integer, boolean) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION pg_slow_storage_health(text, integer, boolean) TO PUBLIC;

-- ---------------------------------------------------------------------------
-- Index health / build state
-- ---------------------------------------------------------------------------

CREATE FUNCTION pg_slow_index_health(
    schema_name text DEFAULT NULL,
    result_limit integer DEFAULT 50,
    include_system boolean DEFAULT false
)
RETURNS TABLE (
    nspname name,
    relname name,
    indexrelname name,
    index_bytes bigint,
    amname name,
    indisvalid boolean,
    indisready boolean,
    indislive boolean,
    indcheckxmin boolean,
    constraint_names text[],
    replica_identity text,
    index_build_in_progress boolean,
    signals text[],
    investigations text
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
        RAISE EXCEPTION 'pg_slow_index_health: result_limit must be >= 1';
    END IF;
    v_limit := result_limit;

    RETURN QUERY
    WITH
    build AS (
        SELECT p.index_relid
        FROM pg_catalog.pg_stat_progress_create_index AS p
    )
    SELECT
        i.nspname,
        i.relname,
        i.indexrelname,
        i.index_bytes,
        i.amname,
        i.indisvalid,
        i.indisready,
        idx.indislive,
        idx.indcheckxmin,
        i.constraint_names,
        i.replica_identity,
        EXISTS (SELECT 1 FROM build b WHERE b.index_relid = i.indexrelid),
        ARRAY_REMOVE(ARRAY[
            CASE WHEN NOT i.indisvalid THEN 'INVALID_INDEX' END,
            CASE WHEN NOT i.indisready THEN 'INDEX_NOT_READY' END,
            CASE WHEN NOT idx.indislive THEN 'INDEX_NOT_LIVE' END,
            CASE WHEN EXISTS (SELECT 1 FROM build b WHERE b.index_relid = i.indexrelid)
                 THEN 'INDEX_BUILD_IN_PROGRESS' END,
            CASE WHEN i.indisvalid AND i.indisready AND idx.indislive
                  AND NOT EXISTS (SELECT 1 FROM build b WHERE b.index_relid = i.indexrelid)
                 THEN 'NO_SIGNIFICANT_SIGNAL_OBSERVED' END,
            CASE WHEN NOT i.indisvalid OR NOT i.indisready OR NOT idx.indislive
                 THEN 'INDEX_STATE_REQUIRES_REVIEW' END
        ], NULL),
        'Invalid/not-ready indexes may be transient during CREATE INDEX CONCURRENTLY or leftover from failed builds. Do not auto-REINDEX or DROP from pg_slow.'
    FROM pg_slow_indexes(schema_name, NULL, 0, 100000, include_system) AS i
    JOIN pg_catalog.pg_index AS idx ON idx.indexrelid = i.indexrelid
    WHERE (NOT i.indisvalid)
       OR (NOT i.indisready)
       OR (NOT idx.indislive)
       OR EXISTS (SELECT 1 FROM build b WHERE b.index_relid = i.indexrelid)
    ORDER BY i.indisvalid ASC, i.index_bytes DESC
    LIMIT v_limit;
END;
$$;

COMMENT ON FUNCTION pg_slow_index_health(text, integer, boolean) IS
    'Index validity/readiness/build-progress investigation; no destructive commands';

REVOKE ALL ON FUNCTION pg_slow_index_health(text, integer, boolean) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION pg_slow_index_health(text, integer, boolean) TO PUBLIC;

-- ---------------------------------------------------------------------------
-- Unified structural report
-- ---------------------------------------------------------------------------

CREATE FUNCTION pg_slow_structural(
    schema_name text DEFAULT NULL,
    result_limit integer DEFAULT 100
)
RETURNS TABLE (
    object_type text,
    nspname name,
    object_name name,
    object_oid oid,
    related_table name,
    signal text,
    priority text,
    observed_metric text,
    threshold text,
    evidence text,
    investigations text,
    observation_status text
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
        RAISE EXCEPTION 'pg_slow_structural: result_limit must be >= 1';
    END IF;
    v_limit := result_limit;

    RETURN QUERY
    WITH
    health AS (
        SELECT * FROM pg_slow_index_health(schema_name, 100, false)
    ),
    unused AS (
        SELECT * FROM pg_slow_unused_indexes(schema_name, 1048576, 0, 100, false)
    ),
    dups AS (
        SELECT * FROM pg_slow_duplicate_indexes(schema_name, 50, false)
    ),
    fks AS (
        SELECT * FROM pg_slow_foreign_keys(schema_name, 50, false)
    ),
    hot AS (
        SELECT * FROM pg_slow_hot_updates(schema_name, 1000, 0.50, 50, false)
    ),
    vac AS (
        SELECT * FROM pg_slow_vacuum(schema_name, 50, false)
    ),
    stats AS (
        SELECT * FROM pg_slow_statistics(schema_name, 50, false)
    ),
    storage AS (
        SELECT * FROM pg_slow_storage_health(schema_name, 50, false)
    ),
    rows AS (
        SELECT
            'INDEX_HEALTH'::text,
            h.nspname,
            h.indexrelname,
            NULL::oid,
            h.relname,
            unnest(ARRAY_REMOVE(h.signals, 'NO_SIGNIFICANT_SIGNAL_OBSERVED')),
            CASE
                WHEN 'INVALID_INDEX' = ANY (h.signals) THEN 'HIGH'
                WHEN 'INDEX_BUILD_IN_PROGRESS' = ANY (h.signals) THEN 'INFO'
                ELSE 'MEDIUM'
            END,
            'indisvalid=' || h.indisvalid::text,
            NULL::text,
            array_to_string(h.signals, ','),
            h.investigations,
            'POINT_IN_TIME'::text
        FROM health h

        UNION ALL
        SELECT
            'INDEX_USAGE',
            u.nspname,
            u.indexrelname,
            NULL,
            u.relname,
            u.classification,
            CASE
                WHEN u.classification IN ('CONSTRAINT_PROTECTED', 'REPLICA_IDENTITY_PROTECTED', 'INSUFFICIENT_OBSERVATION')
                    THEN 'INFO'
                WHEN u.classification = 'LARGE_LOW_USAGE_INDEX' THEN 'MEDIUM'
                ELSE 'INFO'
            END,
            'idx_scan=' || u.idx_scan::text || ' bytes=' || u.index_bytes::text,
            'min_index_bytes filter applies',
            u.evidence,
            u.investigations,
            'POINT_IN_TIME'
        FROM unused u
        WHERE u.classification NOT IN ('CONSTRAINT_PROTECTED', 'REPLICA_IDENTITY_PROTECTED')

        UNION ALL
        SELECT
            'INDEX_OVERLAP',
            d.nspname,
            d.index_a,
            NULL,
            d.relname,
            d.classification,
            CASE WHEN d.classification = 'STRUCTURALLY_EQUIVALENT' THEN 'MEDIUM' ELSE 'INFO' END,
            d.index_a || ' vs ' || d.index_b,
            NULL,
            d.evidence,
            d.investigations,
            'POINT_IN_TIME'
        FROM dups d

        UNION ALL
        SELECT
            'FOREIGN_KEY_COVERAGE',
            f.referencing_schema,
            f.constraint_name,
            NULL,
            f.referencing_table,
            f.coverage_classification,
            CASE
                WHEN f.coverage_classification = 'NO_SUITABLE_INDEX_OBSERVED'
                 AND f.referencing_table_bytes >= 10485760 THEN 'MEDIUM'
                ELSE 'INFO'
            END,
            'table_bytes=' || f.referencing_table_bytes::text,
            NULL,
            f.evidence,
            f.investigations,
            'POINT_IN_TIME'
        FROM fks f
        WHERE f.coverage_classification IS DISTINCT FROM 'COVERED'

        UNION ALL
        SELECT
            'UPDATE_EFFICIENCY',
            h.nspname,
            h.relname,
            NULL,
            h.relname,
            unnest(h.signals),
            'MEDIUM',
            'hot_ratio=' || COALESCE(h.hot_update_ratio::text, 'NULL'),
            'min_updates / max_hot_ratio filters',
            array_to_string(h.signals, ','),
            h.investigations,
            'POINT_IN_TIME'
        FROM hot h

        UNION ALL
        SELECT
            'VACUUM',
            v.nspname,
            v.relname,
            NULL,
            v.relname,
            unnest(v.signals),
            CASE
                WHEN 'HIGH_XID_AGE' = ANY (v.signals) OR 'HIGH_MULTIXACT_AGE' = ANY (v.signals)
                    THEN 'HIGH'
                WHEN 'ESTIMATED_VACUUM_THRESHOLD_EXCEEDED' = ANY (v.signals)
                  OR 'HIGH_DEAD_TUPLE_ESTIMATE' = ANY (v.signals)
                    THEN 'MEDIUM'
                ELSE 'INFO'
            END,
            'dead=' || v.n_dead_tup::text || ' xid_age=' || v.xid_age::text,
            'estimated threshold=' || COALESCE(v.estimated_vacuum_trigger_threshold::text, 'NULL'),
            array_to_string(v.signals, ','),
            v.investigations,
            'POINT_IN_TIME'
        FROM vac v
        WHERE cardinality(v.signals) > 0

        UNION ALL
        SELECT
            'STATISTICS',
            s.nspname,
            s.relname,
            NULL,
            s.relname,
            unnest(s.signals),
            CASE
                WHEN 'ESTIMATED_ANALYZE_THRESHOLD_EXCEEDED' = ANY (s.signals) THEN 'MEDIUM'
                ELSE 'INFO'
            END,
            'n_mod_since_analyze=' || s.n_mod_since_analyze::text,
            'estimated threshold=' || COALESCE(s.estimated_analyze_trigger_threshold::text, 'NULL'),
            array_to_string(s.signals, ','),
            s.investigations,
            'POINT_IN_TIME'
        FROM stats s
        WHERE cardinality(s.signals) > 0

        UNION ALL
        SELECT
            'STORAGE',
            st.nspname,
            st.relname,
            NULL,
            st.relname,
            unnest(st.signals),
            'INFO',
            'total_bytes=' || st.total_bytes::text,
            NULL,
            array_to_string(st.signals, ','),
            st.investigations,
            'POINT_IN_TIME'
        FROM storage st
        WHERE cardinality(st.signals) > 0
    )
    SELECT *
    FROM rows
    ORDER BY
        CASE priority WHEN 'HIGH' THEN 0 WHEN 'MEDIUM' THEN 1 ELSE 2 END,
        object_type,
        nspname,
        object_name
    LIMIT v_limit;
END;
$$;

COMMENT ON FUNCTION pg_slow_structural(text, integer) IS
    'Prioritized structural investigation report; not a health score';

REVOKE ALL ON FUNCTION pg_slow_structural(text, integer) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION pg_slow_structural(text, integer) TO PUBLIC;

-- ---------------------------------------------------------------------------
-- Structural summary
-- ---------------------------------------------------------------------------

CREATE FUNCTION pg_slow_structural_summary(
    schema_name text DEFAULT NULL
)
RETURNS TABLE (
    user_tables bigint,
    leaf_partitions bigint,
    partitioned_parents bigint,
    physical_indexes bigint,
    total_table_bytes bigint,
    total_index_bytes bigint,
    total_toast_bytes bigint,
    total_live_tup bigint,
    total_dead_tup bigint,
    weighted_hot_update_ratio numeric,
    invalid_index_candidates bigint,
    low_usage_index_candidates bigint,
    structurally_equivalent_pairs bigint,
    foreign_key_coverage_candidates bigint,
    vacuum_investigation_candidates bigint,
    statistics_freshness_candidates bigint,
    incomplete_observations bigint
)
LANGUAGE plpgsql
STABLE
SET search_path FROM CURRENT
AS $$
BEGIN
    RETURN QUERY
    WITH
    classes AS (
        SELECT
            c.oid,
            c.relkind,
            c.relispartition,
            c.reltoastrelid,
            n.nspname
        FROM pg_catalog.pg_class AS c
        JOIN pg_catalog.pg_namespace AS n ON n.oid = c.relnamespace
        WHERE NOT pg_slow_is_system_namespace(n.nspname)
          AND (schema_name IS NULL OR n.nspname = schema_name::name)
          AND c.relkind IN ('r', 'p', 'm', 'i', 'I')
    ),
    tables AS (
        SELECT c.oid, c.relkind, c.relispartition, c.reltoastrelid
        FROM classes c
        WHERE c.relkind IN ('r', 'p', 'm')
    ),
    sizes AS (
        SELECT
            sum(pg_catalog.pg_relation_size(t.oid)) FILTER (WHERE t.relkind IN ('r', 'm') AND NOT t.relispartition)::bigint AS table_bytes_nonpart,
            -- partition leaf heap storage only (avoid counting partitioned parents)
            sum(pg_catalog.pg_relation_size(t.oid)) FILTER (WHERE t.relkind = 'r' AND t.relispartition)::bigint AS table_bytes_parts,
            sum(pg_catalog.pg_indexes_size(t.oid)) FILTER (WHERE t.relkind IN ('r', 'm'))::bigint AS index_bytes,
            sum(CASE WHEN t.reltoastrelid <> 0 THEN pg_catalog.pg_relation_size(t.reltoastrelid) ELSE 0 END)
                FILTER (WHERE t.relkind IN ('r', 'm'))::bigint AS toast_bytes
        FROM tables t
    ),
    stats AS (
        SELECT
            sum(COALESCE(s.n_live_tup, 0))::bigint AS live_tup,
            sum(COALESCE(s.n_dead_tup, 0))::bigint AS dead_tup,
            sum(COALESCE(s.n_tup_hot_upd, 0))::bigint AS hot,
            sum(COALESCE(s.n_tup_upd, 0))::bigint AS upd
        FROM tables t
        JOIN pg_catalog.pg_stat_all_tables s ON s.relid = t.oid
        WHERE t.relkind IN ('r', 'm')
    )
    SELECT
        (SELECT count(*) FROM tables t WHERE t.relkind IN ('r', 'm') AND NOT t.relispartition),
        (SELECT count(*) FROM tables t WHERE t.relkind = 'r' AND t.relispartition),
        (SELECT count(*) FROM tables t WHERE t.relkind = 'p'),
        (SELECT count(*) FROM classes c WHERE c.relkind = 'i'),
        COALESCE((SELECT COALESCE(table_bytes_nonpart,0) + COALESCE(table_bytes_parts,0) FROM sizes), 0),
        COALESCE((SELECT index_bytes FROM sizes), 0),
        COALESCE((SELECT toast_bytes FROM sizes), 0),
        COALESCE((SELECT live_tup FROM stats), 0),
        COALESCE((SELECT dead_tup FROM stats), 0),
        round(
            pg_slow_safe_ratio(
                (SELECT hot FROM stats)::double precision,
                NULLIF((SELECT upd FROM stats), 0)::double precision
            )::numeric, 4),
        (SELECT count(*) FROM pg_slow_index_health(schema_name, 100000, false) h
          WHERE 'INVALID_INDEX' = ANY (h.signals)),
        (SELECT count(*) FROM pg_slow_unused_indexes(schema_name, 1048576, 0, 100000, false) u
          WHERE u.classification IN ('NO_USAGE_OBSERVED', 'LOW_USAGE_OBSERVED', 'LARGE_LOW_USAGE_INDEX')),
        (SELECT count(*) FROM pg_slow_duplicate_indexes(schema_name, 100000, false) d
          WHERE d.classification = 'STRUCTURALLY_EQUIVALENT'),
        (SELECT count(*) FROM pg_slow_foreign_keys(schema_name, 100000, false) f
          WHERE f.coverage_classification = 'NO_SUITABLE_INDEX_OBSERVED'),
        (SELECT count(*) FROM pg_slow_vacuum(schema_name, 100000, false) v
          WHERE cardinality(v.signals) > 0),
        (SELECT count(*) FROM pg_slow_statistics(schema_name, 100000, false) s
          WHERE cardinality(s.signals) > 0),
        (SELECT count(*) FROM pg_slow_unused_indexes(schema_name, 0, 0, 100000, false) u
          WHERE u.classification = 'INSUFFICIENT_OBSERVATION');
END;
$$;

COMMENT ON FUNCTION pg_slow_structural_summary(text) IS
    'Database-level structural observation counts; not an overall health percentage';

REVOKE ALL ON FUNCTION pg_slow_structural_summary(text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION pg_slow_structural_summary(text) TO PUBLIC;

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

/* ---- pg_slow 0.7.0 unified investigation engine ---- */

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

/* ---- pg_slow 0.8.0 performance hardening ---- */

/* pg_slow 0.8.0 additions — performance hardening
 *
 * CREATE OR REPLACE optimized implementations. Signatures and semantics preserved.
 * Measured 0.7.0 bottlenecks addressed:
 * 1) pg_slow_report ran investigation twice (summary + findings).
 * 2) investigate incident path scanned blocking graphs twice (root_blockers + tree).
 * 3) config_autovacuum rescanned pg_slow_vacuum three times at result_limit 100000.
 * 4) config_planner / config_report used oversized structural scans.
 */

-- ---------------------------------------------------------------------------
-- config_autovacuum: single vacuum + single statistics observation
-- ---------------------------------------------------------------------------

CREATE OR REPLACE FUNCTION pg_slow_config_autovacuum(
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
    v_scan_limit integer;
BEGIN
    IF result_limit IS NULL OR result_limit < 1 THEN
        RAISE EXCEPTION 'pg_slow_config_autovacuum: result_limit must be >= 1';
    END IF;
    v_limit := result_limit;
    v_av_on := COALESCE(pg_slow_setting_bool('autovacuum'), true);
    -- Bound structural scans: enough for signal detection without scanning entire catalogs thrice.
    v_scan_limit := LEAST(GREATEST(v_limit * 10, 100), 500);

    SELECT
        count(*) FILTER (
            WHERE 'ESTIMATED_VACUUM_THRESHOLD_EXCEEDED' = ANY (v.signals)
               OR 'HIGH_DEAD_TUPLE_ESTIMATE' = ANY (v.signals)
        ),
        count(*) FILTER (WHERE 'AUTOVACUUM_DISABLED' = ANY (v.signals)),
        count(*) FILTER (
            WHERE 'HIGH_XID_AGE' = ANY (v.signals)
               OR 'HIGH_MULTIXACT_AGE' = ANY (v.signals)
        )
    INTO v_vac_cand, v_disabled, v_high_xid
    FROM pg_slow_vacuum(NULL, v_scan_limit, false) AS v;

    SELECT count(*) INTO v_stats_cand
    FROM pg_slow_statistics(NULL, v_scan_limit, false) AS s
    WHERE cardinality(s.signals) > 0;

    SELECT count(*) INTO v_workers
    FROM pg_catalog.pg_stat_activity
    WHERE backend_type LIKE 'autovacuum%';

    -- Argument is min_xid_age (not a row limit).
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
            format('vacuum_signal_tables=%s analyze_signal_tables=%s active_av_workers=%s scan_limit=%s',
                   v_vac_cand, v_stats_cand, v_workers, v_scan_limit),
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
    'Autovacuum configuration observations; single bounded vacuum/statistics scan (0.8.0)';

-- ---------------------------------------------------------------------------
-- config_planner: bounded statistics scan
-- ---------------------------------------------------------------------------

CREATE OR REPLACE FUNCTION pg_slow_config_planner(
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
    v_scan_limit integer;
BEGIN
    IF result_limit IS NULL OR result_limit < 1 THEN
        RAISE EXCEPTION 'pg_slow_config_planner: result_limit must be >= 1';
    END IF;
    v_limit := result_limit;
    v_scan_limit := LEAST(GREATEST(v_limit * 5, 50), 200);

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
    FROM pg_slow_statistics(NULL, v_scan_limit, false) s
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
            format('statistics_candidate_tables=%s scan_limit=%s', v_stats_cand, v_scan_limit),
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
    'Planner configuration observations; bounded statistics scan (0.8.0)';

-- ---------------------------------------------------------------------------
-- config_report: reuse caller result_limit for child scans
-- ---------------------------------------------------------------------------

CREATE OR REPLACE FUNCTION pg_slow_config_report(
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
    v_child integer;
BEGIN
    IF result_limit IS NULL OR result_limit < 1 THEN
        RAISE EXCEPTION 'pg_slow_config_report: result_limit must be >= 1';
    END IF;
    v_min := upper(COALESCE(NULLIF(btrim(min_priority), ''), 'INFO'));
    IF v_min NOT IN ('HIGH', 'MEDIUM', 'INFO') THEN
        RAISE EXCEPTION 'pg_slow_config_report: min_priority must be HIGH, MEDIUM, or INFO';
    END IF;
    v_limit := result_limit;
    v_child := LEAST(GREATEST(v_limit, 25), 100);

    RETURN QUERY
    WITH
    all_rows AS (
        SELECT m.category, m.signal, m.priority, m.parameter_name, m.parameter_value,
               m.supporting_metric, m.evidence, m.metric_scope, m.completeness,
               m.investigations, m.related_function
        FROM pg_slow_config_memory(NULL, NULL, 'UNKNOWN', v_child) AS m
        UNION ALL
        SELECT w.category, w.signal, w.priority, w.parameter_name, w.parameter_value,
               w.supporting_metric, w.evidence, w.metric_scope, w.completeness,
               w.investigations, w.related_function
        FROM pg_slow_config_wal(v_child) AS w
        UNION ALL
        SELECT c.category, c.signal, c.priority, c.parameter_name, c.parameter_value,
               c.supporting_metric, c.evidence, c.metric_scope, c.completeness,
               c.investigations, c.related_function
        FROM pg_slow_config_checkpoints(v_child) AS c
        UNION ALL
        SELECT x.category, x.signal, x.priority, x.parameter_name, x.parameter_value,
               x.supporting_metric, x.evidence, x.metric_scope, x.completeness,
               x.investigations, x.related_function
        FROM pg_slow_config_connections(v_child) AS x
        UNION ALL
        SELECT p.category, p.signal, p.priority, p.parameter_name, p.parameter_value,
               p.supporting_metric, p.evidence, p.metric_scope, p.completeness,
               p.investigations, p.related_function
        FROM pg_slow_config_planner(v_child) AS p
        UNION ALL
        SELECT par.category, par.signal, par.priority, par.parameter_name, par.parameter_value,
               par.supporting_metric, par.evidence, par.metric_scope, par.completeness,
               par.investigations, par.related_function
        FROM pg_slow_config_parallel(v_child) AS par
        UNION ALL
        SELECT a.category, a.signal, a.priority, a.parameter_name, a.parameter_value,
               a.supporting_metric, a.evidence, a.metric_scope, a.completeness,
               a.investigations, a.related_function
        FROM pg_slow_config_autovacuum(v_child) AS a
        UNION ALL
        SELECT i.category, i.signal, i.priority, i.parameter_name, i.parameter_value,
               i.supporting_metric, i.evidence, i.metric_scope, i.completeness,
               i.investigations, i.related_function
        FROM pg_slow_config_io(v_child) AS i
        UNION ALL
        SELECT o.category, o.signal, o.priority, o.parameter_name, o.parameter_value,
               o.supporting_metric, o.evidence, o.metric_scope, o.completeness,
               o.investigations, o.related_function
        FROM pg_slow_config_observability(v_child) AS o
        UNION ALL
        SELECT k.category, k.signal, k.priority, k.parameter_name, k.parameter_value,
               k.supporting_metric, k.evidence, k.metric_scope, k.completeness,
               k.investigations, k.related_function
        FROM pg_slow_config_consistency(v_child) AS k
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
    'Prioritized configuration report; child scan budgets follow result_limit (0.8.0)';


-- ---------------------------------------------------------------------------
-- Unified investigation: single blocking-tree path (0.8.0)
-- ---------------------------------------------------------------------------

CREATE OR REPLACE FUNCTION pg_slow_investigate(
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
    -- One blocking-tree materialization (0.8.0): derive roots + depths without
    -- a second pg_slow_root_blockers() call that would re-scan the graph.
    tree AS MATERIALIZED (
        SELECT t.*
        FROM pg_slow_blocking_tree(v_scope, 16) AS t
        WHERE v_want_incident
    ),
    roots AS MATERIALIZED (
        SELECT
            t.root_blocking_pid AS blocking_pid,
            max(t.direct_blocked_count) AS direct_blocked_sessions,
            max(t.transitive_blocked_count) AS transitive_blocked_sessions,
            max(t.longest_lock_wait) AS longest_downstream_lock_wait,
            max(t.root_xact_age) AS xact_age,
            max(t.root_state) AS state,
            max(t.chain_depth) AS max_depth
        FROM tree AS t
        GROUP BY t.root_blocking_pid
        ORDER BY max(t.transitive_blocked_count) DESC NULLS LAST
        LIMIT v_mod_limit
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
                WHEN COALESCE(a.state, r.state, '') LIKE 'idle in transaction%'
                    THEN 'Idle transaction blocking workload'
                WHEN COALESCE(
                        CASE WHEN a.xact_start IS NULL THEN NULL ELSE pg_catalog.now() - a.xact_start END,
                        r.xact_age,
                        interval '0'
                     ) >= interval '5 minutes'
                    THEN 'Long-running transaction blocking workload'
                WHEN COALESCE(r.max_depth, 0) >= 2
                    THEN 'Multi-level blocking chain observed'
                ELSE 'Root blocker observed'
            END AS title,
            'DIRECTLY_OBSERVED'::text AS observation_status,
            CASE WHEN r.blocking_pid = 0 THEN 'PREPARED_TRANSACTION' ELSE 'SESSION' END AS entity_type,
            CASE
                WHEN r.blocking_pid = 0 THEN 'prepared_xact'
                ELSE format('pid=%s;backend_start=%s', r.blocking_pid, a.backend_start::text)
            END AS entity_id,
            format(
                'root_pid=%s state=%s xact_age=%s direct_blocked=%s transitive_blocked=%s longest_downstream_wait=%s max_depth=%s signals=%s idle_in_xact_timeout=%s',
                r.blocking_pid,
                COALESCE(a.state, r.state),
                COALESCE(CASE WHEN a.xact_start IS NULL THEN NULL ELSE pg_catalog.now() - a.xact_start END, r.xact_age),
                r.direct_blocked_sessions,
                r.transitive_blocked_sessions,
                r.longest_downstream_lock_wait,
                r.max_depth,
                array_to_string(ARRAY_REMOVE(ARRAY[
                    'BLOCKING_CHAIN',
                    CASE WHEN COALESCE(a.state, r.state, '') LIKE 'idle in transaction%'
                         THEN 'IDLE_TRANSACTION_BLOCKER' END,
                    CASE WHEN r.longest_downstream_lock_wait >= interval '5 seconds'
                         THEN 'LONG_LOCK_WAIT' END,
                    CASE WHEN r.blocking_pid = 0 THEN 'PREPARED_TRANSACTION_BLOCKER' END
                ], NULL), ','),
                COALESCE(pg_slow_setting_text('idle_in_transaction_session_timeout'), 'n/a')
            ) AS supporting_evidence,
            ARRAY[
                format('direct_blocked_sessions=%s', r.direct_blocked_sessions),
                format('transitive_blocked_sessions=%s', r.transitive_blocked_sessions),
                CASE WHEN COALESCE(a.state, r.state, '') LIKE 'idle in transaction%'
                     THEN 'idle_in_transaction_observed' END,
                CASE WHEN COALESCE(
                        CASE WHEN a.xact_start IS NULL THEN NULL ELSE pg_catalog.now() - a.xact_start END,
                        r.xact_age,
                        interval '0'
                     ) >= interval '5 minutes'
                     THEN 'long_running_transaction_observed' END
            ]::text[] AS related_observations,
            ARRAY['DIRECTLY_RELATED', 'SAME_ENTITY']::text[] AS evidence_relationships,
            CASE
                WHEN COALESCE(a.state, r.state, '') LIKE 'idle in transaction%'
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
                WHEN COALESCE(a.state, r.state, '') LIKE 'idle in transaction%' THEN 'IDLE_TRANSACTION_BLOCKING_WORKLOAD'
                WHEN COALESCE(
                        CASE WHEN a.xact_start IS NULL THEN NULL ELSE pg_catalog.now() - a.xact_start END,
                        r.xact_age,
                        interval '0'
                     ) >= interval '5 minutes' THEN 'LONG_RUNNING_TRANSACTION_BLOCKING_WORKLOAD'
                WHEN COALESCE(r.max_depth, 0) >= 2 THEN 'MULTI_LEVEL_BLOCKING_CHAIN'
                ELSE 'ROOT_BLOCKER_OBSERVED'
            END AS finding_kind
        FROM roots AS r
        LEFT JOIN pg_catalog.pg_stat_activity AS a
               ON a.pid = r.blocking_pid AND r.blocking_pid <> 0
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
-- pg_slow_report: single investigation pass (0.8.0)
-- ---------------------------------------------------------------------------

CREATE OR REPLACE FUNCTION pg_slow_report(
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
    v_findings jsonb;
    v_principal bigint;
    v_critical bigint;
    v_high bigint;
    v_medium bigint;
    v_info bigint;
    v_unsupported bigint;
    v_incomplete bigint;
    v_top text;
    v_trunc text;
    v_overall text;
    v_completeness text;
    v_period text;
BEGIN
    v_mode := pg_slow_normalize_investigation_mode(mode);

    WITH findings AS MATERIALIZED (
        SELECT *
        FROM pg_slow_investigate(
            mode, scope, min_priority, result_limit,
            baseline_start, baseline_end, current_start, current_end,
            include_query_text
        )
    ),
    numbered AS (
        SELECT
            row_number() OVER (
                ORDER BY
                    pg_slow_priority_rank(f.investigation_priority),
                    CASE f.observation_status
                        WHEN 'DIRECTLY_OBSERVED' THEN 0
                        WHEN 'SUPPORTED_HYPOTHESIS' THEN 1
                        WHEN 'PARTIAL_EVIDENCE' THEN 2
                        WHEN 'INCOMPARABLE' THEN 3
                        WHEN 'OBSERVATION_INCOMPLETE' THEN 4
                        WHEN 'INSUFFICIENT_EVIDENCE' THEN 5
                        ELSE 6
                    END,
                    COALESCE(f.impact_metric_value, -1) DESC,
                    f.entity_id,
                    f.finding_id
            ) AS ord,
            f.*
        FROM findings AS f
    )
    SELECT
        COALESCE(jsonb_agg(
            jsonb_build_object(
                'id', n.finding_id,
                'category', n.finding_category,
                'priority', n.investigation_priority,
                'status', n.observation_status,
                'title', n.title,
                'entity', jsonb_build_object('type', n.entity_type, 'id', n.entity_id),
                'evidence', n.supporting_evidence,
                'related_observations', to_jsonb(n.related_observations),
                'evidence_relationships', to_jsonb(n.evidence_relationships),
                'possible_explanation', n.possible_explanation,
                'investigation_steps', n.investigation_steps,
                'diagnostic_functions', to_jsonb(n.diagnostic_functions),
                'limitations', n.known_limitations,
                'observed_at', n.observed_at,
                'observation_start', n.observation_start,
                'observation_end', n.observation_end,
                'impact_metric_name', n.impact_metric_name,
                'impact_metric_value', n.impact_metric_value,
                'impact_metric_unit', n.impact_metric_unit
            ) ORDER BY n.ord
        ), '[]'::jsonb),
        count(*)::bigint,
        count(*) FILTER (WHERE n.investigation_priority = 'CRITICAL'),
        count(*) FILTER (WHERE n.investigation_priority = 'HIGH'),
        count(*) FILTER (WHERE n.investigation_priority = 'MEDIUM'),
        count(*) FILTER (WHERE n.investigation_priority = 'INFO'),
        count(*) FILTER (WHERE n.observation_status = 'INCOMPARABLE'),
        count(*) FILTER (WHERE n.observation_status IN (
            'OBSERVATION_INCOMPLETE', 'INSUFFICIENT_EVIDENCE', 'PARTIAL_EVIDENCE'
        )),
        (
            SELECT n2.finding_category
            FROM numbered n2
            WHERE n2.finding_id IS DISTINCT FROM 'NO_SIGNIFICANT_SIGNAL_OBSERVED'
            ORDER BY n2.ord
            LIMIT 1
        ),
        CASE WHEN bool_or(n.truncated) THEN 'TRUNCATED' ELSE 'NOT_TRUNCATED' END
    INTO
        v_findings, v_principal, v_critical, v_high, v_medium, v_info,
        v_unsupported, v_incomplete, v_top, v_trunc
    FROM numbered AS n;

    v_top := COALESCE(v_top, 'NO_SIGNIFICANT_SIGNAL_OBSERVED');
    v_completeness := CASE
        WHEN v_incomplete > 0 OR v_unsupported > 0 THEN 'PARTIAL'
        ELSE 'COMPLETE_FOR_SELECTED_MODE'
    END;
    v_period := CASE
        WHEN baseline_start IS NOT NULL THEN
            format('historical:%s..%s vs %s..%s; live:point-in-time',
                   baseline_start, baseline_end, current_start, current_end)
        ELSE 'live:point-in-time; cumulative:stats-window'
    END;
    v_overall := CASE
        WHEN v_critical > 0 AND v_top IS DISTINCT FROM 'NO_SIGNIFICANT_SIGNAL_OBSERVED'
            THEN 'CRITICAL_SIGNALS_OBSERVED'
        WHEN v_high > 0 AND EXISTS (
            SELECT 1 FROM jsonb_array_elements(v_findings) e
            WHERE e->>'id' IS DISTINCT FROM 'NO_SIGNIFICANT_SIGNAL_OBSERVED'
              AND e->>'priority' = 'HIGH'
        ) THEN 'HIGH_PRIORITY_SIGNALS_OBSERVED'
        WHEN v_medium > 0 AND EXISTS (
            SELECT 1 FROM jsonb_array_elements(v_findings) e
            WHERE e->>'id' IS DISTINCT FROM 'NO_SIGNIFICANT_SIGNAL_OBSERVED'
              AND e->>'priority' = 'MEDIUM'
        ) THEN 'MEDIUM_PRIORITY_SIGNALS_OBSERVED'
        ELSE 'NO_SIGNIFICANT_SIGNAL_OBSERVED'
    END;
    -- Prefer priority counts excluding the empty-signal placeholder
    IF v_principal = 1 AND (v_findings->0->>'id') = 'NO_SIGNIFICANT_SIGNAL_OBSERVED' THEN
        v_overall := 'NO_SIGNIFICANT_SIGNAL_OBSERVED';
    ELSIF v_critical > 0 THEN
        v_overall := 'CRITICAL_SIGNALS_OBSERVED';
    ELSIF v_high > 0 THEN
        v_overall := 'HIGH_PRIORITY_SIGNALS_OBSERVED';
    ELSIF v_medium > 0 THEN
        v_overall := 'MEDIUM_PRIORITY_SIGNALS_OBSERVED';
    ELSE
        v_overall := 'NO_SIGNIFICANT_SIGNAL_OBSERVED';
    END IF;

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
        'observation_window', v_period,
        'completeness', v_completeness,
        'summary', jsonb_build_object(
            'overall_status', v_overall,
            'principal_findings', v_principal,
            'critical_findings', v_critical,
            'high_findings', v_high,
            'medium_findings', v_medium,
            'info_findings', v_info,
            'unsupported_observations', v_unsupported,
            'incomplete_observations', v_incomplete,
            'suppressed_duplicate_findings', 0,
            'top_investigation_category', v_top,
            'truncation_status', v_trunc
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
    'JSONB investigation report from a single investigate pass (schema_version 1.0; 0.8.0)';

REVOKE ALL ON FUNCTION pg_slow_report(text, text, text, integer, text, text, text, text, boolean) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION pg_slow_report(text, text, text, integer, text, text, text, text, boolean) TO PUBLIC;
/* pg_slow 0.9.0 additions — release candidate: security, API stability helpers
 *
 * No new major diagnostics. Hardens snapshot authorization and historical
 * query-text visibility for SECURITY INVOKER APIs. Signatures preserved.
 */

-- ---------------------------------------------------------------------------
-- Visibility / authorization helpers (internal; callable for nesting)
-- ---------------------------------------------------------------------------

CREATE OR REPLACE FUNCTION pg_slow_can_see_statement_query(stmt_userid oid)
RETURNS boolean
LANGUAGE sql
STABLE
PARALLEL SAFE
STRICT
SET search_path FROM CURRENT
AS $$
    SELECT pg_catalog.current_setting('is_superuser', true) = 'on'
        OR pg_catalog.pg_has_role(CURRENT_USER, 'pg_read_all_stats', 'USAGE')
        OR stmt_userid IS NOT DISTINCT FROM (
            SELECT r.oid
            FROM pg_catalog.pg_roles AS r
            WHERE r.rolname = CURRENT_USER
        );
$$;

COMMENT ON FUNCTION pg_slow_can_see_statement_query(oid) IS
    'Internal: whether caller may see statement query text for stmt_userid (mirrors pg_stat_statements visibility)';

REVOKE ALL ON FUNCTION pg_slow_can_see_statement_query(oid) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION pg_slow_can_see_statement_query(oid) TO PUBLIC;

CREATE OR REPLACE FUNCTION pg_slow_visible_query(stmt_userid oid, query text)
RETURNS text
LANGUAGE sql
STABLE
PARALLEL SAFE
SET search_path FROM CURRENT
AS $$
    SELECT CASE
        WHEN pg_slow_can_see_statement_query(stmt_userid) THEN query
        ELSE NULL
    END;
$$;

COMMENT ON FUNCTION pg_slow_visible_query(oid, text) IS
    'Internal: return query text only when caller has native statement-text visibility';

REVOKE ALL ON FUNCTION pg_slow_visible_query(oid, text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION pg_slow_visible_query(oid, text) TO PUBLIC;

CREATE OR REPLACE FUNCTION pg_slow_can_manage_snapshot(created_by name)
RETURNS boolean
LANGUAGE sql
STABLE
PARALLEL SAFE
SET search_path FROM CURRENT
AS $$
    SELECT
        pg_catalog.current_setting('is_superuser', true) = 'on'
        OR created_by IS NOT DISTINCT FROM CURRENT_USER
        OR EXISTS (
            SELECT 1
            FROM pg_catalog.pg_class AS c
            JOIN pg_catalog.pg_roles AS r ON r.oid = c.relowner
            WHERE c.oid = 'pg_slow_snapshot'::regclass
              AND r.rolname = CURRENT_USER
        );
$$;

COMMENT ON FUNCTION pg_slow_can_manage_snapshot(name) IS
    'Internal: snapshot delete/prune authorization (creator, extension table owner, or superuser)';

REVOKE ALL ON FUNCTION pg_slow_can_manage_snapshot(name) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION pg_slow_can_manage_snapshot(name) TO PUBLIC;

-- ---------------------------------------------------------------------------
-- Snapshot delete: ownership / table-owner gate
-- ---------------------------------------------------------------------------

CREATE OR REPLACE FUNCTION pg_slow_delete_snapshot(snapshot_ref text)
RETURNS bigint
LANGUAGE plpgsql
VOLATILE
STRICT
SET search_path FROM CURRENT
AS $$
DECLARE
    v_id bigint;
    v_owner name;
BEGIN
    v_id := pg_slow_resolve_snapshot(snapshot_ref);

    SELECT s.created_by INTO v_owner
    FROM pg_slow_snapshot AS s
    WHERE s.snapshot_id = v_id;

    IF NOT pg_slow_can_manage_snapshot(v_owner) THEN
        RAISE EXCEPTION
            'pg_slow_delete_snapshot: permission denied for snapshot % (created_by=%)',
            v_id, v_owner
            USING ERRCODE = '42501';
    END IF;

    DELETE FROM pg_slow_snapshot AS s WHERE s.snapshot_id = v_id;
    RETURN v_id;
END;
$$;

COMMENT ON FUNCTION pg_slow_delete_snapshot(text) IS
    'Delete a snapshot by name or id; allowed for creator, table owner, or superuser';

REVOKE ALL ON FUNCTION pg_slow_delete_snapshot(text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION pg_slow_delete_snapshot(text) TO PUBLIC;

-- ---------------------------------------------------------------------------
-- Snapshot prune: only eligible snapshots for the caller
-- ---------------------------------------------------------------------------

CREATE OR REPLACE FUNCTION pg_slow_prune_snapshots(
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

    -- Superuser / table owner: prune globally. Others: only own snapshots.
    SELECT coalesce(array_agg(s.snapshot_id ORDER BY s.snapshot_id), ARRAY[]::bigint[])
    INTO v_ids
    FROM (
        SELECT sn.snapshot_id
        FROM pg_slow_snapshot AS sn
        WHERE pg_slow_can_manage_snapshot(sn.created_by)
        ORDER BY sn.snapshot_id DESC
        OFFSET keep_last
    ) AS s;

    IF dry_run THEN
        RETURN QUERY SELECT coalesce(cardinality(v_ids), 0)::bigint, v_ids, true;
        RETURN;
    END IF;

    IF cardinality(v_ids) > 0 THEN
        DELETE FROM pg_slow_snapshot AS sn WHERE sn.snapshot_id = ANY (v_ids);
        GET DIAGNOSTICS v_deleted = ROW_COUNT;
    END IF;

    RETURN QUERY SELECT v_deleted, v_ids, false;
END;
$$;

COMMENT ON FUNCTION pg_slow_prune_snapshots(integer, boolean) IS
    'Delete oldest eligible snapshots beyond keep_last; non-owners only prune their own';

REVOKE ALL ON FUNCTION pg_slow_prune_snapshots(integer, boolean) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION pg_slow_prune_snapshots(integer, boolean) TO PUBLIC;

-- ---------------------------------------------------------------------------
-- Historical query-text redaction in pg_slow_delta (cascades to regressions)
-- ---------------------------------------------------------------------------

CREATE OR REPLACE FUNCTION pg_slow_delta(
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
        pg_slow_visible_query(c.userid, c.query) AS query,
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
    'Compute per-statement counter deltas; query text redacted without native visibility';

REVOKE ALL ON FUNCTION pg_slow_delta(text, text, integer) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION pg_slow_delta(text, text, integer) TO PUBLIC;
/* pg_slow 1.0.1 additions — critical security + correctness hardening
 *
 * FIX-001: RLS on snapshot tables so direct DML cannot bypass ownership /
 *          query-text / counter integrity for other users' snapshots.
 * FIX-002: created_by_oid ownership; name is display-only; role recreate
 *          with the same name does not inherit prior snapshots.
 * FIX-003: dealloc increase ⇒ UNCERTAIN for identities present in both ends.
 * FIX-004: interval_mean_plan_time_ms = delta_plan / delta_plans.
 *
 * Public API signatures preserved. Snapshot rows preserved.
 */

-- ---------------------------------------------------------------------------
-- FIX-002: durable owner identity (OID) + display name
-- ---------------------------------------------------------------------------

ALTER TABLE pg_slow_snapshot
    ADD COLUMN IF NOT EXISTS created_by_oid oid;

UPDATE pg_slow_snapshot AS s
SET created_by_oid = r.oid
FROM pg_catalog.pg_roles AS r
WHERE s.created_by_oid IS NULL
  AND r.rolname = s.created_by;

COMMENT ON COLUMN pg_slow_snapshot.created_by_oid IS
    'Owner role OID at capture time; NULL means unresolved/orphaned after role drop or unrestorable name match. Display name remains created_by.';

-- Prevent forged ownership via direct INSERT/UPDATE
CREATE OR REPLACE FUNCTION pg_slow_snapshot_owner_guard()
RETURNS trigger
LANGUAGE plpgsql
SET search_path FROM CURRENT
AS $$
DECLARE
    v_oid oid;
BEGIN
    SELECT r.oid INTO v_oid
    FROM pg_catalog.pg_roles AS r
    WHERE r.rolname = CURRENT_USER;

    IF TG_OP = 'INSERT' THEN
        NEW.created_by := CURRENT_USER;
        NEW.created_by_oid := v_oid;
        RETURN NEW;
    END IF;

    IF TG_OP = 'UPDATE' THEN
        IF NEW.created_by IS DISTINCT FROM OLD.created_by
           OR NEW.created_by_oid IS DISTINCT FROM OLD.created_by_oid THEN
            RAISE EXCEPTION 'pg_slow: snapshot ownership columns are immutable'
                USING ERRCODE = '42501';
        END IF;
        RETURN NEW;
    END IF;

    RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS pg_slow_snapshot_owner_guard_trg ON pg_slow_snapshot;
CREATE TRIGGER pg_slow_snapshot_owner_guard_trg
    BEFORE INSERT OR UPDATE ON pg_slow_snapshot
    FOR EACH ROW
    EXECUTE FUNCTION pg_slow_snapshot_owner_guard();

-- ---------------------------------------------------------------------------
-- FIX-001: authorization helper (OID-based; SET ROLE via CURRENT_USER)
-- ---------------------------------------------------------------------------

DROP FUNCTION IF EXISTS pg_slow_can_manage_snapshot(name);

CREATE OR REPLACE FUNCTION pg_slow_can_manage_snapshot(created_by_oid oid)
RETURNS boolean
LANGUAGE sql
STABLE
PARALLEL SAFE
SET search_path FROM CURRENT
AS $$
    SELECT
        pg_catalog.current_setting('is_superuser', true) = 'on'
        OR (
            created_by_oid IS NOT NULL
            AND created_by_oid IS NOT DISTINCT FROM (
                SELECT r.oid
                FROM pg_catalog.pg_roles AS r
                WHERE r.rolname = CURRENT_USER
            )
        )
        OR EXISTS (
            SELECT 1
            FROM pg_catalog.pg_class AS c
            JOIN pg_catalog.pg_roles AS r ON r.oid = c.relowner
            WHERE c.oid = 'pg_slow_snapshot'::regclass
              AND r.rolname = CURRENT_USER
        );
$$;

COMMENT ON FUNCTION pg_slow_can_manage_snapshot(oid) IS
    'Internal: snapshot manage authorization by owner OID, table owner, or superuser';

REVOKE ALL ON FUNCTION pg_slow_can_manage_snapshot(oid) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION pg_slow_can_manage_snapshot(oid) TO PUBLIC;

CREATE OR REPLACE FUNCTION pg_slow_current_role_oid()
RETURNS oid
LANGUAGE sql
STABLE
PARALLEL SAFE
SET search_path FROM CURRENT
AS $$
    SELECT r.oid FROM pg_catalog.pg_roles AS r WHERE r.rolname = CURRENT_USER;
$$;

REVOKE ALL ON FUNCTION pg_slow_current_role_oid() FROM PUBLIC;
GRANT EXECUTE ON FUNCTION pg_slow_current_role_oid() TO PUBLIC;

-- ---------------------------------------------------------------------------
-- FIX-001: RLS — direct table access cannot bypass ownership boundaries
-- ---------------------------------------------------------------------------

ALTER TABLE pg_slow_snapshot ENABLE ROW LEVEL SECURITY;
ALTER TABLE pg_slow_snapshot FORCE ROW LEVEL SECURITY;
ALTER TABLE pg_slow_snapshot_stmt ENABLE ROW LEVEL SECURITY;
ALTER TABLE pg_slow_snapshot_stmt FORCE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS pg_slow_snapshot_select ON pg_slow_snapshot;
DROP POLICY IF EXISTS pg_slow_snapshot_insert ON pg_slow_snapshot;
DROP POLICY IF EXISTS pg_slow_snapshot_update ON pg_slow_snapshot;
DROP POLICY IF EXISTS pg_slow_snapshot_delete ON pg_slow_snapshot;
DROP POLICY IF EXISTS pg_slow_snapshot_stmt_all ON pg_slow_snapshot_stmt;

CREATE POLICY pg_slow_snapshot_select ON pg_slow_snapshot
    FOR SELECT
    USING (pg_slow_can_manage_snapshot(created_by_oid));

CREATE POLICY pg_slow_snapshot_insert ON pg_slow_snapshot
    FOR INSERT
    WITH CHECK (
        created_by_oid IS NOT DISTINCT FROM pg_slow_current_role_oid()
        OR pg_catalog.current_setting('is_superuser', true) = 'on'
        OR EXISTS (
            SELECT 1
            FROM pg_catalog.pg_class AS c
            JOIN pg_catalog.pg_roles AS r ON r.oid = c.relowner
            WHERE c.oid = 'pg_slow_snapshot'::regclass
              AND r.rolname = CURRENT_USER
        )
    );

CREATE POLICY pg_slow_snapshot_update ON pg_slow_snapshot
    FOR UPDATE
    USING (pg_slow_can_manage_snapshot(created_by_oid))
    WITH CHECK (pg_slow_can_manage_snapshot(created_by_oid));

CREATE POLICY pg_slow_snapshot_delete ON pg_slow_snapshot
    FOR DELETE
    USING (pg_slow_can_manage_snapshot(created_by_oid));

CREATE POLICY pg_slow_snapshot_stmt_all ON pg_slow_snapshot_stmt
    FOR ALL
    USING (
        EXISTS (
            SELECT 1
            FROM pg_slow_snapshot AS h
            WHERE h.snapshot_id = snapshot_id
              AND pg_slow_can_manage_snapshot(h.created_by_oid)
        )
    )
    WITH CHECK (
        EXISTS (
            SELECT 1
            FROM pg_slow_snapshot AS h
            WHERE h.snapshot_id = snapshot_id
              AND pg_slow_can_manage_snapshot(h.created_by_oid)
        )
    );

-- Hardening: do not grant UPDATE on statement counters to PUBLIC (never did).
-- Intentional privilege guidance change: monitoring roles should not receive
-- UPDATE on pg_slow_snapshot_stmt (counter integrity). Capture only INSERTs stmts.

REVOKE UPDATE ON TABLE pg_slow_snapshot_stmt FROM PUBLIC;

-- ---------------------------------------------------------------------------
-- Delete / prune using OID ownership
-- ---------------------------------------------------------------------------

CREATE OR REPLACE FUNCTION pg_slow_delete_snapshot(snapshot_ref text)
RETURNS bigint
LANGUAGE plpgsql
VOLATILE
STRICT
SET search_path FROM CURRENT
AS $$
DECLARE
    v_id bigint;
    v_owner_oid oid;
BEGIN
    v_id := pg_slow_resolve_snapshot(snapshot_ref);

    SELECT s.created_by_oid INTO v_owner_oid
    FROM pg_slow_snapshot AS s
    WHERE s.snapshot_id = v_id;

    IF NOT pg_slow_can_manage_snapshot(v_owner_oid) THEN
        RAISE EXCEPTION
            'pg_slow_delete_snapshot: permission denied for snapshot %',
            v_id
            USING ERRCODE = '42501';
    END IF;

    DELETE FROM pg_slow_snapshot AS s WHERE s.snapshot_id = v_id;
    RETURN v_id;
END;
$$;

COMMENT ON FUNCTION pg_slow_delete_snapshot(text) IS
    'Delete a snapshot by name or id; allowed for owner OID, table owner, or superuser';

REVOKE ALL ON FUNCTION pg_slow_delete_snapshot(text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION pg_slow_delete_snapshot(text) TO PUBLIC;

CREATE OR REPLACE FUNCTION pg_slow_prune_snapshots(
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
        FROM pg_slow_snapshot AS sn
        WHERE pg_slow_can_manage_snapshot(sn.created_by_oid)
        ORDER BY sn.snapshot_id DESC
        OFFSET keep_last
    ) AS s;

    IF dry_run THEN
        RETURN QUERY SELECT coalesce(cardinality(v_ids), 0)::bigint, v_ids, true;
        RETURN;
    END IF;

    IF cardinality(v_ids) > 0 THEN
        DELETE FROM pg_slow_snapshot AS sn WHERE sn.snapshot_id = ANY (v_ids);
        GET DIAGNOSTICS v_deleted = ROW_COUNT;
    END IF;

    RETURN QUERY SELECT v_deleted, v_ids, false;
END;
$$;

COMMENT ON FUNCTION pg_slow_prune_snapshots(integer, boolean) IS
    'Delete oldest eligible snapshots beyond keep_last; eligibility uses owner OID';

REVOKE ALL ON FUNCTION pg_slow_prune_snapshots(integer, boolean) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION pg_slow_prune_snapshots(integer, boolean) TO PUBLIC;

-- ---------------------------------------------------------------------------
-- Snapshot capture sets created_by_oid
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION pg_slow_snapshot(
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
        created_by,
        created_by_oid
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
        CURRENT_USER,
        (SELECT r.oid FROM pg_catalog.pg_roles AS r WHERE r.rolname = CURRENT_USER)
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
    'Capture a manual workload snapshot; records owner role OID for authorization';
REVOKE ALL ON FUNCTION pg_slow_snapshot(text, text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION pg_slow_snapshot(text, text) TO PUBLIC;

-- ---------------------------------------------------------------------------
-- FIX-003 / FIX-004: delta continuity + planning mean denominator
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION pg_slow_delta(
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
                -- FIX-003: eviction between snapshots can recycle identity with monotonic counters
                WHEN p.in_start AND p.in_end AND f.dealloc_increased THEN 'UNCERTAIN'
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
        pg_slow_visible_query(c.userid, c.query) AS query,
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
        CASE WHEN c.status = 'VALID' AND c.d_plans > 0
             THEN c.d_plan / c.d_plans::double precision END,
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
    'Compute per-statement counter deltas; dealloc continuity + plan mean per plans; query text redacted';

REVOKE ALL ON FUNCTION pg_slow_delta(text, text, integer) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION pg_slow_delta(text, text, integer) TO PUBLIC;
/* pg_slow 1.0.2 additions — P0/P1 security + correctness hardening
 *
 * P0-001: Qualify RLS correlation on pg_slow_snapshot_stmt
 *         (unqualified snapshot_id bound to h.snapshot_id → always true).
 * P0-002: Write-gate + SECURITY DEFINER lifecycle; deny direct mutations.
 * P0-003: Legacy ownership is LEGACY_UNVERIFIED; admin reassignment API.
 * P0-004: Query text remains redacted by APIs; column guidance / no ownership bypass.
 * P1-001: Optional stats_since continuity (feature-detected).
 * P1-002: Capture-boundary metadata consistency flags.
 * P1-003: Non-VALID rows do not expose interval counter deltas.
 * P1-004: relocatable = false (control file).
 *
 * Do not rewrite 1.0.1 artifacts; this is a corrective upgrade.
 */

-- ---------------------------------------------------------------------------
-- Effective actor (honors SET ROLE inside SECURITY DEFINER)
-- ---------------------------------------------------------------------------

CREATE OR REPLACE FUNCTION pg_slow_effective_role_name()
RETURNS name
LANGUAGE sql
STABLE
PARALLEL SAFE
SET search_path FROM CURRENT
AS $$
    SELECT CASE
        WHEN COALESCE(pg_catalog.current_setting('role', true), 'none') <> 'none'
            THEN pg_catalog.current_setting('role', true)::name
        ELSE SESSION_USER
    END;
$$;

COMMENT ON FUNCTION pg_slow_effective_role_name() IS
    'Internal: caller role name honoring SET ROLE even inside SECURITY DEFINER';

REVOKE ALL ON FUNCTION pg_slow_effective_role_name() FROM PUBLIC;
GRANT EXECUTE ON FUNCTION pg_slow_effective_role_name() TO PUBLIC;

CREATE OR REPLACE FUNCTION pg_slow_effective_role_oid()
RETURNS oid
LANGUAGE sql
STABLE
PARALLEL SAFE
SET search_path FROM CURRENT
AS $$
    SELECT r.oid
    FROM pg_catalog.pg_roles AS r
    WHERE r.rolname = pg_slow_effective_role_name();
$$;

REVOKE ALL ON FUNCTION pg_slow_effective_role_oid() FROM PUBLIC;
GRANT EXECUTE ON FUNCTION pg_slow_effective_role_oid() TO PUBLIC;

CREATE OR REPLACE FUNCTION pg_slow_effective_is_superuser()
RETURNS boolean
LANGUAGE sql
STABLE
PARALLEL SAFE
SET search_path FROM CURRENT
AS $$
    SELECT COALESCE(
        (SELECT r.rolsuper
         FROM pg_catalog.pg_roles AS r
         WHERE r.rolname = pg_slow_effective_role_name()),
        false
    );
$$;

REVOKE ALL ON FUNCTION pg_slow_effective_is_superuser() FROM PUBLIC;
GRANT EXECUTE ON FUNCTION pg_slow_effective_is_superuser() TO PUBLIC;

CREATE OR REPLACE FUNCTION pg_slow_is_snapshot_table_owner()
RETURNS boolean
LANGUAGE sql
STABLE
PARALLEL SAFE
SET search_path FROM CURRENT
AS $$
    SELECT EXISTS (
        SELECT 1
        FROM pg_catalog.pg_class AS c
        JOIN pg_catalog.pg_roles AS r ON r.oid = c.relowner
        WHERE c.oid = 'pg_slow_snapshot'::regclass
          AND r.rolname = pg_slow_effective_role_name()
    );
$$;

REVOKE ALL ON FUNCTION pg_slow_is_snapshot_table_owner() FROM PUBLIC;
GRANT EXECUTE ON FUNCTION pg_slow_is_snapshot_table_owner() TO PUBLIC;

-- ---------------------------------------------------------------------------
-- P0-003: ownership_state
-- ---------------------------------------------------------------------------

ALTER TABLE pg_slow_snapshot
    ADD COLUMN IF NOT EXISTS ownership_state text;

ALTER TABLE pg_slow_snapshot
    ADD COLUMN IF NOT EXISTS capture_consistent boolean;

ALTER TABLE pg_slow_snapshot
    ADD COLUMN IF NOT EXISTS capture_notes text;

-- Existing rows (including 1.0.1 name→OID backfills) are not cryptographically verified.
UPDATE pg_slow_snapshot
SET ownership_state = 'LEGACY_UNVERIFIED'
WHERE ownership_state IS NULL
   OR ownership_state NOT IN ('VERIFIED', 'LEGACY_UNVERIFIED');

ALTER TABLE pg_slow_snapshot
    DROP CONSTRAINT IF EXISTS pg_slow_snapshot_ownership_state_check;

ALTER TABLE pg_slow_snapshot
    ADD CONSTRAINT pg_slow_snapshot_ownership_state_check
    CHECK (ownership_state IN ('VERIFIED', 'LEGACY_UNVERIFIED'));

COMMENT ON COLUMN pg_slow_snapshot.ownership_state IS
    'VERIFIED = captured under current OID model; LEGACY_UNVERIFIED = pre-1.0.2 / name-mapped; not auto-claimable';

COMMENT ON COLUMN pg_slow_snapshot.capture_consistent IS
    'false when pg_stat_statements metadata changed during capture; NULL for legacy rows';

-- Optional per-entry stats_since (P1-001)
ALTER TABLE pg_slow_snapshot_stmt
    ADD COLUMN IF NOT EXISTS stats_since timestamptz;

-- ---------------------------------------------------------------------------
-- Write gate (P0-002): only DEFINER lifecycle can open; not forgeable by INVOKER
-- ---------------------------------------------------------------------------

CREATE TABLE IF NOT EXISTS pg_slow_internal_write_gate (
    gate_id integer PRIMARY KEY CHECK (gate_id = 1),
    opened_by name NOT NULL,
    opened_at timestamptz NOT NULL DEFAULT clock_timestamp()
);

REVOKE ALL ON TABLE pg_slow_internal_write_gate FROM PUBLIC;

CREATE OR REPLACE FUNCTION pg_slow_write_gate_open()
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path FROM CURRENT
AS $$
BEGIN
    DELETE FROM pg_slow_internal_write_gate;
    INSERT INTO pg_slow_internal_write_gate (gate_id, opened_by)
    VALUES (1, pg_slow_effective_role_name());
END;
$$;

REVOKE ALL ON FUNCTION pg_slow_write_gate_open() FROM PUBLIC;

CREATE OR REPLACE FUNCTION pg_slow_write_gate_close()
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path FROM CURRENT
AS $$
BEGIN
    DELETE FROM pg_slow_internal_write_gate;
END;
$$;

REVOKE ALL ON FUNCTION pg_slow_write_gate_close() FROM PUBLIC;

CREATE OR REPLACE FUNCTION pg_slow_write_gate_is_open()
RETURNS boolean
LANGUAGE sql
STABLE
PARALLEL SAFE
SECURITY DEFINER
SET search_path FROM CURRENT
AS $$
    SELECT EXISTS (SELECT 1 FROM pg_slow_internal_write_gate WHERE gate_id = 1);
$$;

REVOKE ALL ON FUNCTION pg_slow_write_gate_is_open() FROM PUBLIC;
GRANT EXECUTE ON FUNCTION pg_slow_write_gate_is_open() TO PUBLIC;

CREATE OR REPLACE FUNCTION pg_slow_snapshot_write_guard()
RETURNS trigger
LANGUAGE plpgsql
SET search_path FROM CURRENT
AS $$
BEGIN
    IF pg_slow_write_gate_is_open() THEN
        RETURN CASE WHEN TG_OP = 'DELETE' THEN OLD ELSE NEW END;
    END IF;
    RAISE EXCEPTION
        'pg_slow: direct mutation of snapshot tables is not allowed; use pg_slow snapshot APIs'
        USING ERRCODE = '42501';
END;
$$;

DROP TRIGGER IF EXISTS pg_slow_snapshot_write_guard_trg ON pg_slow_snapshot;
CREATE TRIGGER pg_slow_snapshot_write_guard_trg
    BEFORE INSERT OR UPDATE OR DELETE ON pg_slow_snapshot
    FOR EACH ROW
    EXECUTE FUNCTION pg_slow_snapshot_write_guard();

DROP TRIGGER IF EXISTS pg_slow_snapshot_stmt_write_guard_trg ON pg_slow_snapshot_stmt;
CREATE TRIGGER pg_slow_snapshot_stmt_write_guard_trg
    BEFORE INSERT OR UPDATE OR DELETE ON pg_slow_snapshot_stmt
    FOR EACH ROW
    EXECUTE FUNCTION pg_slow_snapshot_write_guard();

-- Ownership columns immutable except via open write gate (API sets them once)
CREATE OR REPLACE FUNCTION pg_slow_snapshot_owner_guard()
RETURNS trigger
LANGUAGE plpgsql
SET search_path FROM CURRENT
AS $$
DECLARE
    v_oid oid;
    v_name name;
BEGIN
    v_name := pg_slow_effective_role_name();
    SELECT r.oid INTO v_oid
    FROM pg_catalog.pg_roles AS r
    WHERE r.rolname = v_name;

    IF TG_OP = 'INSERT' THEN
        IF NOT pg_slow_write_gate_is_open() THEN
            RAISE EXCEPTION 'pg_slow: direct INSERT into pg_slow_snapshot is not allowed'
                USING ERRCODE = '42501';
        END IF;
        NEW.created_by := v_name;
        NEW.created_by_oid := v_oid;
        IF NEW.ownership_state IS NULL THEN
            NEW.ownership_state := 'VERIFIED';
        END IF;
        RETURN NEW;
    END IF;

    IF TG_OP = 'UPDATE' THEN
        IF NOT pg_slow_write_gate_is_open() THEN
            RAISE EXCEPTION 'pg_slow: direct UPDATE of pg_slow_snapshot is not allowed'
                USING ERRCODE = '42501';
        END IF;
        IF NEW.created_by IS DISTINCT FROM OLD.created_by
           OR NEW.created_by_oid IS DISTINCT FROM OLD.created_by_oid
           OR NEW.ownership_state IS DISTINCT FROM OLD.ownership_state THEN
            -- Allowed only for explicit admin reassignment API (gate open + flag)
            IF pg_catalog.current_setting('pg_slow.reassign', true) IS DISTINCT FROM '1' THEN
                RAISE EXCEPTION 'pg_slow: snapshot ownership columns are immutable'
                    USING ERRCODE = '42501';
            END IF;
        END IF;
        RETURN NEW;
    END IF;

    RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS pg_slow_snapshot_owner_guard_trg ON pg_slow_snapshot;
CREATE TRIGGER pg_slow_snapshot_owner_guard_trg
    BEFORE INSERT OR UPDATE ON pg_slow_snapshot
    FOR EACH ROW
    EXECUTE FUNCTION pg_slow_snapshot_owner_guard();

-- ---------------------------------------------------------------------------
-- Authorization helpers (P0-003: unverified not claimable by OID match alone)
-- ---------------------------------------------------------------------------

CREATE OR REPLACE FUNCTION pg_slow_can_manage_snapshot(created_by_oid oid)
RETURNS boolean
LANGUAGE sql
STABLE
PARALLEL SAFE
SET search_path FROM CURRENT
AS $$
    -- Compatibility only: does not consult ownership_state.
    -- Security-sensitive paths must use pg_slow_can_manage_snapshot_row().
    SELECT
        pg_slow_effective_is_superuser()
        OR pg_slow_is_snapshot_table_owner()
        OR (
            created_by_oid IS NOT NULL
            AND created_by_oid IS NOT DISTINCT FROM pg_slow_effective_role_oid()
        );
$$;

-- Note: oid-only helper ignores LEGACY_UNVERIFIED; prefer row-aware function below.

CREATE OR REPLACE FUNCTION pg_slow_can_manage_snapshot_row(
    created_by_oid oid,
    ownership_state text
)
RETURNS boolean
LANGUAGE sql
STABLE
PARALLEL SAFE
SET search_path FROM CURRENT
AS $$
    SELECT
        pg_slow_effective_is_superuser()
        OR pg_slow_is_snapshot_table_owner()
        OR (
            ownership_state = 'VERIFIED'
            AND created_by_oid IS NOT NULL
            AND created_by_oid IS NOT DISTINCT FROM pg_slow_effective_role_oid()
        );
$$;

COMMENT ON FUNCTION pg_slow_can_manage_snapshot_row(oid, text) IS
    'Internal: row-aware snapshot authorization; LEGACY_UNVERIFIED only for table owner/superuser';

REVOKE ALL ON FUNCTION pg_slow_can_manage_snapshot_row(oid, text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION pg_slow_can_manage_snapshot_row(oid, text) TO PUBLIC;

COMMENT ON FUNCTION pg_slow_can_manage_snapshot(oid) IS
    'Internal: compatibility helper; prefer pg_slow_can_manage_snapshot_row';

REVOKE ALL ON FUNCTION pg_slow_can_manage_snapshot(oid) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION pg_slow_can_manage_snapshot(oid) TO PUBLIC;

-- Query-text visibility must use effective role (SET ROLE / DEFINER-safe)
CREATE OR REPLACE FUNCTION pg_slow_can_see_statement_query(stmt_userid oid)
RETURNS boolean
LANGUAGE sql
STABLE
PARALLEL SAFE
STRICT
SET search_path FROM CURRENT
AS $$
    SELECT pg_slow_effective_is_superuser()
        OR pg_catalog.pg_has_role(pg_slow_effective_role_name(), 'pg_read_all_stats', 'USAGE')
        OR stmt_userid IS NOT DISTINCT FROM pg_slow_effective_role_oid();
$$;

CREATE OR REPLACE FUNCTION pg_slow_current_role_oid()
RETURNS oid
LANGUAGE sql
STABLE
PARALLEL SAFE
SET search_path FROM CURRENT
AS $$
    SELECT pg_slow_effective_role_oid();
$$;

-- ---------------------------------------------------------------------------
-- P0-001: RLS policies with explicit outer qualification
-- ---------------------------------------------------------------------------

ALTER TABLE pg_slow_snapshot ENABLE ROW LEVEL SECURITY;
ALTER TABLE pg_slow_snapshot FORCE ROW LEVEL SECURITY;
ALTER TABLE pg_slow_snapshot_stmt ENABLE ROW LEVEL SECURITY;
ALTER TABLE pg_slow_snapshot_stmt FORCE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS pg_slow_snapshot_select ON pg_slow_snapshot;
DROP POLICY IF EXISTS pg_slow_snapshot_insert ON pg_slow_snapshot;
DROP POLICY IF EXISTS pg_slow_snapshot_update ON pg_slow_snapshot;
DROP POLICY IF EXISTS pg_slow_snapshot_delete ON pg_slow_snapshot;
DROP POLICY IF EXISTS pg_slow_snapshot_stmt_all ON pg_slow_snapshot_stmt;
DROP POLICY IF EXISTS pg_slow_snapshot_stmt_select ON pg_slow_snapshot_stmt;
DROP POLICY IF EXISTS pg_slow_snapshot_stmt_insert ON pg_slow_snapshot_stmt;
DROP POLICY IF EXISTS pg_slow_snapshot_stmt_update ON pg_slow_snapshot_stmt;
DROP POLICY IF EXISTS pg_slow_snapshot_stmt_delete ON pg_slow_snapshot_stmt;

CREATE POLICY pg_slow_snapshot_select ON pg_slow_snapshot
    FOR SELECT
    USING (pg_slow_can_manage_snapshot_row(created_by_oid, ownership_state));

CREATE POLICY pg_slow_snapshot_insert ON pg_slow_snapshot
    FOR INSERT
    WITH CHECK (
        pg_slow_write_gate_is_open()
        AND (
            pg_slow_effective_is_superuser()
            OR pg_slow_is_snapshot_table_owner()
            OR created_by_oid IS NOT DISTINCT FROM pg_slow_effective_role_oid()
        )
    );

CREATE POLICY pg_slow_snapshot_update ON pg_slow_snapshot
    FOR UPDATE
    USING (
        pg_slow_write_gate_is_open()
        AND pg_slow_can_manage_snapshot_row(created_by_oid, ownership_state)
    )
    WITH CHECK (
        pg_slow_write_gate_is_open()
        AND pg_slow_can_manage_snapshot_row(created_by_oid, ownership_state)
    );

CREATE POLICY pg_slow_snapshot_delete ON pg_slow_snapshot
    FOR DELETE
    USING (
        pg_slow_write_gate_is_open()
        AND pg_slow_can_manage_snapshot_row(created_by_oid, ownership_state)
    );

-- CRITICAL FIX: qualify outer stmt.snapshot_id (not h.snapshot_id = h.snapshot_id)
CREATE POLICY pg_slow_snapshot_stmt_select ON pg_slow_snapshot_stmt
    FOR SELECT
    USING (
        EXISTS (
            SELECT 1
            FROM pg_slow_snapshot AS h
            WHERE h.snapshot_id = pg_slow_snapshot_stmt.snapshot_id
              AND pg_slow_can_manage_snapshot_row(h.created_by_oid, h.ownership_state)
        )
    );

CREATE POLICY pg_slow_snapshot_stmt_insert ON pg_slow_snapshot_stmt
    FOR INSERT
    WITH CHECK (
        pg_slow_write_gate_is_open()
        AND EXISTS (
            SELECT 1
            FROM pg_slow_snapshot AS h
            WHERE h.snapshot_id = pg_slow_snapshot_stmt.snapshot_id
              AND pg_slow_can_manage_snapshot_row(h.created_by_oid, h.ownership_state)
        )
    );

-- No UPDATE policy ⇒ denied under FORCE RLS (counter immutability)
-- DELETE only with write gate (API cascade / prune)
CREATE POLICY pg_slow_snapshot_stmt_delete ON pg_slow_snapshot_stmt
    FOR DELETE
    USING (
        pg_slow_write_gate_is_open()
        AND EXISTS (
            SELECT 1
            FROM pg_slow_snapshot AS h
            WHERE h.snapshot_id = pg_slow_snapshot_stmt.snapshot_id
              AND pg_slow_can_manage_snapshot_row(h.created_by_oid, h.ownership_state)
        )
    );

-- ---------------------------------------------------------------------------
-- P0-003: admin reassignment
-- ---------------------------------------------------------------------------

CREATE OR REPLACE FUNCTION pg_slow_reassign_snapshot_owner(
    snapshot_ref text,
    new_owner name
)
RETURNS bigint
LANGUAGE plpgsql
VOLATILE
STRICT
SECURITY DEFINER
SET search_path FROM CURRENT
AS $$
DECLARE
    v_id bigint;
    v_oid oid;
BEGIN
    IF NOT (pg_slow_effective_is_superuser() OR pg_slow_is_snapshot_table_owner()) THEN
        RAISE EXCEPTION 'pg_slow_reassign_snapshot_owner: permission denied'
            USING ERRCODE = '42501';
    END IF;

    v_id := pg_slow_resolve_snapshot(snapshot_ref);

    SELECT r.oid INTO v_oid
    FROM pg_catalog.pg_roles AS r
    WHERE r.rolname = new_owner;

    IF v_oid IS NULL THEN
        RAISE EXCEPTION 'pg_slow_reassign_snapshot_owner: role "%" does not exist', new_owner;
    END IF;

    PERFORM set_config('pg_slow.reassign', '1', true);
    PERFORM pg_slow_write_gate_open();
    BEGIN
        UPDATE pg_slow_snapshot AS s
        SET created_by = new_owner,
            created_by_oid = v_oid,
            ownership_state = 'VERIFIED'
        WHERE s.snapshot_id = v_id;
        PERFORM pg_slow_write_gate_close();
        PERFORM set_config('pg_slow.reassign', '0', true);
    EXCEPTION
        WHEN OTHERS THEN
            PERFORM pg_slow_write_gate_close();
            PERFORM set_config('pg_slow.reassign', '0', true);
            RAISE;
    END;

    RETURN v_id;
END;
$$;

COMMENT ON FUNCTION pg_slow_reassign_snapshot_owner(text, name) IS
    'Table owner/superuser: explicitly assign VERIFIED ownership after legacy/orphan review';

REVOKE ALL ON FUNCTION pg_slow_reassign_snapshot_owner(text, name) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION pg_slow_reassign_snapshot_owner(text, name) TO PUBLIC;

-- ---------------------------------------------------------------------------
-- Lifecycle APIs (SECURITY DEFINER + write gate + effective-role authz)
-- ---------------------------------------------------------------------------

CREATE OR REPLACE FUNCTION pg_slow_snapshot(
    snapshot_name text DEFAULT NULL,
    scope text DEFAULT 'current_database'
)
RETURNS bigint
LANGUAGE plpgsql
VOLATILE
SECURITY DEFINER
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
    v_stats_reset_after timestamptz;
    v_dealloc_after bigint;
    v_id bigint;
    v_count bigint;
    v_consistent boolean := true;
    v_notes text := NULL;
    v_has_stats_since boolean;
    v_actor oid;
BEGIN
    v_actor := pg_slow_effective_role_oid();
    IF v_actor IS NULL THEN
        RAISE EXCEPTION 'pg_slow_snapshot: cannot resolve effective role';
    END IF;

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

    v_has_stats_since := EXISTS (
        SELECT 1
        FROM pg_catalog.pg_attribute AS a
        WHERE a.attrelid = 'pg_stat_statements'::regclass
          AND a.attname = 'stats_since'
          AND NOT a.attisdropped
    );

    v_start := clock_timestamp();

    SELECT i.stats_reset, i.dealloc
    INTO v_stats_reset, v_dealloc
    FROM pg_stat_statements_info AS i;

    PERFORM pg_slow_write_gate_open();
    BEGIN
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
            created_by,
            created_by_oid,
            ownership_state,
            capture_consistent,
            capture_notes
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
            pg_slow_effective_role_name(),
            v_actor,
            'VERIFIED',
            true,
            NULL
        )
        RETURNING snapshot_id INTO v_id;

        IF v_has_stats_since THEN
            EXECUTE format($q$
                INSERT INTO pg_slow_snapshot_stmt (
                    snapshot_id, dbid, userid, queryid, toplevel, query,
                    calls, total_exec_time, total_plan_time, plans, rows,
                    shared_blks_hit, shared_blks_read, shared_blks_dirtied, shared_blks_written,
                    temp_blks_read, temp_blks_written, wal_records, wal_bytes,
                    stats_since
                )
                SELECT
                    $1, s.dbid, s.userid, s.queryid, s.toplevel, s.query,
                    s.calls, s.total_exec_time, s.total_plan_time, s.plans, s.rows,
                    s.shared_blks_hit, s.shared_blks_read, s.shared_blks_dirtied, s.shared_blks_written,
                    s.temp_blks_read, s.temp_blks_written, s.wal_records, s.wal_bytes,
                    s.stats_since
                FROM pg_stat_statements AS s
                WHERE s.queryid IS NOT NULL
                  AND ($2 = 'all_databases' OR s.dbid = $3)
            $q$)
            USING v_id, v_scope, v_dbid;
        ELSE
            INSERT INTO pg_slow_snapshot_stmt (
                snapshot_id, dbid, userid, queryid, toplevel, query,
                calls, total_exec_time, total_plan_time, plans, rows,
                shared_blks_hit, shared_blks_read, shared_blks_dirtied, shared_blks_written,
                temp_blks_read, temp_blks_written, wal_records, wal_bytes
            )
            SELECT
                v_id, s.dbid, s.userid, s.queryid, s.toplevel, s.query,
                s.calls, s.total_exec_time, s.total_plan_time, s.plans, s.rows,
                s.shared_blks_hit, s.shared_blks_read, s.shared_blks_dirtied, s.shared_blks_written,
                s.temp_blks_read, s.temp_blks_written, s.wal_records, s.wal_bytes
            FROM pg_stat_statements AS s
            WHERE s.queryid IS NOT NULL
              AND (v_scope = 'all_databases' OR s.dbid = v_dbid);
        END IF;

        GET DIAGNOSTICS v_count = ROW_COUNT;
        v_end := clock_timestamp();

        SELECT i.stats_reset, i.dealloc
        INTO v_stats_reset_after, v_dealloc_after
        FROM pg_stat_statements_info AS i;

        IF v_stats_reset_after IS DISTINCT FROM v_stats_reset
           OR COALESCE(v_dealloc_after, 0) IS DISTINCT FROM COALESCE(v_dealloc, 0) THEN
            v_consistent := false;
            v_notes := format(
                'metadata changed during capture (reset %s→%s, dealloc %s→%s)',
                v_stats_reset, v_stats_reset_after, v_dealloc, v_dealloc_after
            );
            v_stats_reset := v_stats_reset_after;
            v_dealloc := v_dealloc_after;
        END IF;

        UPDATE pg_slow_snapshot
        SET captured_at_end = v_end,
            entry_count = v_count,
            stats_reset = v_stats_reset,
            dealloc = v_dealloc,
            capture_consistent = v_consistent,
            capture_notes = v_notes
        WHERE snapshot_id = v_id;

        PERFORM pg_slow_write_gate_close();
    EXCEPTION
        WHEN OTHERS THEN
            PERFORM pg_slow_write_gate_close();
            RAISE;
    END;

    RETURN v_id;
END;
$$;

COMMENT ON FUNCTION pg_slow_snapshot(text, text) IS
    'Capture workload snapshot (DEFINER+write-gate); VERIFIED ownership for effective role';

REVOKE ALL ON FUNCTION pg_slow_snapshot(text, text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION pg_slow_snapshot(text, text) TO PUBLIC;

CREATE OR REPLACE FUNCTION pg_slow_delete_snapshot(snapshot_ref text)
RETURNS bigint
LANGUAGE plpgsql
VOLATILE
STRICT
SECURITY DEFINER
SET search_path FROM CURRENT
AS $$
DECLARE
    v_id bigint;
    v_owner_oid oid;
    v_state text;
BEGIN
    v_id := pg_slow_resolve_snapshot(snapshot_ref);

    SELECT s.created_by_oid, s.ownership_state
    INTO v_owner_oid, v_state
    FROM pg_slow_snapshot AS s
    WHERE s.snapshot_id = v_id;

    IF NOT pg_slow_can_manage_snapshot_row(v_owner_oid, v_state) THEN
        RAISE EXCEPTION
            'pg_slow_delete_snapshot: permission denied for snapshot %',
            v_id
            USING ERRCODE = '42501';
    END IF;

    PERFORM pg_slow_write_gate_open();
    BEGIN
        DELETE FROM pg_slow_snapshot AS s WHERE s.snapshot_id = v_id;
        PERFORM pg_slow_write_gate_close();
    EXCEPTION
        WHEN OTHERS THEN
            PERFORM pg_slow_write_gate_close();
            RAISE;
    END;

    RETURN v_id;
END;
$$;

COMMENT ON FUNCTION pg_slow_delete_snapshot(text) IS
    'Delete snapshot by name/id; VERIFIED owner, table owner, or superuser';

REVOKE ALL ON FUNCTION pg_slow_delete_snapshot(text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION pg_slow_delete_snapshot(text) TO PUBLIC;

CREATE OR REPLACE FUNCTION pg_slow_prune_snapshots(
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
SECURITY DEFINER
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
        FROM pg_slow_snapshot AS sn
        WHERE pg_slow_can_manage_snapshot_row(sn.created_by_oid, sn.ownership_state)
        ORDER BY sn.snapshot_id DESC
        OFFSET keep_last
    ) AS s;

    IF dry_run THEN
        RETURN QUERY SELECT coalesce(cardinality(v_ids), 0)::bigint, v_ids, true;
        RETURN;
    END IF;

    IF cardinality(v_ids) > 0 THEN
        PERFORM pg_slow_write_gate_open();
        BEGIN
            DELETE FROM pg_slow_snapshot AS sn WHERE sn.snapshot_id = ANY (v_ids);
            GET DIAGNOSTICS v_deleted = ROW_COUNT;
            PERFORM pg_slow_write_gate_close();
        EXCEPTION
            WHEN OTHERS THEN
                PERFORM pg_slow_write_gate_close();
                RAISE;
        END;
    END IF;

    RETURN QUERY SELECT v_deleted, v_ids, false;
END;
$$;

COMMENT ON FUNCTION pg_slow_prune_snapshots(integer, boolean) IS
    'Prune oldest manageable snapshots; DEFINER+write-gate';

REVOKE ALL ON FUNCTION pg_slow_prune_snapshots(integer, boolean) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION pg_slow_prune_snapshots(integer, boolean) TO PUBLIC;

-- ---------------------------------------------------------------------------
-- P1-001 / P1-002 / P1-003: delta continuity + null invalid intervals
-- ---------------------------------------------------------------------------

CREATE OR REPLACE FUNCTION pg_slow_delta(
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
    v_capture_uncertain boolean := false;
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
    IF v_start.capture_consistent IS FALSE OR v_end.capture_consistent IS FALSE THEN
        v_capture_uncertain := true;
    END IF;

    RETURN QUERY
    WITH
    flags AS (
        SELECT
            v_global_reset AS global_reset,
            v_dealloc_increased AS dealloc_increased,
            v_capture_uncertain AS capture_uncertain,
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
            e.wal_bytes AS e_wb,
            s.stats_since AS s_stats_since,
            e.stats_since AS e_stats_since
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
                WHEN f.capture_uncertain AND p.in_start AND p.in_end THEN 'UNCERTAIN'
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
                -- P1-001: stats_since regression ⇒ entry-level reset
                WHEN p.in_start AND p.in_end
                     AND p.s_stats_since IS NOT NULL
                     AND p.e_stats_since IS NOT NULL
                     AND p.e_stats_since > p.s_stats_since
                    THEN 'COUNTER_RESET'
                -- Both ends lack stats_since after dealloc ⇒ already UNCERTAIN above
                -- stats_since present on one side only ⇒ uncertain continuity
                WHEN p.in_start AND p.in_end
                     AND (p.s_stats_since IS NULL) IS DISTINCT FROM (p.e_stats_since IS NULL)
                    THEN 'UNCERTAIN'
                WHEN p.in_start AND p.in_end AND f.dealloc_increased THEN 'UNCERTAIN'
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
        pg_slow_visible_query(c.userid, c.query) AS query,
        c.status,
        -- P1-003: only VALID rows expose interval counter differences
        CASE WHEN c.status = 'VALID' THEN c.d_calls END,
        CASE WHEN c.status = 'VALID' THEN c.d_exec END,
        CASE WHEN c.status = 'VALID' THEN c.d_plan END,
        CASE WHEN c.status = 'VALID' THEN c.d_plans END,
        CASE WHEN c.status = 'VALID' THEN c.d_rows END,
        CASE WHEN c.status = 'VALID' THEN c.d_hit END,
        CASE WHEN c.status = 'VALID' THEN c.d_read END,
        CASE WHEN c.status = 'VALID' THEN c.d_dirt END,
        CASE WHEN c.status = 'VALID' THEN c.d_wrt END,
        CASE WHEN c.status = 'VALID' THEN c.d_tr END,
        CASE WHEN c.status = 'VALID' THEN c.d_tw END,
        CASE WHEN c.status = 'VALID' THEN c.d_wr END,
        CASE WHEN c.status = 'VALID' THEN c.d_wb END,
        CASE WHEN c.status = 'VALID' AND c.d_calls > 0
             THEN c.d_exec / c.d_calls::double precision END,
        CASE WHEN c.status = 'VALID' AND c.d_plans > 0
             THEN c.d_plan / c.d_plans::double precision END,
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
        CASE WHEN c.status = 'VALID' THEN c.d_exec END DESC NULLS LAST,
        c.queryid,
        c.dbid,
        c.userid,
        c.toplevel
    LIMIT v_limit;
END;
$$;

COMMENT ON FUNCTION pg_slow_delta(text, text, integer) IS
    'Per-statement deltas; VALID-only interval metrics; stats_since + dealloc continuity; redacted query';

REVOKE ALL ON FUNCTION pg_slow_delta(text, text, integer) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION pg_slow_delta(text, text, integer) TO PUBLIC;

-- Intentional privilege migration note (operators must revoke legacy grants):
--   REVOKE INSERT, UPDATE, DELETE ON pg_slow_snapshot, pg_slow_snapshot_stmt FROM monitor_role;
--   Prefer EXECUTE-only on snapshot APIs. Optional SELECT on non-query columns only.
REVOKE INSERT, UPDATE, DELETE ON TABLE pg_slow_snapshot FROM PUBLIC;
REVOKE INSERT, UPDATE, DELETE ON TABLE pg_slow_snapshot_stmt FROM PUBLIC;
REVOKE UPDATE ON TABLE pg_slow_snapshot_stmt FROM PUBLIC;
/* pg_slow 1.0.3 — security boundary simplification + snapshot correctness
 *
 * P0-001: Redact query text at capture using effective-caller visibility
 *         (DEFINER must not persist privileged pg_stat_statements text).
 * P0-002: Document EXECUTE-only snapshot writers; revoke residual table DML/TRUNCATE.
 * P0-003: DEFINER search_path = pg_catalog, <extschema>, pg_temp (pg_temp last).
 * P0-004: ACL sweep + TRUNCATE revoke; remove forgeable mutation paths.
 * P1-001: Remove persistent write-gate; DEFINER + revoked DML is the boundary.
 * P1-002: Interval uses start→start observation timestamps.
 * P1-003: Equal stats_since may keep VALID despite unrelated dealloc growth.
 * P1-004: capture_consistent IS DISTINCT FROM TRUE ⇒ uncertain.
 * P1-005: Store cluster system_identifier; refuse cross-cluster confident compare.
 *
 * Does not rewrite 1.0.2 artifacts.
 */

-- ---------------------------------------------------------------------------
-- Provenance + ACL hardening
-- ---------------------------------------------------------------------------

ALTER TABLE pg_slow_snapshot
    ADD COLUMN IF NOT EXISTS cluster_system_identifier bigint;

COMMENT ON COLUMN pg_slow_snapshot.cluster_system_identifier IS
    'pg_control_system().system_identifier at capture; NULL for legacy rows';

-- Revoke TRUNCATE / residual DML from PUBLIC and every non-owner ACL grantee
REVOKE ALL ON TABLE pg_slow_snapshot FROM PUBLIC;
REVOKE ALL ON TABLE pg_slow_snapshot_stmt FROM PUBLIC;
REVOKE ALL ON TABLE pg_slow_internal_write_gate FROM PUBLIC;

DO $$
DECLARE
    r record;
    v_owner oid;
BEGIN
    SELECT c.relowner INTO v_owner
    FROM pg_catalog.pg_class AS c
    WHERE c.oid = 'pg_slow_snapshot'::regclass;

    FOR r IN
        SELECT DISTINCT
            (aclexplode(c.relacl)).grantee AS grantee
        FROM pg_catalog.pg_class AS c
        WHERE c.oid IN ('pg_slow_snapshot'::regclass, 'pg_slow_snapshot_stmt'::regclass)
          AND c.relacl IS NOT NULL
    LOOP
        IF r.grantee = 0 OR r.grantee = v_owner THEN
            CONTINUE; -- PUBLIC already revoked; skip owner
        END IF;
        EXECUTE format(
            'REVOKE INSERT, UPDATE, DELETE, TRUNCATE, REFERENCES, TRIGGER ON TABLE pg_slow_snapshot, pg_slow_snapshot_stmt FROM %s',
            r.grantee::regrole
        );
    END LOOP;
END;
$$;

-- ---------------------------------------------------------------------------
-- P1-001: remove write-gate security object (drop dependent policies first)
-- ---------------------------------------------------------------------------

DROP POLICY IF EXISTS pg_slow_snapshot_insert ON pg_slow_snapshot;
DROP POLICY IF EXISTS pg_slow_snapshot_update ON pg_slow_snapshot;
DROP POLICY IF EXISTS pg_slow_snapshot_delete ON pg_slow_snapshot;
DROP POLICY IF EXISTS pg_slow_snapshot_stmt_insert ON pg_slow_snapshot_stmt;
DROP POLICY IF EXISTS pg_slow_snapshot_stmt_delete ON pg_slow_snapshot_stmt;
DROP POLICY IF EXISTS pg_slow_snapshot_stmt_update ON pg_slow_snapshot_stmt;
DROP POLICY IF EXISTS pg_slow_snapshot_stmt_all ON pg_slow_snapshot_stmt;

DROP TRIGGER IF EXISTS pg_slow_snapshot_write_guard_trg ON pg_slow_snapshot;
DROP TRIGGER IF EXISTS pg_slow_snapshot_stmt_write_guard_trg ON pg_slow_snapshot_stmt;
DROP FUNCTION IF EXISTS pg_slow_snapshot_write_guard();
DROP FUNCTION IF EXISTS pg_slow_write_gate_open();
DROP FUNCTION IF EXISTS pg_slow_write_gate_close();
DROP FUNCTION IF EXISTS pg_slow_write_gate_is_open();
DROP TABLE IF EXISTS pg_slow_internal_write_gate;

-- Replace write-gate table with CURRENT_USER ownership check:
-- DEFINER lifecycle runs as table owner ⇒ allowed; legacy INVOKER grants cannot mutate.
CREATE OR REPLACE FUNCTION pg_slow_require_owner_write()
RETURNS trigger
LANGUAGE plpgsql
SET search_path FROM CURRENT
AS $$
BEGIN
    IF pg_catalog.current_setting('is_superuser', true) = 'on' THEN
        RETURN CASE WHEN TG_OP = 'DELETE' THEN OLD ELSE NEW END;
    END IF;
    IF EXISTS (
        SELECT 1
        FROM pg_catalog.pg_class AS c
        JOIN pg_catalog.pg_roles AS r ON r.oid = c.relowner
        WHERE c.oid = TG_RELID
          AND r.rolname = CURRENT_USER
    ) THEN
        RETURN CASE WHEN TG_OP = 'DELETE' THEN OLD ELSE NEW END;
    END IF;
    RAISE EXCEPTION
        'pg_slow: direct mutation of snapshot tables is not allowed; use pg_slow snapshot APIs'
        USING ERRCODE = '42501';
END;
$$;

CREATE TRIGGER pg_slow_snapshot_owner_write_trg
    BEFORE INSERT OR UPDATE OR DELETE ON pg_slow_snapshot
    FOR EACH ROW
    EXECUTE FUNCTION pg_slow_require_owner_write();

CREATE TRIGGER pg_slow_snapshot_stmt_owner_write_trg
    BEFORE INSERT OR UPDATE OR DELETE ON pg_slow_snapshot_stmt
    FOR EACH ROW
    EXECUTE FUNCTION pg_slow_require_owner_write();

-- Ownership guard without write-gate: only admin may change ownership columns
CREATE OR REPLACE FUNCTION pg_slow_snapshot_owner_guard()
RETURNS trigger
LANGUAGE plpgsql
SET search_path FROM CURRENT
AS $$
DECLARE
    v_oid oid;
    v_name name;
BEGIN
    v_name := pg_slow_effective_role_name();
    SELECT r.oid INTO v_oid
    FROM pg_catalog.pg_roles AS r
    WHERE r.rolname = v_name;

    IF TG_OP = 'INSERT' THEN
        NEW.created_by := v_name;
        NEW.created_by_oid := v_oid;
        IF NEW.ownership_state IS NULL THEN
            NEW.ownership_state := 'VERIFIED';
        END IF;
        IF NEW.cluster_system_identifier IS NULL THEN
            NEW.cluster_system_identifier := (
                SELECT s.system_identifier FROM pg_catalog.pg_control_system() AS s
            );
        END IF;
        RETURN NEW;
    END IF;

    IF TG_OP = 'UPDATE' THEN
        IF NEW.created_by IS DISTINCT FROM OLD.created_by
           OR NEW.created_by_oid IS DISTINCT FROM OLD.created_by_oid
           OR NEW.ownership_state IS DISTINCT FROM OLD.ownership_state THEN
            IF NOT (pg_slow_effective_is_superuser() OR pg_slow_is_snapshot_table_owner()) THEN
                RAISE EXCEPTION 'pg_slow: snapshot ownership columns are immutable'
                    USING ERRCODE = '42501';
            END IF;
        END IF;
        -- cluster id immutable for non-admins once set
        IF NEW.cluster_system_identifier IS DISTINCT FROM OLD.cluster_system_identifier
           AND NOT (pg_slow_effective_is_superuser() OR pg_slow_is_snapshot_table_owner()) THEN
            RAISE EXCEPTION 'pg_slow: cluster_system_identifier is immutable'
                USING ERRCODE = '42501';
        END IF;
        RETURN NEW;
    END IF;

    RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS pg_slow_snapshot_owner_guard_trg ON pg_slow_snapshot;
CREATE TRIGGER pg_slow_snapshot_owner_guard_trg
    BEFORE INSERT OR UPDATE ON pg_slow_snapshot
    FOR EACH ROW
    EXECUTE FUNCTION pg_slow_snapshot_owner_guard();

-- Deny UPDATE on statement rows for everyone under FORCE RLS.
CREATE POLICY pg_slow_snapshot_stmt_update ON pg_slow_snapshot_stmt
    FOR UPDATE
    USING (false)
    WITH CHECK (false);

-- INSERT/DELETE policies no longer require write-gate
CREATE POLICY pg_slow_snapshot_insert ON pg_slow_snapshot
    FOR INSERT
    WITH CHECK (
        pg_slow_effective_is_superuser()
        OR pg_slow_is_snapshot_table_owner()
        OR created_by_oid IS NOT DISTINCT FROM pg_slow_effective_role_oid()
    );

CREATE POLICY pg_slow_snapshot_update ON pg_slow_snapshot
    FOR UPDATE
    USING (pg_slow_can_manage_snapshot_row(created_by_oid, ownership_state))
    WITH CHECK (pg_slow_can_manage_snapshot_row(created_by_oid, ownership_state));

CREATE POLICY pg_slow_snapshot_delete ON pg_slow_snapshot
    FOR DELETE
    USING (pg_slow_can_manage_snapshot_row(created_by_oid, ownership_state));

CREATE POLICY pg_slow_snapshot_stmt_insert ON pg_slow_snapshot_stmt
    FOR INSERT
    WITH CHECK (
        EXISTS (
            SELECT 1
            FROM pg_slow_snapshot AS h
            WHERE h.snapshot_id = pg_slow_snapshot_stmt.snapshot_id
              AND pg_slow_can_manage_snapshot_row(h.created_by_oid, h.ownership_state)
        )
    );

CREATE POLICY pg_slow_snapshot_stmt_delete ON pg_slow_snapshot_stmt
    FOR DELETE
    USING (
        EXISTS (
            SELECT 1
            FROM pg_slow_snapshot AS h
            WHERE h.snapshot_id = pg_slow_snapshot_stmt.snapshot_id
              AND pg_slow_can_manage_snapshot_row(h.created_by_oid, h.ownership_state)
        )
    );

-- ---------------------------------------------------------------------------
-- Admin reassign (no write-gate / GUC)
-- ---------------------------------------------------------------------------

CREATE OR REPLACE FUNCTION pg_slow_reassign_snapshot_owner(
    snapshot_ref text,
    new_owner name
)
RETURNS bigint
LANGUAGE plpgsql
VOLATILE
STRICT
SECURITY DEFINER
SET search_path FROM CURRENT
AS $$
DECLARE
    v_id bigint;
    v_oid oid;
BEGIN
    IF NOT (pg_slow_effective_is_superuser() OR pg_slow_is_snapshot_table_owner()) THEN
        RAISE EXCEPTION 'pg_slow_reassign_snapshot_owner: permission denied'
            USING ERRCODE = '42501';
    END IF;

    v_id := pg_slow_resolve_snapshot(snapshot_ref);

    SELECT r.oid INTO v_oid
    FROM pg_catalog.pg_roles AS r
    WHERE r.rolname = new_owner;

    IF v_oid IS NULL THEN
        RAISE EXCEPTION 'pg_slow_reassign_snapshot_owner: role "%" does not exist', new_owner;
    END IF;

    UPDATE pg_slow_snapshot AS s
    SET created_by = new_owner,
        created_by_oid = v_oid,
        ownership_state = 'VERIFIED'
    WHERE s.snapshot_id = v_id;

    RETURN v_id;
END;
$$;

REVOKE ALL ON FUNCTION pg_slow_reassign_snapshot_owner(text, name) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION pg_slow_reassign_snapshot_owner(text, name) TO PUBLIC;

-- ---------------------------------------------------------------------------
-- P0-001 / P0-003: capture with redaction + no write-gate
-- ---------------------------------------------------------------------------

CREATE OR REPLACE FUNCTION pg_slow_snapshot(
    snapshot_name text DEFAULT NULL,
    scope text DEFAULT 'current_database'
)
RETURNS bigint
LANGUAGE plpgsql
VOLATILE
SECURITY DEFINER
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
    v_stats_reset_after timestamptz;
    v_dealloc_after bigint;
    v_id bigint;
    v_count bigint;
    v_consistent boolean := true;
    v_notes text := NULL;
    v_has_stats_since boolean;
    v_actor oid;
    v_sysid bigint;
BEGIN
    v_actor := pg_slow_effective_role_oid();
    IF v_actor IS NULL THEN
        RAISE EXCEPTION 'pg_slow_snapshot: cannot resolve effective role';
    END IF;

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
            SELECT 1 FROM pg_slow_snapshot AS s WHERE s.snapshot_name = v_name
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

    SELECT s.system_identifier INTO v_sysid
    FROM pg_catalog.pg_control_system() AS s;

    v_has_stats_since := EXISTS (
        SELECT 1
        FROM pg_catalog.pg_attribute AS a
        WHERE a.attrelid = 'pg_stat_statements'::regclass
          AND a.attname = 'stats_since'
          AND NOT a.attisdropped
    );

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
        created_by,
        created_by_oid,
        ownership_state,
        capture_consistent,
        capture_notes,
        cluster_system_identifier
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
        pg_slow_effective_role_name(),
        v_actor,
        'VERIFIED',
        true,
        NULL,
        v_sysid
    )
    RETURNING snapshot_id INTO v_id;

    -- P0-001: persist only query text visible to the effective caller
    IF v_has_stats_since THEN
        EXECUTE format($q$
            INSERT INTO pg_slow_snapshot_stmt (
                snapshot_id, dbid, userid, queryid, toplevel, query,
                calls, total_exec_time, total_plan_time, plans, rows,
                shared_blks_hit, shared_blks_read, shared_blks_dirtied, shared_blks_written,
                temp_blks_read, temp_blks_written, wal_records, wal_bytes,
                stats_since
            )
            SELECT
                $1, s.dbid, s.userid, s.queryid, s.toplevel,
                pg_slow_visible_query(s.userid, s.query),
                s.calls, s.total_exec_time, s.total_plan_time, s.plans, s.rows,
                s.shared_blks_hit, s.shared_blks_read, s.shared_blks_dirtied, s.shared_blks_written,
                s.temp_blks_read, s.temp_blks_written, s.wal_records, s.wal_bytes,
                s.stats_since
            FROM pg_stat_statements AS s
            WHERE s.queryid IS NOT NULL
              AND ($2 = 'all_databases' OR s.dbid = $3)
        $q$)
        USING v_id, v_scope, v_dbid;
    ELSE
        INSERT INTO pg_slow_snapshot_stmt (
            snapshot_id, dbid, userid, queryid, toplevel, query,
            calls, total_exec_time, total_plan_time, plans, rows,
            shared_blks_hit, shared_blks_read, shared_blks_dirtied, shared_blks_written,
            temp_blks_read, temp_blks_written, wal_records, wal_bytes
        )
        SELECT
            v_id, s.dbid, s.userid, s.queryid, s.toplevel,
            pg_slow_visible_query(s.userid, s.query),
            s.calls, s.total_exec_time, s.total_plan_time, s.plans, s.rows,
            s.shared_blks_hit, s.shared_blks_read, s.shared_blks_dirtied, s.shared_blks_written,
            s.temp_blks_read, s.temp_blks_written, s.wal_records, s.wal_bytes
        FROM pg_stat_statements AS s
        WHERE s.queryid IS NOT NULL
          AND (v_scope = 'all_databases' OR s.dbid = v_dbid);
    END IF;

    GET DIAGNOSTICS v_count = ROW_COUNT;
    v_end := clock_timestamp();

    SELECT i.stats_reset, i.dealloc
    INTO v_stats_reset_after, v_dealloc_after
    FROM pg_stat_statements_info AS i;

    IF v_stats_reset_after IS DISTINCT FROM v_stats_reset
       OR COALESCE(v_dealloc_after, 0) IS DISTINCT FROM COALESCE(v_dealloc, 0) THEN
        v_consistent := false;
        v_notes := format(
            'metadata changed during capture (reset %s→%s, dealloc %s→%s)',
            v_stats_reset, v_stats_reset_after, v_dealloc, v_dealloc_after
        );
        v_stats_reset := v_stats_reset_after;
        v_dealloc := v_dealloc_after;
    END IF;

    UPDATE pg_slow_snapshot
    SET captured_at_end = v_end,
        entry_count = v_count,
        stats_reset = v_stats_reset,
        dealloc = v_dealloc,
        capture_consistent = v_consistent,
        capture_notes = v_notes
    WHERE snapshot_id = v_id;

    RETURN v_id;
END;
$$;

COMMENT ON FUNCTION pg_slow_snapshot(text, text) IS
    'Capture snapshot as effective caller; query text redacted to caller visibility before store';

REVOKE ALL ON FUNCTION pg_slow_snapshot(text, text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION pg_slow_snapshot(text, text) TO PUBLIC;

CREATE OR REPLACE FUNCTION pg_slow_delete_snapshot(snapshot_ref text)
RETURNS bigint
LANGUAGE plpgsql
VOLATILE
STRICT
SECURITY DEFINER
SET search_path FROM CURRENT
AS $$
DECLARE
    v_id bigint;
    v_owner_oid oid;
    v_state text;
BEGIN
    v_id := pg_slow_resolve_snapshot(snapshot_ref);

    SELECT s.created_by_oid, s.ownership_state
    INTO v_owner_oid, v_state
    FROM pg_slow_snapshot AS s
    WHERE s.snapshot_id = v_id;

    IF NOT pg_slow_can_manage_snapshot_row(v_owner_oid, v_state) THEN
        RAISE EXCEPTION
            'pg_slow_delete_snapshot: permission denied for snapshot %',
            v_id
            USING ERRCODE = '42501';
    END IF;

    DELETE FROM pg_slow_snapshot AS s WHERE s.snapshot_id = v_id;
    RETURN v_id;
END;
$$;

REVOKE ALL ON FUNCTION pg_slow_delete_snapshot(text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION pg_slow_delete_snapshot(text) TO PUBLIC;

CREATE OR REPLACE FUNCTION pg_slow_prune_snapshots(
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
SECURITY DEFINER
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
        FROM pg_slow_snapshot AS sn
        WHERE pg_slow_can_manage_snapshot_row(sn.created_by_oid, sn.ownership_state)
        ORDER BY sn.snapshot_id DESC
        OFFSET keep_last
    ) AS s;

    IF dry_run THEN
        RETURN QUERY SELECT coalesce(cardinality(v_ids), 0)::bigint, v_ids, true;
        RETURN;
    END IF;

    IF cardinality(v_ids) > 0 THEN
        DELETE FROM pg_slow_snapshot AS sn WHERE sn.snapshot_id = ANY (v_ids);
        GET DIAGNOSTICS v_deleted = ROW_COUNT;
    END IF;

    RETURN QUERY SELECT v_deleted, v_ids, false;
END;
$$;

REVOKE ALL ON FUNCTION pg_slow_prune_snapshots(integer, boolean) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION pg_slow_prune_snapshots(integer, boolean) TO PUBLIC;

-- ---------------------------------------------------------------------------
-- P1-002..005: delta interval + continuity + legacy uncertainty + provenance
-- ---------------------------------------------------------------------------

CREATE OR REPLACE FUNCTION pg_slow_delta(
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
    v_capture_uncertain boolean := false;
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

    SELECT * INTO v_start FROM pg_slow_snapshot AS s WHERE s.snapshot_id = v_start_id;
    SELECT * INTO v_end FROM pg_slow_snapshot AS s WHERE s.snapshot_id = v_end_id;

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

    -- P1-005: known different clusters are not comparable
    IF v_start.cluster_system_identifier IS NOT NULL
       AND v_end.cluster_system_identifier IS NOT NULL
       AND v_start.cluster_system_identifier IS DISTINCT FROM v_end.cluster_system_identifier THEN
        RAISE EXCEPTION
            'pg_slow_delta: snapshots are from different clusters (system_identifier % vs %)',
            v_start.cluster_system_identifier, v_end.cluster_system_identifier;
    END IF;

    -- P1-002: interval between observation starts (not end-start spanning capture work)
    v_interval_seconds := EXTRACT(EPOCH FROM (v_end.captured_at_start - v_start.captured_at_start));
    IF v_interval_seconds < 0 THEN
        v_interval_seconds := 0;
    END IF;

    IF v_start.stats_reset IS DISTINCT FROM v_end.stats_reset THEN
        v_global_reset := true;
    END IF;
    IF COALESCE(v_end.dealloc, 0) > COALESCE(v_start.dealloc, 0) THEN
        v_dealloc_increased := true;
    END IF;
    -- P1-004: unknown consistency is not verified
    IF v_start.capture_consistent IS DISTINCT FROM TRUE
       OR v_end.capture_consistent IS DISTINCT FROM TRUE THEN
        v_capture_uncertain := true;
    END IF;
    -- Legacy missing system_identifier on either side ⇒ uncertain provenance
    IF v_start.cluster_system_identifier IS NULL
       OR v_end.cluster_system_identifier IS NULL THEN
        IF v_start.cluster_system_identifier IS DISTINCT FROM v_end.cluster_system_identifier THEN
            v_capture_uncertain := true;
        END IF;
    END IF;

    RETURN QUERY
    WITH
    flags AS (
        SELECT
            v_global_reset AS global_reset,
            v_dealloc_increased AS dealloc_increased,
            v_capture_uncertain AS capture_uncertain,
            v_interval_seconds AS interval_seconds
    ),
    s AS (
        SELECT * FROM pg_slow_snapshot_stmt AS x WHERE x.snapshot_id = v_start_id
    ),
    e AS (
        SELECT * FROM pg_slow_snapshot_stmt AS x WHERE x.snapshot_id = v_end_id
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
            e.wal_bytes AS e_wb,
            s.stats_since AS s_stats_since,
            e.stats_since AS e_stats_since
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
                WHEN f.capture_uncertain AND p.in_start AND p.in_end THEN 'UNCERTAIN'
                WHEN f.global_reset AND p.in_start AND p.in_end THEN 'COUNTER_RESET'
                WHEN f.global_reset AND p.in_end AND NOT p.in_start THEN 'UNCERTAIN'
                WHEN f.global_reset AND p.in_start AND NOT p.in_end THEN 'UNCERTAIN'
                WHEN p.in_end AND NOT p.in_start AND f.dealloc_increased
                     AND NOT (p.e_stats_since IS NOT NULL) THEN 'UNCERTAIN'
                WHEN p.in_start AND NOT p.in_end AND f.dealloc_increased
                     AND NOT (p.s_stats_since IS NOT NULL) THEN 'UNCERTAIN'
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
                WHEN p.in_start AND p.in_end
                     AND p.s_stats_since IS NOT NULL
                     AND p.e_stats_since IS NOT NULL
                     AND p.e_stats_since > p.s_stats_since
                    THEN 'COUNTER_RESET'
                WHEN p.in_start AND p.in_end
                     AND (p.s_stats_since IS NULL) IS DISTINCT FROM (p.e_stats_since IS NULL)
                    THEN 'UNCERTAIN'
                -- P1-003: dealloc alone is not UNCERTAIN when both sides share stats_since
                WHEN p.in_start AND p.in_end AND f.dealloc_increased
                     AND NOT (
                        p.s_stats_since IS NOT NULL
                        AND p.e_stats_since IS NOT NULL
                        AND p.s_stats_since IS NOT DISTINCT FROM p.e_stats_since
                     )
                    THEN 'UNCERTAIN'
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
        pg_slow_visible_query(c.userid, c.query) AS query,
        c.status,
        CASE WHEN c.status = 'VALID' THEN c.d_calls END,
        CASE WHEN c.status = 'VALID' THEN c.d_exec END,
        CASE WHEN c.status = 'VALID' THEN c.d_plan END,
        CASE WHEN c.status = 'VALID' THEN c.d_plans END,
        CASE WHEN c.status = 'VALID' THEN c.d_rows END,
        CASE WHEN c.status = 'VALID' THEN c.d_hit END,
        CASE WHEN c.status = 'VALID' THEN c.d_read END,
        CASE WHEN c.status = 'VALID' THEN c.d_dirt END,
        CASE WHEN c.status = 'VALID' THEN c.d_wrt END,
        CASE WHEN c.status = 'VALID' THEN c.d_tr END,
        CASE WHEN c.status = 'VALID' THEN c.d_tw END,
        CASE WHEN c.status = 'VALID' THEN c.d_wr END,
        CASE WHEN c.status = 'VALID' THEN c.d_wb END,
        CASE WHEN c.status = 'VALID' AND c.d_calls > 0
             THEN c.d_exec / c.d_calls::double precision END,
        CASE WHEN c.status = 'VALID' AND c.d_plans > 0
             THEN c.d_plan / c.d_plans::double precision END,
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
        CASE WHEN c.status = 'VALID' THEN c.d_exec END DESC NULLS LAST,
        c.queryid,
        c.dbid,
        c.userid,
        c.toplevel
    LIMIT v_limit;
END;
$$;

COMMENT ON FUNCTION pg_slow_delta(text, text, integer) IS
    'Deltas with start→start interval; VALID-only metrics; stats_since-aware continuity; redacted query';

REVOKE ALL ON FUNCTION pg_slow_delta(text, text, integer) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION pg_slow_delta(text, text, integer) TO PUBLIC;

-- ---------------------------------------------------------------------------
-- P0-003: harden DEFINER search_path (pg_catalog, extschema, pg_temp)
-- ---------------------------------------------------------------------------

DO $$
DECLARE
    nsp text;
    r record;
BEGIN
    SELECT quote_ident(n.nspname) INTO nsp
    FROM pg_catalog.pg_extension AS e
    JOIN pg_catalog.pg_namespace AS n ON n.oid = e.extnamespace
    WHERE e.extname = 'pg_slow';

    FOR r IN
        SELECT p.oid::regprocedure AS sig
        FROM pg_catalog.pg_proc AS p
        JOIN pg_catalog.pg_namespace AS n ON n.oid = p.pronamespace
        JOIN pg_catalog.pg_extension AS e ON e.extnamespace = n.oid AND e.extname = 'pg_slow'
        WHERE p.prosecdef
          AND p.proname LIKE 'pg_slow%'
    LOOP
        EXECUTE format(
            'ALTER FUNCTION %s SET search_path TO pg_catalog, %s, pg_temp',
            r.sig,
            nsp
        );
    END LOOP;
END;
$$;
/* pg_slow 1.0.3 corrections — focused security/correctness (no version bump)
 *
 * FIX-001: Do not capture stmt rows the effective caller cannot see (queryid+text).
 * FIX-002: Revoke SELECT on stmt table from non-owners; APIs redact under DEFINER.
 * FIX-003: Resolve pg_stat_statements via extension catalog (cross-schema safe).
 * FIX-004: Ownership requires matching cluster_system_identifier (or admin).
 * FIX-005: Invalid/zero intervals do not yield confident rates (already VALID-only).
 * FIX-006: Missing cluster ids on either side ⇒ comparison uncertain.
 * FIX-007: REVOKE EXECUTE on pg_slow_snapshot FROM PUBLIC (explicit writers only).
 */

-- ---------------------------------------------------------------------------
-- FIX-003 helper: locate pg_stat_statements relation safely
-- ---------------------------------------------------------------------------

CREATE OR REPLACE FUNCTION pg_slow_pss_regclass(relname text)
RETURNS regclass
LANGUAGE plpgsql
STABLE
PARALLEL SAFE
STRICT
SET search_path TO pg_catalog, pg_temp
AS $$
DECLARE
    v_nsp name;
    v_reg regclass;
BEGIN
    SELECT n.nspname INTO v_nsp
    FROM pg_catalog.pg_extension AS e
    JOIN pg_catalog.pg_namespace AS n ON n.oid = e.extnamespace
    WHERE e.extname = 'pg_stat_statements';

    IF v_nsp IS NULL THEN
        RAISE EXCEPTION 'pg_slow: extension pg_stat_statements is not installed';
    END IF;

    v_reg := to_regclass(format('%I.%I', v_nsp, relname));
    IF v_reg IS NULL THEN
        RAISE EXCEPTION 'pg_slow: %.% not found', v_nsp, relname;
    END IF;
    RETURN v_reg;
END;
$$;

REVOKE ALL ON FUNCTION pg_slow_pss_regclass(text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION pg_slow_pss_regclass(text) TO PUBLIC;

-- ---------------------------------------------------------------------------
-- FIX-004: ownership includes cluster provenance
-- ---------------------------------------------------------------------------

CREATE OR REPLACE FUNCTION pg_slow_current_system_identifier()
RETURNS bigint
LANGUAGE sql
STABLE
PARALLEL SAFE
SET search_path TO pg_catalog, pg_temp
AS $$
    SELECT s.system_identifier FROM pg_catalog.pg_control_system() AS s;
$$;

REVOKE ALL ON FUNCTION pg_slow_current_system_identifier() FROM PUBLIC;
GRANT EXECUTE ON FUNCTION pg_slow_current_system_identifier() TO PUBLIC;

CREATE OR REPLACE FUNCTION pg_slow_can_manage_snapshot_row(
    created_by_oid oid,
    ownership_state text,
    cluster_system_identifier bigint DEFAULT NULL
)
RETURNS boolean
LANGUAGE sql
STABLE
PARALLEL SAFE
SET search_path FROM CURRENT
AS $$
    SELECT
        pg_slow_effective_is_superuser()
        OR pg_slow_is_snapshot_table_owner()
        OR (
            ownership_state = 'VERIFIED'
            AND created_by_oid IS NOT NULL
            AND created_by_oid IS NOT DISTINCT FROM pg_slow_effective_role_oid()
            AND cluster_system_identifier IS NOT NULL
            AND cluster_system_identifier IS NOT DISTINCT FROM pg_slow_current_system_identifier()
        );
$$;

COMMENT ON FUNCTION pg_slow_can_manage_snapshot_row(oid, text, bigint) IS
    'Row authz: VERIFIED owner only when cluster_system_identifier matches this cluster';

REVOKE ALL ON FUNCTION pg_slow_can_manage_snapshot_row(oid, text, bigint) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION pg_slow_can_manage_snapshot_row(oid, text, bigint) TO PUBLIC;

-- Drop dependent policies before removing the 2-arg overload
DROP POLICY IF EXISTS pg_slow_snapshot_select ON pg_slow_snapshot;
DROP POLICY IF EXISTS pg_slow_snapshot_insert ON pg_slow_snapshot;
DROP POLICY IF EXISTS pg_slow_snapshot_update ON pg_slow_snapshot;
DROP POLICY IF EXISTS pg_slow_snapshot_delete ON pg_slow_snapshot;
DROP POLICY IF EXISTS pg_slow_snapshot_stmt_select ON pg_slow_snapshot_stmt;
DROP POLICY IF EXISTS pg_slow_snapshot_stmt_insert ON pg_slow_snapshot_stmt;
DROP POLICY IF EXISTS pg_slow_snapshot_stmt_delete ON pg_slow_snapshot_stmt;
DROP POLICY IF EXISTS pg_slow_snapshot_stmt_update ON pg_slow_snapshot_stmt;

-- Drop 2-arg overload so policies cannot prefer old semantics
DROP FUNCTION IF EXISTS pg_slow_can_manage_snapshot_row(oid, text);

CREATE POLICY pg_slow_snapshot_select ON pg_slow_snapshot
    FOR SELECT
    USING (pg_slow_can_manage_snapshot_row(created_by_oid, ownership_state, cluster_system_identifier));

CREATE POLICY pg_slow_snapshot_insert ON pg_slow_snapshot
    FOR INSERT
    WITH CHECK (
        pg_slow_effective_is_superuser()
        OR pg_slow_is_snapshot_table_owner()
        OR created_by_oid IS NOT DISTINCT FROM pg_slow_effective_role_oid()
    );

CREATE POLICY pg_slow_snapshot_update ON pg_slow_snapshot
    FOR UPDATE
    USING (pg_slow_can_manage_snapshot_row(created_by_oid, ownership_state, cluster_system_identifier))
    WITH CHECK (pg_slow_can_manage_snapshot_row(created_by_oid, ownership_state, cluster_system_identifier));

CREATE POLICY pg_slow_snapshot_delete ON pg_slow_snapshot
    FOR DELETE
    USING (pg_slow_can_manage_snapshot_row(created_by_oid, ownership_state, cluster_system_identifier));

CREATE POLICY pg_slow_snapshot_stmt_select ON pg_slow_snapshot_stmt
    FOR SELECT
    USING (
        EXISTS (
            SELECT 1
            FROM pg_slow_snapshot AS h
            WHERE h.snapshot_id = pg_slow_snapshot_stmt.snapshot_id
              AND pg_slow_can_manage_snapshot_row(
                    h.created_by_oid, h.ownership_state, h.cluster_system_identifier
                  )
        )
    );

CREATE POLICY pg_slow_snapshot_stmt_insert ON pg_slow_snapshot_stmt
    FOR INSERT
    WITH CHECK (
        EXISTS (
            SELECT 1
            FROM pg_slow_snapshot AS h
            WHERE h.snapshot_id = pg_slow_snapshot_stmt.snapshot_id
              AND pg_slow_can_manage_snapshot_row(
                    h.created_by_oid, h.ownership_state, h.cluster_system_identifier
                  )
        )
    );

CREATE POLICY pg_slow_snapshot_stmt_update ON pg_slow_snapshot_stmt
    FOR UPDATE USING (false) WITH CHECK (false);

CREATE POLICY pg_slow_snapshot_stmt_delete ON pg_slow_snapshot_stmt
    FOR DELETE
    USING (
        EXISTS (
            SELECT 1
            FROM pg_slow_snapshot AS h
            WHERE h.snapshot_id = pg_slow_snapshot_stmt.snapshot_id
              AND pg_slow_can_manage_snapshot_row(
                    h.created_by_oid, h.ownership_state, h.cluster_system_identifier
                  )
        )
    );

-- ---------------------------------------------------------------------------
-- FIX-002: revoke SELECT on statement table from non-owners (direct text bypass)
-- ---------------------------------------------------------------------------

REVOKE ALL ON TABLE pg_slow_snapshot_stmt FROM PUBLIC;

DO $$
DECLARE
    r record;
    v_owner oid;
BEGIN
    SELECT c.relowner INTO v_owner
    FROM pg_catalog.pg_class AS c
    WHERE c.oid = 'pg_slow_snapshot_stmt'::regclass;

    FOR r IN
        SELECT DISTINCT (aclexplode(c.relacl)).grantee AS grantee
        FROM pg_catalog.pg_class AS c
        WHERE c.oid = 'pg_slow_snapshot_stmt'::regclass
          AND c.relacl IS NOT NULL
    LOOP
        IF r.grantee = 0 OR r.grantee = v_owner THEN
            CONTINUE;
        END IF;
        EXECUTE format(
            'REVOKE ALL ON TABLE pg_slow_snapshot_stmt FROM %s',
            r.grantee::regrole
        );
    END LOOP;
END;
$$;

-- ---------------------------------------------------------------------------
-- FIX-007: persistent snapshot creation requires explicit EXECUTE grant
-- ---------------------------------------------------------------------------

REVOKE ALL ON FUNCTION pg_slow_snapshot(text, text) FROM PUBLIC;
-- Intentionally no GRANT TO PUBLIC. Operators must:
--   GRANT EXECUTE ON FUNCTION pg_slow_snapshot(text, text) TO snapshot_writer_role;

-- ---------------------------------------------------------------------------
-- Capture: FIX-001 + FIX-003 (visible entries only; qualified pss)
-- ---------------------------------------------------------------------------

CREATE OR REPLACE FUNCTION pg_slow_snapshot(
    snapshot_name text DEFAULT NULL,
    scope text DEFAULT 'current_database'
)
RETURNS bigint
LANGUAGE plpgsql
VOLATILE
SECURITY DEFINER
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
    v_stats_reset_after timestamptz;
    v_dealloc_after bigint;
    v_id bigint;
    v_count bigint;
    v_consistent boolean := true;
    v_notes text := NULL;
    v_has_stats_since boolean;
    v_actor oid;
    v_sysid bigint;
    v_pss regclass;
    v_pss_info regclass;
BEGIN
    v_actor := pg_slow_effective_role_oid();
    IF v_actor IS NULL THEN
        RAISE EXCEPTION 'pg_slow_snapshot: cannot resolve effective role';
    END IF;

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
            SELECT 1 FROM pg_slow_snapshot AS s WHERE s.snapshot_name = v_name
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

    SELECT s.system_identifier INTO v_sysid
    FROM pg_catalog.pg_control_system() AS s;

    v_pss := pg_slow_pss_regclass('pg_stat_statements');
    v_pss_info := pg_slow_pss_regclass('pg_stat_statements_info');

    v_has_stats_since := EXISTS (
        SELECT 1
        FROM pg_catalog.pg_attribute AS a
        WHERE a.attrelid = v_pss
          AND a.attname = 'stats_since'
          AND NOT a.attisdropped
    );

    v_start := clock_timestamp();

    EXECUTE format(
        'SELECT i.stats_reset, i.dealloc FROM %s AS i',
        v_pss_info
    ) INTO v_stats_reset, v_dealloc;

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
        created_by,
        created_by_oid,
        ownership_state,
        capture_consistent,
        capture_notes,
        cluster_system_identifier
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
        pg_slow_effective_role_name(),
        v_actor,
        'VERIFIED',
        true,
        NULL,
        v_sysid
    )
    RETURNING snapshot_id INTO v_id;

    -- FIX-001: only persist entries the effective caller is allowed to identify
    IF v_has_stats_since THEN
        EXECUTE format($q$
            INSERT INTO pg_slow_snapshot_stmt (
                snapshot_id, dbid, userid, queryid, toplevel, query,
                calls, total_exec_time, total_plan_time, plans, rows,
                shared_blks_hit, shared_blks_read, shared_blks_dirtied, shared_blks_written,
                temp_blks_read, temp_blks_written, wal_records, wal_bytes,
                stats_since
            )
            SELECT
                $1, s.dbid, s.userid, s.queryid, s.toplevel,
                pg_slow_visible_query(s.userid, s.query),
                s.calls, s.total_exec_time, s.total_plan_time, s.plans, s.rows,
                s.shared_blks_hit, s.shared_blks_read, s.shared_blks_dirtied, s.shared_blks_written,
                s.temp_blks_read, s.temp_blks_written, s.wal_records, s.wal_bytes,
                s.stats_since
            FROM %s AS s
            WHERE s.queryid IS NOT NULL
              AND pg_slow_can_see_statement_query(s.userid)
              AND ($2 = 'all_databases' OR s.dbid = $3)
        $q$, v_pss)
        USING v_id, v_scope, v_dbid;
    ELSE
        EXECUTE format($q$
            INSERT INTO pg_slow_snapshot_stmt (
                snapshot_id, dbid, userid, queryid, toplevel, query,
                calls, total_exec_time, total_plan_time, plans, rows,
                shared_blks_hit, shared_blks_read, shared_blks_dirtied, shared_blks_written,
                temp_blks_read, temp_blks_written, wal_records, wal_bytes
            )
            SELECT
                $1, s.dbid, s.userid, s.queryid, s.toplevel,
                pg_slow_visible_query(s.userid, s.query),
                s.calls, s.total_exec_time, s.total_plan_time, s.plans, s.rows,
                s.shared_blks_hit, s.shared_blks_read, s.shared_blks_dirtied, s.shared_blks_written,
                s.temp_blks_read, s.temp_blks_written, s.wal_records, s.wal_bytes
            FROM %s AS s
            WHERE s.queryid IS NOT NULL
              AND pg_slow_can_see_statement_query(s.userid)
              AND ($2 = 'all_databases' OR s.dbid = $3)
        $q$, v_pss)
        USING v_id, v_scope, v_dbid;
    END IF;

    GET DIAGNOSTICS v_count = ROW_COUNT;
    v_end := clock_timestamp();

    EXECUTE format(
        'SELECT i.stats_reset, i.dealloc FROM %s AS i',
        v_pss_info
    ) INTO v_stats_reset_after, v_dealloc_after;

    IF v_stats_reset_after IS DISTINCT FROM v_stats_reset
       OR COALESCE(v_dealloc_after, 0) IS DISTINCT FROM COALESCE(v_dealloc, 0) THEN
        v_consistent := false;
        v_notes := format(
            'metadata changed during capture (reset %s→%s, dealloc %s→%s)',
            v_stats_reset, v_stats_reset_after, v_dealloc, v_dealloc_after
        );
        v_stats_reset := v_stats_reset_after;
        v_dealloc := v_dealloc_after;
    END IF;

    UPDATE pg_slow_snapshot
    SET captured_at_end = v_end,
        entry_count = v_count,
        stats_reset = v_stats_reset,
        dealloc = v_dealloc,
        capture_consistent = v_consistent,
        capture_notes = v_notes
    WHERE snapshot_id = v_id;

    RETURN v_id;
END;
$$;

COMMENT ON FUNCTION pg_slow_snapshot(text, text) IS
    'Capture snapshot for authorized writers only; stores only caller-visible statement identities/text';

REVOKE ALL ON FUNCTION pg_slow_snapshot(text, text) FROM PUBLIC;

-- ---------------------------------------------------------------------------
-- Delete / prune / reassign use 3-arg ownership
-- ---------------------------------------------------------------------------

CREATE OR REPLACE FUNCTION pg_slow_delete_snapshot(snapshot_ref text)
RETURNS bigint
LANGUAGE plpgsql
VOLATILE
STRICT
SECURITY DEFINER
SET search_path FROM CURRENT
AS $$
DECLARE
    v_id bigint;
    v_owner_oid oid;
    v_state text;
    v_sysid bigint;
BEGIN
    v_id := pg_slow_resolve_snapshot(snapshot_ref);

    SELECT s.created_by_oid, s.ownership_state, s.cluster_system_identifier
    INTO v_owner_oid, v_state, v_sysid
    FROM pg_slow_snapshot AS s
    WHERE s.snapshot_id = v_id;

    IF NOT pg_slow_can_manage_snapshot_row(v_owner_oid, v_state, v_sysid) THEN
        RAISE EXCEPTION
            'pg_slow_delete_snapshot: permission denied for snapshot %',
            v_id
            USING ERRCODE = '42501';
    END IF;

    DELETE FROM pg_slow_snapshot AS s WHERE s.snapshot_id = v_id;
    RETURN v_id;
END;
$$;

REVOKE ALL ON FUNCTION pg_slow_delete_snapshot(text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION pg_slow_delete_snapshot(text) TO PUBLIC;

CREATE OR REPLACE FUNCTION pg_slow_prune_snapshots(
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
SECURITY DEFINER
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
        FROM pg_slow_snapshot AS sn
        WHERE pg_slow_can_manage_snapshot_row(
                  sn.created_by_oid, sn.ownership_state, sn.cluster_system_identifier
              )
        ORDER BY sn.snapshot_id DESC
        OFFSET keep_last
    ) AS s;

    IF dry_run THEN
        RETURN QUERY SELECT coalesce(cardinality(v_ids), 0)::bigint, v_ids, true;
        RETURN;
    END IF;

    IF cardinality(v_ids) > 0 THEN
        DELETE FROM pg_slow_snapshot AS sn WHERE sn.snapshot_id = ANY (v_ids);
        GET DIAGNOSTICS v_deleted = ROW_COUNT;
    END IF;

    RETURN QUERY SELECT v_deleted, v_ids, false;
END;
$$;

REVOKE ALL ON FUNCTION pg_slow_prune_snapshots(integer, boolean) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION pg_slow_prune_snapshots(integer, boolean) TO PUBLIC;

-- ---------------------------------------------------------------------------
-- FIX-002/001 API reads: DEFINER delta with redaction (no table SELECT required)
-- FIX-005/006 interval + unknown provenance
-- ---------------------------------------------------------------------------

CREATE OR REPLACE FUNCTION pg_slow_delta(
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
SECURITY DEFINER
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
    v_capture_uncertain boolean := false;
    v_interval_uncertain boolean := false;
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

    SELECT * INTO v_start FROM pg_slow_snapshot AS s WHERE s.snapshot_id = v_start_id;
    SELECT * INTO v_end FROM pg_slow_snapshot AS s WHERE s.snapshot_id = v_end_id;

    IF NOT pg_slow_can_manage_snapshot_row(
               v_start.created_by_oid, v_start.ownership_state, v_start.cluster_system_identifier
           )
       OR NOT pg_slow_can_manage_snapshot_row(
               v_end.created_by_oid, v_end.ownership_state, v_end.cluster_system_identifier
           )
    THEN
        RAISE EXCEPTION 'pg_slow_delta: permission denied for snapshot pair'
            USING ERRCODE = '42501';
    END IF;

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

    IF v_start.cluster_system_identifier IS NOT NULL
       AND v_end.cluster_system_identifier IS NOT NULL
       AND v_start.cluster_system_identifier IS DISTINCT FROM v_end.cluster_system_identifier THEN
        RAISE EXCEPTION
            'pg_slow_delta: snapshots are from different clusters (system_identifier % vs %)',
            v_start.cluster_system_identifier, v_end.cluster_system_identifier;
    END IF;

    v_interval_seconds := EXTRACT(EPOCH FROM (v_end.captured_at_start - v_start.captured_at_start));
    IF v_interval_seconds < 0 THEN
        v_interval_seconds := 0;
    END IF;

    -- FIX-005: zero-duration / self-compare / overlapping capture windows
    IF v_interval_seconds = 0 THEN
        v_interval_uncertain := true;
    END IF;
    IF v_end.captured_at_start < v_start.captured_at_end THEN
        v_interval_uncertain := true;
    END IF;

    IF v_start.stats_reset IS DISTINCT FROM v_end.stats_reset THEN
        v_global_reset := true;
    END IF;
    IF COALESCE(v_end.dealloc, 0) > COALESCE(v_start.dealloc, 0) THEN
        v_dealloc_increased := true;
    END IF;
    IF v_start.capture_consistent IS DISTINCT FROM TRUE
       OR v_end.capture_consistent IS DISTINCT FROM TRUE THEN
        v_capture_uncertain := true;
    END IF;
    -- FIX-006: missing provenance on either side is not verified compatible
    IF v_start.cluster_system_identifier IS NULL
       OR v_end.cluster_system_identifier IS NULL THEN
        v_capture_uncertain := true;
    END IF;

    RETURN QUERY
    WITH
    flags AS (
        SELECT
            v_global_reset AS global_reset,
            v_dealloc_increased AS dealloc_increased,
            v_capture_uncertain AS capture_uncertain,
            v_interval_uncertain AS interval_uncertain,
            v_interval_seconds AS interval_seconds
    ),
    s AS (
        SELECT * FROM pg_slow_snapshot_stmt AS x WHERE x.snapshot_id = v_start_id
    ),
    e AS (
        SELECT * FROM pg_slow_snapshot_stmt AS x WHERE x.snapshot_id = v_end_id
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
            e.wal_bytes AS e_wb,
            s.stats_since AS s_stats_since,
            e.stats_since AS e_stats_since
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
                -- Missing/uncertain provenance or interval: never emit VALID rates
                WHEN f.capture_uncertain THEN 'UNCERTAIN'
                WHEN f.interval_uncertain THEN 'UNCERTAIN'
                WHEN f.global_reset AND p.in_start AND p.in_end THEN 'COUNTER_RESET'
                WHEN f.global_reset AND p.in_end AND NOT p.in_start THEN 'UNCERTAIN'
                WHEN f.global_reset AND p.in_start AND NOT p.in_end THEN 'UNCERTAIN'
                WHEN p.in_end AND NOT p.in_start AND f.dealloc_increased
                     AND NOT (p.e_stats_since IS NOT NULL) THEN 'UNCERTAIN'
                WHEN p.in_start AND NOT p.in_end AND f.dealloc_increased
                     AND NOT (p.s_stats_since IS NOT NULL) THEN 'UNCERTAIN'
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
                WHEN p.in_start AND p.in_end
                     AND p.s_stats_since IS NOT NULL
                     AND p.e_stats_since IS NOT NULL
                     AND p.e_stats_since > p.s_stats_since
                    THEN 'COUNTER_RESET'
                WHEN p.in_start AND p.in_end
                     AND (p.s_stats_since IS NULL) IS DISTINCT FROM (p.e_stats_since IS NULL)
                    THEN 'UNCERTAIN'
                WHEN p.in_start AND p.in_end AND f.dealloc_increased
                     AND NOT (
                        p.s_stats_since IS NOT NULL
                        AND p.e_stats_since IS NOT NULL
                        AND p.s_stats_since IS NOT DISTINCT FROM p.e_stats_since
                     )
                    THEN 'UNCERTAIN'
                WHEN p.in_start AND p.in_end THEN 'VALID'
                ELSE 'INCOMPARABLE'
            END AS status,
            CASE WHEN p.in_start AND p.in_end THEN p.e_calls - p.s_calls END AS d_calls,
            CASE WHEN p.in_start AND p.in_end THEN p.e_exec - p.s_exec END AS d_exec,
            CASE WHEN p.in_start AND p.in_end THEN p.e_plan - p.s_plan END AS d_plan,
            CASE WHEN p.in_start AND p.in_end THEN p.e_plans - p.s_plans END AS d_plans,
            CASE WHEN p.in_start AND p.in_end THEN p.e_rows - p.s_rows END AS d_rows,
            CASE WHEN p.in_start AND p.in_end THEN p.e_hit - p.s_hit END AS d_hit,
            CASE WHEN p.in_start AND p.in_end THEN p.e_read - p.s_read END AS d_read,
            CASE WHEN p.in_start AND p.in_end THEN p.e_dirt - p.s_dirt END AS d_dirt,
            CASE WHEN p.in_start AND p.in_end THEN p.e_wrt - p.s_wrt END AS d_wrt,
            CASE WHEN p.in_start AND p.in_end THEN p.e_tr - p.s_tr END AS d_tr,
            CASE WHEN p.in_start AND p.in_end THEN p.e_tw - p.s_tw END AS d_tw,
            CASE WHEN p.in_start AND p.in_end THEN p.e_wr - p.s_wr END AS d_wr,
            CASE WHEN p.in_start AND p.in_end THEN p.e_wb - p.s_wb END AS d_wb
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
        CASE WHEN pg_slow_can_see_statement_query(c.userid) THEN c.queryid END,
        c.toplevel,
        pg_slow_visible_query(c.userid, c.query) AS query,
        c.status,
        CASE WHEN c.status = 'VALID' THEN c.d_calls END,
        CASE WHEN c.status = 'VALID' THEN c.d_exec END,
        CASE WHEN c.status = 'VALID' THEN c.d_plan END,
        CASE WHEN c.status = 'VALID' THEN c.d_plans END,
        CASE WHEN c.status = 'VALID' THEN c.d_rows END,
        CASE WHEN c.status = 'VALID' THEN c.d_hit END,
        CASE WHEN c.status = 'VALID' THEN c.d_read END,
        CASE WHEN c.status = 'VALID' THEN c.d_dirt END,
        CASE WHEN c.status = 'VALID' THEN c.d_wrt END,
        CASE WHEN c.status = 'VALID' THEN c.d_tr END,
        CASE WHEN c.status = 'VALID' THEN c.d_tw END,
        CASE WHEN c.status = 'VALID' THEN c.d_wr END,
        CASE WHEN c.status = 'VALID' THEN c.d_wb END,
        CASE WHEN c.status = 'VALID' AND c.d_calls > 0
             THEN c.d_exec / c.d_calls::double precision END,
        CASE WHEN c.status = 'VALID' AND c.d_plans > 0
             THEN c.d_plan / c.d_plans::double precision END,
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
        CASE WHEN c.status = 'VALID' THEN c.d_exec END DESC NULLS LAST,
        c.queryid,
        c.dbid,
        c.userid,
        c.toplevel
    LIMIT v_limit;
END;
$$;

COMMENT ON FUNCTION pg_slow_delta(text, text, integer) IS
    'DEFINER delta; caller-visible queryid/text only; uncertain on missing provenance or zero/overlap interval';

REVOKE ALL ON FUNCTION pg_slow_delta(text, text, integer) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION pg_slow_delta(text, text, integer) TO PUBLIC;

-- Re-harden DEFINER search_path after replacements
DO $$
DECLARE
    nsp text;
    r record;
BEGIN
    SELECT quote_ident(n.nspname) INTO nsp
    FROM pg_catalog.pg_extension AS e
    JOIN pg_catalog.pg_namespace AS n ON n.oid = e.extnamespace
    WHERE e.extname = 'pg_slow';

    FOR r IN
        SELECT p.oid::regprocedure AS sig
        FROM pg_catalog.pg_proc AS p
        JOIN pg_catalog.pg_namespace AS n ON n.oid = p.pronamespace
        JOIN pg_catalog.pg_extension AS e ON e.extnamespace = n.oid AND e.extname = 'pg_slow'
        WHERE p.prosecdef
          AND p.proname LIKE 'pg_slow%'
    LOOP
        EXECUTE format(
            'ALTER FUNCTION %s SET search_path TO pg_catalog, %s, pg_temp',
            r.sig,
            nsp
        );
    END LOOP;
END;
$$;
/* pg_slow 1.0.3 — release-blocker fixes (no version bump)
 *
 * BLOCKER-A: Separate ownership binding from historical cluster provenance.
 *   - ownership_system_identifier: management authorization on this cluster
 *   - cluster_system_identifier: historical stats provenance for comparisons only
 *   - Upgrade backfills ownership binding for VERIFIED rows only; never fabricates
 *     historical cluster_system_identifier.
 * BLOCKER-B: Harden search_path on DEFINER-reachable helpers.
 * BLOCKER-C: Document regressions INCOMPARABLE standalone current-interval rates.
 */

-- ---------------------------------------------------------------------------
-- BLOCKER-A: ownership binding column
-- ---------------------------------------------------------------------------

ALTER TABLE pg_slow_snapshot
    ADD COLUMN IF NOT EXISTS ownership_system_identifier bigint;

COMMENT ON COLUMN pg_slow_snapshot.ownership_system_identifier IS
    'Cluster binding for snapshot management authorization. Distinct from cluster_system_identifier (historical capture provenance). NULL ⇒ admin-only manage until pg_slow_reassign_snapshot_owner.';

COMMENT ON COLUMN pg_slow_snapshot.cluster_system_identifier IS
    'Historical capture provenance (pg_control_system().system_identifier). NULL = unknown; comparisons must not treat as verified compatible. Not used for row management authorization.';

-- Do NOT auto-bind ownership_system_identifier during upgrade.
-- Restore-into-another-cluster + UPDATE is indistinguishable from same-cluster
-- upgrade; automatic binding would authorize a destination role that merely
-- reuses the stored created_by_oid. Ambiguous rows stay admin-only until an
-- administrator runs pg_slow_bind_local_snapshot_ownership() or reassign.

-- New captures / admin inserts: bind ownership; fill historical id only when NULL on INSERT
CREATE OR REPLACE FUNCTION pg_slow_snapshot_owner_guard()
RETURNS trigger
LANGUAGE plpgsql
SET search_path TO pg_catalog, pg_temp
AS $$
DECLARE
    v_oid oid;
    v_name name;
    v_sysid bigint;
BEGIN
    v_name := pg_slow_effective_role_name();
    SELECT r.oid INTO v_oid
    FROM pg_catalog.pg_roles AS r
    WHERE r.rolname = v_name;

    SELECT cs.system_identifier INTO v_sysid
    FROM pg_catalog.pg_control_system() AS cs;

    IF TG_OP = 'INSERT' THEN
        NEW.created_by := v_name;
        NEW.created_by_oid := v_oid;
        IF NEW.ownership_state IS NULL THEN
            NEW.ownership_state := 'VERIFIED';
        END IF;
        IF NEW.ownership_system_identifier IS NULL THEN
            NEW.ownership_system_identifier := v_sysid;
        END IF;
        IF NEW.cluster_system_identifier IS NULL THEN
            NEW.cluster_system_identifier := v_sysid;
        END IF;
        RETURN NEW;
    END IF;

    IF TG_OP = 'UPDATE' THEN
        IF NEW.created_by IS DISTINCT FROM OLD.created_by
           OR NEW.created_by_oid IS DISTINCT FROM OLD.created_by_oid
           OR NEW.ownership_state IS DISTINCT FROM OLD.ownership_state
           OR NEW.ownership_system_identifier IS DISTINCT FROM OLD.ownership_system_identifier THEN
            IF NOT (pg_slow_effective_is_superuser() OR pg_slow_is_snapshot_table_owner()) THEN
                RAISE EXCEPTION 'pg_slow: snapshot ownership columns are immutable'
                    USING ERRCODE = '42501';
            END IF;
        END IF;
        IF NEW.cluster_system_identifier IS DISTINCT FROM OLD.cluster_system_identifier
           AND NOT (pg_slow_effective_is_superuser() OR pg_slow_is_snapshot_table_owner()) THEN
            RAISE EXCEPTION 'pg_slow: cluster_system_identifier is immutable'
                USING ERRCODE = '42501';
        END IF;
        RETURN NEW;
    END IF;

    RETURN NEW;
END;
$$;

-- Recreate policies after dropping old manage helper (parameter rename requires DROP)
DROP POLICY IF EXISTS pg_slow_snapshot_select ON pg_slow_snapshot;
DROP POLICY IF EXISTS pg_slow_snapshot_insert ON pg_slow_snapshot;
DROP POLICY IF EXISTS pg_slow_snapshot_update ON pg_slow_snapshot;
DROP POLICY IF EXISTS pg_slow_snapshot_delete ON pg_slow_snapshot;
DROP POLICY IF EXISTS pg_slow_snapshot_stmt_select ON pg_slow_snapshot_stmt;
DROP POLICY IF EXISTS pg_slow_snapshot_stmt_insert ON pg_slow_snapshot_stmt;
DROP POLICY IF EXISTS pg_slow_snapshot_stmt_delete ON pg_slow_snapshot_stmt;
DROP POLICY IF EXISTS pg_slow_snapshot_stmt_update ON pg_slow_snapshot_stmt;

DROP FUNCTION IF EXISTS pg_slow_can_manage_snapshot_row(oid, text, bigint);
DROP FUNCTION IF EXISTS pg_slow_can_manage_snapshot_row(oid, text);

-- Management authz uses ownership binding (not historical capture provenance)
CREATE FUNCTION pg_slow_can_manage_snapshot_row(
    created_by_oid oid,
    ownership_state text,
    ownership_system_identifier bigint DEFAULT NULL
)
RETURNS boolean
LANGUAGE sql
STABLE
PARALLEL SAFE
SET search_path TO pg_catalog, pg_temp
AS $$
    SELECT
        pg_slow_effective_is_superuser()
        OR pg_slow_is_snapshot_table_owner()
        OR (
            ownership_state = 'VERIFIED'
            AND created_by_oid IS NOT NULL
            AND created_by_oid IS NOT DISTINCT FROM pg_slow_effective_role_oid()
            AND ownership_system_identifier IS NOT NULL
            AND ownership_system_identifier IS NOT DISTINCT FROM pg_slow_current_system_identifier()
        );
$$;

COMMENT ON FUNCTION pg_slow_can_manage_snapshot_row(oid, text, bigint) IS
    'Row management authz: VERIFIED owner only when ownership_system_identifier matches this cluster. Historical cluster_system_identifier is irrelevant here.';

REVOKE ALL ON FUNCTION pg_slow_can_manage_snapshot_row(oid, text, bigint) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION pg_slow_can_manage_snapshot_row(oid, text, bigint) TO PUBLIC;

CREATE POLICY pg_slow_snapshot_select ON pg_slow_snapshot
    FOR SELECT
    USING (pg_slow_can_manage_snapshot_row(created_by_oid, ownership_state, ownership_system_identifier));

CREATE POLICY pg_slow_snapshot_insert ON pg_slow_snapshot
    FOR INSERT
    WITH CHECK (
        pg_slow_effective_is_superuser()
        OR pg_slow_is_snapshot_table_owner()
        OR created_by_oid IS NOT DISTINCT FROM pg_slow_effective_role_oid()
    );

CREATE POLICY pg_slow_snapshot_update ON pg_slow_snapshot
    FOR UPDATE
    USING (pg_slow_can_manage_snapshot_row(created_by_oid, ownership_state, ownership_system_identifier))
    WITH CHECK (pg_slow_can_manage_snapshot_row(created_by_oid, ownership_state, ownership_system_identifier));

CREATE POLICY pg_slow_snapshot_delete ON pg_slow_snapshot
    FOR DELETE
    USING (pg_slow_can_manage_snapshot_row(created_by_oid, ownership_state, ownership_system_identifier));

CREATE POLICY pg_slow_snapshot_stmt_select ON pg_slow_snapshot_stmt
    FOR SELECT
    USING (
        EXISTS (
            SELECT 1
            FROM pg_slow_snapshot AS h
            WHERE h.snapshot_id = pg_slow_snapshot_stmt.snapshot_id
              AND pg_slow_can_manage_snapshot_row(
                    h.created_by_oid, h.ownership_state, h.ownership_system_identifier
                  )
        )
    );

CREATE POLICY pg_slow_snapshot_stmt_insert ON pg_slow_snapshot_stmt
    FOR INSERT
    WITH CHECK (
        EXISTS (
            SELECT 1
            FROM pg_slow_snapshot AS h
            WHERE h.snapshot_id = pg_slow_snapshot_stmt.snapshot_id
              AND pg_slow_can_manage_snapshot_row(
                    h.created_by_oid, h.ownership_state, h.ownership_system_identifier
                  )
        )
    );

CREATE POLICY pg_slow_snapshot_stmt_update ON pg_slow_snapshot_stmt
    FOR UPDATE USING (false) WITH CHECK (false);

CREATE POLICY pg_slow_snapshot_stmt_delete ON pg_slow_snapshot_stmt
    FOR DELETE
    USING (
        EXISTS (
            SELECT 1
            FROM pg_slow_snapshot AS h
            WHERE h.snapshot_id = pg_slow_snapshot_stmt.snapshot_id
              AND pg_slow_can_manage_snapshot_row(
                    h.created_by_oid, h.ownership_state, h.ownership_system_identifier
                  )
        )
    );

-- Admin recovery: rebind ownership to this cluster; do not rewrite historical provenance
CREATE OR REPLACE FUNCTION pg_slow_reassign_snapshot_owner(
    snapshot_ref text,
    new_owner name
)
RETURNS bigint
LANGUAGE plpgsql
VOLATILE
STRICT
SECURITY DEFINER
SET search_path FROM CURRENT
AS $$
DECLARE
    v_id bigint;
    v_oid oid;
    v_sysid bigint;
BEGIN
    IF NOT (pg_slow_effective_is_superuser() OR pg_slow_is_snapshot_table_owner()) THEN
        RAISE EXCEPTION 'pg_slow_reassign_snapshot_owner: permission denied'
            USING ERRCODE = '42501';
    END IF;

    v_id := pg_slow_resolve_snapshot(snapshot_ref);

    SELECT r.oid INTO v_oid
    FROM pg_catalog.pg_roles AS r
    WHERE r.rolname = new_owner;

    IF v_oid IS NULL THEN
        RAISE EXCEPTION 'pg_slow_reassign_snapshot_owner: role "%" does not exist', new_owner;
    END IF;

    SELECT cs.system_identifier INTO v_sysid
    FROM pg_catalog.pg_control_system() AS cs;

    UPDATE pg_slow_snapshot AS s
    SET created_by = new_owner,
        created_by_oid = v_oid,
        ownership_state = 'VERIFIED',
        ownership_system_identifier = v_sysid
        -- cluster_system_identifier intentionally unchanged
    WHERE s.snapshot_id = v_id;

    RETURN v_id;
END;
$$;

COMMENT ON FUNCTION pg_slow_reassign_snapshot_owner(text, name) IS
    'Admin-only: assign VERIFIED ownership on this cluster. Binds ownership_system_identifier to the current cluster; does not alter historical cluster_system_identifier.';

REVOKE ALL ON FUNCTION pg_slow_reassign_snapshot_owner(text, name) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION pg_slow_reassign_snapshot_owner(text, name) TO PUBLIC;

-- Same-cluster upgrade recovery: bind unbound VERIFIED rows to THIS cluster only
-- after an administrator confirms the database was not restored from elsewhere.
CREATE OR REPLACE FUNCTION pg_slow_bind_local_snapshot_ownership(
    snapshot_ref text DEFAULT NULL
)
RETURNS bigint
LANGUAGE plpgsql
VOLATILE
SECURITY DEFINER
SET search_path FROM CURRENT
AS $$
DECLARE
    v_sysid bigint;
    v_id bigint;
    v_count bigint := 0;
BEGIN
    IF NOT (pg_slow_effective_is_superuser() OR pg_slow_is_snapshot_table_owner()) THEN
        RAISE EXCEPTION 'pg_slow_bind_local_snapshot_ownership: permission denied'
            USING ERRCODE = '42501';
    END IF;

    SELECT cs.system_identifier INTO v_sysid
    FROM pg_catalog.pg_control_system() AS cs;

    IF snapshot_ref IS NULL THEN
        UPDATE pg_slow_snapshot AS s
        SET ownership_system_identifier = v_sysid
        WHERE s.ownership_state = 'VERIFIED'
          AND s.created_by_oid IS NOT NULL
          AND s.ownership_system_identifier IS NULL;
        GET DIAGNOSTICS v_count = ROW_COUNT;
        RETURN v_count;
    END IF;

    v_id := pg_slow_resolve_snapshot(snapshot_ref);

    UPDATE pg_slow_snapshot AS s
    SET ownership_system_identifier = v_sysid
    WHERE s.snapshot_id = v_id
      AND s.ownership_state = 'VERIFIED'
      AND s.created_by_oid IS NOT NULL
      AND s.ownership_system_identifier IS NULL;

    GET DIAGNOSTICS v_count = ROW_COUNT;
    IF v_count = 0 THEN
        RAISE EXCEPTION
            'pg_slow_bind_local_snapshot_ownership: snapshot % is not an unbound VERIFIED row',
            v_id;
    END IF;
    RETURN v_count;
END;
$$;

COMMENT ON FUNCTION pg_slow_bind_local_snapshot_ownership(text) IS
    'Admin-only: after a confirmed same-cluster upgrade, bind ownership_system_identifier for unbound VERIFIED snapshots to this cluster. Does not alter historical cluster_system_identifier. Do not run after restore from another cluster without reviewing ownership.';

REVOKE ALL ON FUNCTION pg_slow_bind_local_snapshot_ownership(text) FROM PUBLIC;
-- No GRANT TO PUBLIC: extension owner / superuser execute by default as owner.

-- Capture sets both identifiers (management + historical)
CREATE OR REPLACE FUNCTION pg_slow_snapshot(
    snapshot_name text DEFAULT NULL,
    scope text DEFAULT 'current_database'
)
RETURNS bigint
LANGUAGE plpgsql
VOLATILE
SECURITY DEFINER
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
    v_stats_reset_after timestamptz;
    v_dealloc_after bigint;
    v_id bigint;
    v_count bigint;
    v_consistent boolean := true;
    v_notes text := NULL;
    v_has_stats_since boolean;
    v_actor oid;
    v_sysid bigint;
    v_pss regclass;
    v_pss_info regclass;
BEGIN
    v_actor := pg_slow_effective_role_oid();
    IF v_actor IS NULL THEN
        RAISE EXCEPTION 'pg_slow_snapshot: cannot resolve effective role';
    END IF;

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
            SELECT 1 FROM pg_slow_snapshot AS s WHERE s.snapshot_name = v_name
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

    SELECT s.system_identifier INTO v_sysid
    FROM pg_catalog.pg_control_system() AS s;

    v_pss := pg_slow_pss_regclass('pg_stat_statements');
    v_pss_info := pg_slow_pss_regclass('pg_stat_statements_info');

    v_has_stats_since := EXISTS (
        SELECT 1
        FROM pg_catalog.pg_attribute AS a
        WHERE a.attrelid = v_pss
          AND a.attname = 'stats_since'
          AND NOT a.attisdropped
    );

    v_start := clock_timestamp();

    EXECUTE format(
        'SELECT i.stats_reset, i.dealloc FROM %s AS i',
        v_pss_info
    ) INTO v_stats_reset, v_dealloc;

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
        created_by,
        created_by_oid,
        ownership_state,
        capture_consistent,
        capture_notes,
        cluster_system_identifier,
        ownership_system_identifier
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
        pg_slow_effective_role_name(),
        v_actor,
        'VERIFIED',
        true,
        NULL,
        v_sysid,
        v_sysid
    )
    RETURNING snapshot_id INTO v_id;

    IF v_has_stats_since THEN
        EXECUTE format($q$
            INSERT INTO pg_slow_snapshot_stmt (
                snapshot_id, dbid, userid, queryid, toplevel, query,
                calls, total_exec_time, total_plan_time, plans, rows,
                shared_blks_hit, shared_blks_read, shared_blks_dirtied, shared_blks_written,
                temp_blks_read, temp_blks_written, wal_records, wal_bytes,
                stats_since
            )
            SELECT
                $1, s.dbid, s.userid, s.queryid, s.toplevel,
                pg_slow_visible_query(s.userid, s.query),
                s.calls, s.total_exec_time, s.total_plan_time, s.plans, s.rows,
                s.shared_blks_hit, s.shared_blks_read, s.shared_blks_dirtied, s.shared_blks_written,
                s.temp_blks_read, s.temp_blks_written, s.wal_records, s.wal_bytes,
                s.stats_since
            FROM %s AS s
            WHERE s.queryid IS NOT NULL
              AND pg_slow_can_see_statement_query(s.userid)
              AND ($2 = 'all_databases' OR s.dbid = $3)
        $q$, v_pss)
        USING v_id, v_scope, v_dbid;
    ELSE
        EXECUTE format($q$
            INSERT INTO pg_slow_snapshot_stmt (
                snapshot_id, dbid, userid, queryid, toplevel, query,
                calls, total_exec_time, total_plan_time, plans, rows,
                shared_blks_hit, shared_blks_read, shared_blks_dirtied, shared_blks_written,
                temp_blks_read, temp_blks_written, wal_records, wal_bytes
            )
            SELECT
                $1, s.dbid, s.userid, s.queryid, s.toplevel,
                pg_slow_visible_query(s.userid, s.query),
                s.calls, s.total_exec_time, s.total_plan_time, s.plans, s.rows,
                s.shared_blks_hit, s.shared_blks_read, s.shared_blks_dirtied, s.shared_blks_written,
                s.temp_blks_read, s.temp_blks_written, s.wal_records, s.wal_bytes
            FROM %s AS s
            WHERE s.queryid IS NOT NULL
              AND pg_slow_can_see_statement_query(s.userid)
              AND ($2 = 'all_databases' OR s.dbid = $3)
        $q$, v_pss)
        USING v_id, v_scope, v_dbid;
    END IF;

    GET DIAGNOSTICS v_count = ROW_COUNT;
    v_end := clock_timestamp();

    EXECUTE format(
        'SELECT i.stats_reset, i.dealloc FROM %s AS i',
        v_pss_info
    ) INTO v_stats_reset_after, v_dealloc_after;

    IF v_stats_reset_after IS DISTINCT FROM v_stats_reset
       OR COALESCE(v_dealloc_after, 0) IS DISTINCT FROM COALESCE(v_dealloc, 0) THEN
        v_consistent := false;
        v_notes := format(
            'metadata changed during capture (reset %s→%s, dealloc %s→%s)',
            v_stats_reset, v_stats_reset_after, v_dealloc, v_dealloc_after
        );
        v_stats_reset := v_stats_reset_after;
        v_dealloc := v_dealloc_after;
    END IF;

    UPDATE pg_slow_snapshot
    SET captured_at_end = v_end,
        entry_count = v_count,
        stats_reset = v_stats_reset,
        dealloc = v_dealloc,
        capture_consistent = v_consistent,
        capture_notes = v_notes
    WHERE snapshot_id = v_id;

    RETURN v_id;
END;
$$;

COMMENT ON FUNCTION pg_slow_snapshot(text, text) IS
    'Capture snapshot for authorized writers; stores caller-visible identities/text; sets ownership and historical cluster bindings';

REVOKE ALL ON FUNCTION pg_slow_snapshot(text, text) FROM PUBLIC;

CREATE OR REPLACE FUNCTION pg_slow_delete_snapshot(snapshot_ref text)
RETURNS bigint
LANGUAGE plpgsql
VOLATILE
STRICT
SECURITY DEFINER
SET search_path FROM CURRENT
AS $$
DECLARE
    v_id bigint;
    v_owner_oid oid;
    v_state text;
    v_own_sysid bigint;
BEGIN
    v_id := pg_slow_resolve_snapshot(snapshot_ref);

    SELECT s.created_by_oid, s.ownership_state, s.ownership_system_identifier
    INTO v_owner_oid, v_state, v_own_sysid
    FROM pg_slow_snapshot AS s
    WHERE s.snapshot_id = v_id;

    IF NOT pg_slow_can_manage_snapshot_row(v_owner_oid, v_state, v_own_sysid) THEN
        RAISE EXCEPTION
            'pg_slow_delete_snapshot: permission denied for snapshot %',
            v_id
            USING ERRCODE = '42501';
    END IF;

    DELETE FROM pg_slow_snapshot AS s WHERE s.snapshot_id = v_id;
    RETURN v_id;
END;
$$;

REVOKE ALL ON FUNCTION pg_slow_delete_snapshot(text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION pg_slow_delete_snapshot(text) TO PUBLIC;

CREATE OR REPLACE FUNCTION pg_slow_prune_snapshots(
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
SECURITY DEFINER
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
        FROM pg_slow_snapshot AS sn
        WHERE pg_slow_can_manage_snapshot_row(
                  sn.created_by_oid, sn.ownership_state, sn.ownership_system_identifier
              )
        ORDER BY sn.snapshot_id DESC
        OFFSET keep_last
    ) AS s;

    IF dry_run THEN
        RETURN QUERY SELECT coalesce(cardinality(v_ids), 0)::bigint, v_ids, true;
        RETURN;
    END IF;

    IF cardinality(v_ids) > 0 THEN
        DELETE FROM pg_slow_snapshot AS sn WHERE sn.snapshot_id = ANY (v_ids);
        GET DIAGNOSTICS v_deleted = ROW_COUNT;
    END IF;

    RETURN QUERY SELECT v_deleted, v_ids, false;
END;
$$;

REVOKE ALL ON FUNCTION pg_slow_prune_snapshots(integer, boolean) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION pg_slow_prune_snapshots(integer, boolean) TO PUBLIC;

-- Delta: manage via ownership binding; compare via historical cluster_system_identifier
CREATE OR REPLACE FUNCTION pg_slow_delta(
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
SECURITY DEFINER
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
    v_capture_uncertain boolean := false;
    v_interval_uncertain boolean := false;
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

    SELECT * INTO v_start FROM pg_slow_snapshot AS s WHERE s.snapshot_id = v_start_id;
    SELECT * INTO v_end FROM pg_slow_snapshot AS s WHERE s.snapshot_id = v_end_id;

    IF NOT pg_slow_can_manage_snapshot_row(
               v_start.created_by_oid, v_start.ownership_state, v_start.ownership_system_identifier
           )
       OR NOT pg_slow_can_manage_snapshot_row(
               v_end.created_by_oid, v_end.ownership_state, v_end.ownership_system_identifier
           )
    THEN
        RAISE EXCEPTION 'pg_slow_delta: permission denied for snapshot pair'
            USING ERRCODE = '42501';
    END IF;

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

    IF v_start.cluster_system_identifier IS NOT NULL
       AND v_end.cluster_system_identifier IS NOT NULL
       AND v_start.cluster_system_identifier IS DISTINCT FROM v_end.cluster_system_identifier THEN
        RAISE EXCEPTION
            'pg_slow_delta: snapshots are from different clusters (system_identifier % vs %)',
            v_start.cluster_system_identifier, v_end.cluster_system_identifier;
    END IF;

    v_interval_seconds := EXTRACT(EPOCH FROM (v_end.captured_at_start - v_start.captured_at_start));
    IF v_interval_seconds < 0 THEN
        v_interval_seconds := 0;
    END IF;

    IF v_interval_seconds = 0 THEN
        v_interval_uncertain := true;
    END IF;
    IF v_end.captured_at_start < v_start.captured_at_end THEN
        v_interval_uncertain := true;
    END IF;

    IF v_start.stats_reset IS DISTINCT FROM v_end.stats_reset THEN
        v_global_reset := true;
    END IF;
    IF COALESCE(v_end.dealloc, 0) > COALESCE(v_start.dealloc, 0) THEN
        v_dealloc_increased := true;
    END IF;
    IF v_start.capture_consistent IS DISTINCT FROM TRUE
       OR v_end.capture_consistent IS DISTINCT FROM TRUE THEN
        v_capture_uncertain := true;
    END IF;
    -- Historical provenance missing ⇒ uncertain comparison (not VALID)
    IF v_start.cluster_system_identifier IS NULL
       OR v_end.cluster_system_identifier IS NULL THEN
        v_capture_uncertain := true;
    END IF;

    RETURN QUERY
    WITH
    flags AS (
        SELECT
            v_global_reset AS global_reset,
            v_dealloc_increased AS dealloc_increased,
            v_capture_uncertain AS capture_uncertain,
            v_interval_uncertain AS interval_uncertain,
            v_interval_seconds AS interval_seconds
    ),
    s AS (
        SELECT * FROM pg_slow_snapshot_stmt AS x WHERE x.snapshot_id = v_start_id
    ),
    e AS (
        SELECT * FROM pg_slow_snapshot_stmt AS x WHERE x.snapshot_id = v_end_id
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
            e.wal_bytes AS e_wb,
            s.stats_since AS s_stats_since,
            e.stats_since AS e_stats_since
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
                WHEN f.capture_uncertain THEN 'UNCERTAIN'
                WHEN f.interval_uncertain THEN 'UNCERTAIN'
                WHEN f.global_reset AND p.in_start AND p.in_end THEN 'COUNTER_RESET'
                WHEN f.global_reset AND p.in_end AND NOT p.in_start THEN 'UNCERTAIN'
                WHEN f.global_reset AND p.in_start AND NOT p.in_end THEN 'UNCERTAIN'
                WHEN p.in_end AND NOT p.in_start AND f.dealloc_increased
                     AND NOT (p.e_stats_since IS NOT NULL) THEN 'UNCERTAIN'
                WHEN p.in_start AND NOT p.in_end AND f.dealloc_increased
                     AND NOT (p.s_stats_since IS NOT NULL) THEN 'UNCERTAIN'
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
                WHEN p.in_start AND p.in_end
                     AND p.s_stats_since IS NOT NULL
                     AND p.e_stats_since IS NOT NULL
                     AND p.e_stats_since > p.s_stats_since
                    THEN 'COUNTER_RESET'
                WHEN p.in_start AND p.in_end
                     AND (p.s_stats_since IS NULL) IS DISTINCT FROM (p.e_stats_since IS NULL)
                    THEN 'UNCERTAIN'
                WHEN p.in_start AND p.in_end AND f.dealloc_increased
                     AND NOT (
                        p.s_stats_since IS NOT NULL
                        AND p.e_stats_since IS NOT NULL
                        AND p.s_stats_since IS NOT DISTINCT FROM p.e_stats_since
                     )
                    THEN 'UNCERTAIN'
                WHEN p.in_start AND p.in_end THEN 'VALID'
                ELSE 'INCOMPARABLE'
            END AS status,
            CASE WHEN p.in_start AND p.in_end THEN p.e_calls - p.s_calls END AS d_calls,
            CASE WHEN p.in_start AND p.in_end THEN p.e_exec - p.s_exec END AS d_exec,
            CASE WHEN p.in_start AND p.in_end THEN p.e_plan - p.s_plan END AS d_plan,
            CASE WHEN p.in_start AND p.in_end THEN p.e_plans - p.s_plans END AS d_plans,
            CASE WHEN p.in_start AND p.in_end THEN p.e_rows - p.s_rows END AS d_rows,
            CASE WHEN p.in_start AND p.in_end THEN p.e_hit - p.s_hit END AS d_hit,
            CASE WHEN p.in_start AND p.in_end THEN p.e_read - p.s_read END AS d_read,
            CASE WHEN p.in_start AND p.in_end THEN p.e_dirt - p.s_dirt END AS d_dirt,
            CASE WHEN p.in_start AND p.in_end THEN p.e_wrt - p.s_wrt END AS d_wrt,
            CASE WHEN p.in_start AND p.in_end THEN p.e_tr - p.s_tr END AS d_tr,
            CASE WHEN p.in_start AND p.in_end THEN p.e_tw - p.s_tw END AS d_tw,
            CASE WHEN p.in_start AND p.in_end THEN p.e_wr - p.s_wr END AS d_wr,
            CASE WHEN p.in_start AND p.in_end THEN p.e_wb - p.s_wb END AS d_wb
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
        CASE WHEN pg_slow_can_see_statement_query(c.userid) THEN c.queryid END,
        c.toplevel,
        pg_slow_visible_query(c.userid, c.query) AS query,
        c.status,
        CASE WHEN c.status = 'VALID' THEN c.d_calls END,
        CASE WHEN c.status = 'VALID' THEN c.d_exec END,
        CASE WHEN c.status = 'VALID' THEN c.d_plan END,
        CASE WHEN c.status = 'VALID' THEN c.d_plans END,
        CASE WHEN c.status = 'VALID' THEN c.d_rows END,
        CASE WHEN c.status = 'VALID' THEN c.d_hit END,
        CASE WHEN c.status = 'VALID' THEN c.d_read END,
        CASE WHEN c.status = 'VALID' THEN c.d_dirt END,
        CASE WHEN c.status = 'VALID' THEN c.d_wrt END,
        CASE WHEN c.status = 'VALID' THEN c.d_tr END,
        CASE WHEN c.status = 'VALID' THEN c.d_tw END,
        CASE WHEN c.status = 'VALID' THEN c.d_wr END,
        CASE WHEN c.status = 'VALID' THEN c.d_wb END,
        CASE WHEN c.status = 'VALID' AND c.d_calls > 0
             THEN c.d_exec / c.d_calls::double precision END,
        CASE WHEN c.status = 'VALID' AND c.d_plans > 0
             THEN c.d_plan / c.d_plans::double precision END,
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
        CASE WHEN c.status = 'VALID' THEN c.d_exec END DESC NULLS LAST,
        c.queryid,
        c.dbid,
        c.userid,
        c.toplevel
    LIMIT v_limit;
END;
$$;

COMMENT ON FUNCTION pg_slow_delta(text, text, integer) IS
    'DEFINER delta; management via ownership_system_identifier; historical compare uses cluster_system_identifier (NULL ⇒ UNCERTAIN)';

REVOKE ALL ON FUNCTION pg_slow_delta(text, text, integer) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION pg_slow_delta(text, text, integer) TO PUBLIC;

-- ---------------------------------------------------------------------------
-- BLOCKER-B: harden helpers reachable from DEFINER / RLS
-- ---------------------------------------------------------------------------

CREATE OR REPLACE FUNCTION pg_slow_effective_role_name()
RETURNS name
LANGUAGE sql
STABLE
PARALLEL SAFE
SET search_path TO pg_catalog, pg_temp
AS $$
    SELECT CASE
        WHEN COALESCE(pg_catalog.current_setting('role', true), 'none') <> 'none'
            THEN pg_catalog.current_setting('role', true)::name
        ELSE SESSION_USER
    END;
$$;

CREATE OR REPLACE FUNCTION pg_slow_effective_role_oid()
RETURNS oid
LANGUAGE sql
STABLE
PARALLEL SAFE
SET search_path TO pg_catalog, pg_temp
AS $$
    SELECT r.oid
    FROM pg_catalog.pg_roles AS r
    WHERE r.rolname = pg_slow_effective_role_name();
$$;

CREATE OR REPLACE FUNCTION pg_slow_effective_is_superuser()
RETURNS boolean
LANGUAGE sql
STABLE
PARALLEL SAFE
SET search_path TO pg_catalog, pg_temp
AS $$
    SELECT COALESCE(
        (SELECT r.rolsuper
         FROM pg_catalog.pg_roles AS r
         WHERE r.rolname = pg_slow_effective_role_name()),
        false
    );
$$;

CREATE OR REPLACE FUNCTION pg_slow_is_snapshot_table_owner()
RETURNS boolean
LANGUAGE sql
STABLE
PARALLEL SAFE
SET search_path TO pg_catalog, pg_temp
AS $$
    SELECT EXISTS (
        SELECT 1
        FROM pg_catalog.pg_class AS c
        JOIN pg_catalog.pg_roles AS r ON r.oid = c.relowner
        WHERE c.oid = 'pg_slow_snapshot'::regclass
          AND r.rolname = pg_slow_effective_role_name()
    );
$$;

CREATE OR REPLACE FUNCTION pg_slow_can_see_statement_query(stmt_userid oid)
RETURNS boolean
LANGUAGE sql
STABLE
PARALLEL SAFE
STRICT
SET search_path TO pg_catalog, pg_temp
AS $$
    SELECT pg_slow_effective_is_superuser()
        OR pg_catalog.pg_has_role(pg_slow_effective_role_name(), 'pg_read_all_stats', 'USAGE')
        OR stmt_userid IS NOT DISTINCT FROM pg_slow_effective_role_oid();
$$;

CREATE OR REPLACE FUNCTION pg_slow_visible_query(stmt_userid oid, query text)
RETURNS text
LANGUAGE sql
STABLE
PARALLEL SAFE
SET search_path TO pg_catalog, pg_temp
AS $$
    SELECT CASE
        WHEN pg_slow_can_see_statement_query(stmt_userid) THEN query
        ELSE NULL
    END;
$$;

CREATE OR REPLACE FUNCTION pg_slow_require_owner_write()
RETURNS trigger
LANGUAGE plpgsql
SET search_path TO pg_catalog, pg_temp
AS $$
BEGIN
    IF pg_catalog.current_setting('is_superuser', true) = 'on' THEN
        RETURN CASE WHEN TG_OP = 'DELETE' THEN OLD ELSE NEW END;
    END IF;
    IF EXISTS (
        SELECT 1
        FROM pg_catalog.pg_class AS c
        JOIN pg_catalog.pg_roles AS r ON r.oid = c.relowner
        WHERE c.oid = TG_RELID
          AND r.rolname = CURRENT_USER
    ) THEN
        RETURN CASE WHEN TG_OP = 'DELETE' THEN OLD ELSE NEW END;
    END IF;
    RAISE EXCEPTION
        'pg_slow: direct mutation of snapshot tables is not allowed; use pg_slow snapshot APIs'
        USING ERRCODE = '42501';
END;
$$;

-- Harden DEFINER entry points + auth helpers only (not all INVOKER diagnostics:
-- those must still resolve pg_stat_statements when it lives outside the ext schema).
DO $$
DECLARE
    nsp text;
    r record;
BEGIN
    SELECT quote_ident(n.nspname) INTO nsp
    FROM pg_catalog.pg_extension AS e
    JOIN pg_catalog.pg_namespace AS n ON n.oid = e.extnamespace
    WHERE e.extname = 'pg_slow';

    FOR r IN
        SELECT p.oid::regprocedure AS sig
        FROM pg_catalog.pg_proc AS p
        JOIN pg_catalog.pg_namespace AS n ON n.oid = p.pronamespace
        JOIN pg_catalog.pg_extension AS e ON e.extnamespace = n.oid AND e.extname = 'pg_slow'
        WHERE p.proname LIKE 'pg_slow%'
          AND (
              p.prosecdef
              OR p.proname IN (
                  'pg_slow_effective_role_name',
                  'pg_slow_effective_role_oid',
                  'pg_slow_effective_is_superuser',
                  'pg_slow_is_snapshot_table_owner',
                  'pg_slow_can_see_statement_query',
                  'pg_slow_visible_query',
                  'pg_slow_can_manage_snapshot_row',
                  'pg_slow_can_manage_snapshot',
                  'pg_slow_current_system_identifier',
                  'pg_slow_pss_regclass',
                  'pg_slow_current_role_oid',
                  'pg_slow_require_owner_write',
                  'pg_slow_snapshot_owner_guard',
                  'pg_slow_bind_local_snapshot_ownership'
              )
          )
    LOOP
        EXECUTE format(
            'ALTER FUNCTION %s SET search_path TO pg_catalog, %s, pg_temp',
            r.sig,
            nsp
        );
    END LOOP;
END;
$$;

-- ---------------------------------------------------------------------------
-- BLOCKER-C: document regressions semantics (no silent severity from INCOMPARABLE)
-- ---------------------------------------------------------------------------

COMMENT ON FUNCTION pg_slow_regressions(text, text, text, text, integer, integer, double precision, double precision) IS
    'Compare two intervals. LATENCY_*/VOLUME_*/impact only when comparison_status=VALID. On INCOMPARABLE, baseline_* / current_* rates may still reflect standalone VALID sides of each interval; they are not relative regression metrics and estimated_latency_impact_ms remains NULL.';
