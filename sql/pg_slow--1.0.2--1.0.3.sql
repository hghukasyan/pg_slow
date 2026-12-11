/* Upgrade pg_slow 1.0.2 → 1.0.3 */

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
