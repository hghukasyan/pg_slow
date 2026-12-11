-- Expanded permission matrix (installcheck-friendly)
CREATE EXTENSION IF NOT EXISTS pg_stat_statements;
CREATE EXTENSION pg_slow;

-- 1.0.2: narrowly scoped DEFINER lifecycle (snapshot/delete/prune/reassign/write-gate)
SELECT count(*) >= 5 AS has_scoped_security_definer
FROM pg_proc p
JOIN pg_extension e ON e.extname = 'pg_slow' AND p.pronamespace = e.extnamespace
WHERE p.prosecdef
  AND p.proname LIKE 'pg_slow%';

SELECT NOT has_table_privilege('public', 'pg_slow_snapshot', 'SELECT') AS snap_no_public;
SELECT NOT has_table_privilege('public', 'pg_slow_snapshot_stmt', 'SELECT') AS stmt_no_public;

-- Roles (avoid reserved pg_ prefix)
DO $$
BEGIN
    IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'pslow_app') THEN
        CREATE ROLE pslow_app LOGIN;
    END IF;
    IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'pslow_monitor') THEN
        CREATE ROLE pslow_monitor LOGIN;
    END IF;
END $$;

SET client_min_messages = warning;
GRANT pg_read_all_stats TO pslow_monitor;
GRANT pg_read_all_settings TO pslow_monitor;
RESET client_min_messages;

SELECT pg_slow_snapshot('perm_owner') > 0 AS owner_snap;

-- App without table grants cannot mutate
DO $$
BEGIN
    SET ROLE pslow_app;
    BEGIN
        PERFORM pg_slow_delete_snapshot('perm_owner');
        RAISE EXCEPTION 'should fail';
    EXCEPTION WHEN insufficient_privilege OR OTHERS THEN
        IF SQLSTATE = '42501' THEN NULL; ELSE RAISE; END IF;
    END;
    RESET ROLE;
END $$;
SELECT 'app_blocked_without_grants' AS app_gate;

-- Monitor with table grants still cannot delete foreign snapshot
GRANT SELECT, INSERT, UPDATE, DELETE ON pg_slow_snapshot, pg_slow_snapshot_stmt TO pslow_monitor;
GRANT USAGE, SELECT ON SEQUENCE pg_slow_snapshot_snapshot_id_seq TO pslow_monitor;
GRANT EXECUTE ON FUNCTION pg_slow_snapshot(text, text) TO pslow_monitor;

DO $$
BEGIN
    SET ROLE pslow_monitor;
    BEGIN
        PERFORM pg_slow_delete_snapshot('perm_owner');
        RAISE EXCEPTION 'non-owner should fail';
    EXCEPTION
        WHEN insufficient_privilege THEN
            NULL;
        WHEN OTHERS THEN
            IF SQLSTATE = '42501' OR SQLERRM ILIKE '%not found%' THEN
                NULL;
            ELSE
                RAISE;
            END IF;
    END;
    -- can capture own
    PERFORM pg_slow_snapshot('perm_monitor_own');
    PERFORM pg_slow_delete_snapshot('perm_monitor_own');
    RESET ROLE;
END $$;
SELECT 'monitor_ownership_ok' AS monitor_gate;

-- SET ROLE redacts foreign query text
SET ROLE pslow_app;
SELECT pg_slow_visible_query(0::oid, 'secret') IS NULL AS app_redacts_foreign;
RESET ROLE;

-- Read-only diagnostics in READ ONLY txn
BEGIN READ ONLY;
SELECT count(*) >= 0 AS inv_ro FROM pg_slow_investigate(result_limit := 3);
SELECT pg_slow_report(result_limit := 3) ? 'schema_version' AS report_ro;
ROLLBACK;

SELECT pg_slow_delete_snapshot('perm_owner') > 0 AS owner_cleanup;

REVOKE ALL ON TABLE pg_slow_snapshot, pg_slow_snapshot_stmt FROM pslow_monitor;
REVOKE ALL ON SEQUENCE pg_slow_snapshot_snapshot_id_seq FROM pslow_monitor;

DROP EXTENSION pg_slow;
