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
