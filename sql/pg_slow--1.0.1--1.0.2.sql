/* Upgrade pg_slow 1.0.1 → 1.0.2 */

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
