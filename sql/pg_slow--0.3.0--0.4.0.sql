/* pg_slow--0.3.0--0.4.0.sql
 *
 * Upgrade from 0.3.0 to 0.4.0: add live contention diagnostics.
 * Existing tables and APIs are preserved unchanged.
 */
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
