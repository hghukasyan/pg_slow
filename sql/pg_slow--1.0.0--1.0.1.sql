/* pg_slow--1.0.0--1.0.1.sql
 * Critical security and correctness hardening. Snapshots preserved.
 */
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
