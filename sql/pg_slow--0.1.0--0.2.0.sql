/* pg_slow--0.1.0--0.2.0.sql (upgrade)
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

-- ---------------------------------------------------------------------------
-- Classic API (backward compatible with 0.1.0)
-- ---------------------------------------------------------------------------

CREATE OR REPLACE FUNCTION pg_slow(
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

CREATE OR REPLACE FUNCTION pg_slow(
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

CREATE OR REPLACE FUNCTION pg_slow_diagnose(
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

CREATE OR REPLACE FUNCTION pg_slow_summary(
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
