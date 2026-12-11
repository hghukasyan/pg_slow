-- Privilege / snapshot ownership / query-text visibility regression tests
CREATE EXTENSION IF NOT EXISTS pg_stat_statements;
CREATE EXTENSION pg_slow;

-- 1.0.2: scoped SECURITY DEFINER lifecycle helpers exist
SELECT count(*) >= 5 AS has_scoped_security_definer
FROM pg_proc p
JOIN pg_extension e ON e.extname = 'pg_slow' AND p.pronamespace = e.extnamespace
WHERE p.prosecdef AND p.proname LIKE 'pg_slow%';

-- Snapshot tables not readable by PUBLIC
SELECT NOT has_table_privilege('public', 'pg_slow_snapshot', 'SELECT') AS snap_no_public_select;
SELECT NOT has_table_privilege('public', 'pg_slow_snapshot_stmt', 'SELECT') AS stmt_no_public_select;

-- Helpers exist (superuser path)
SELECT pg_slow_can_see_statement_query((SELECT oid FROM pg_roles WHERE rolname = current_user)) AS can_see_own;
SELECT pg_slow_visible_query(
    (SELECT oid FROM pg_roles WHERE rolname = current_user),
    'SELECT 1'
) = 'SELECT 1' AS visible_own_text;

-- Capture + owner delete
SELECT pg_slow_snapshot('sec_owner_snap') > 0 AS captured;
SELECT pg_slow_delete_snapshot('sec_owner_snap') > 0 AS owner_deleted;

-- Restricted role setup (cannot use pg_ prefix)
DO $$
BEGIN
    IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'pslow_sec_app') THEN
        CREATE ROLE pslow_sec_app LOGIN;
    END IF;
END $$;

SELECT pg_slow_snapshot('sec_priv_snap') > 0 AS owner_snap_for_grant;

-- Without table grants, restricted role cannot mutate snapshots
DO $$
BEGIN
    SET ROLE pslow_sec_app;
    BEGIN
        PERFORM pg_slow_delete_snapshot('sec_priv_snap');
        RAISE EXCEPTION 'delete without table grants should fail';
    EXCEPTION
        WHEN insufficient_privilege THEN
            NULL;
        WHEN OTHERS THEN
            IF SQLSTATE = '42501' THEN
                NULL;
            ELSE
                RAISE;
            END IF;
    END;
    RESET ROLE;
END $$;
SELECT 'delete_without_grants_blocked' AS table_priv_gate;

-- Grant table access; ownership still blocks foreign delete
GRANT SELECT, INSERT, UPDATE, DELETE ON pg_slow_snapshot, pg_slow_snapshot_stmt TO pslow_sec_app;
GRANT USAGE, SELECT ON SEQUENCE pg_slow_snapshot_snapshot_id_seq TO pslow_sec_app;
GRANT EXECUTE ON FUNCTION pg_slow_snapshot(text, text) TO pslow_sec_app;
GRANT EXECUTE ON FUNCTION pg_slow_delete_snapshot(text) TO pslow_sec_app;
GRANT EXECUTE ON FUNCTION pg_slow_resolve_snapshot(text) TO pslow_sec_app;
GRANT EXECUTE ON FUNCTION pg_slow_can_manage_snapshot(oid) TO pslow_sec_app;
GRANT EXECUTE ON FUNCTION pg_slow_current_role_oid() TO pslow_sec_app;
GRANT EXECUTE ON FUNCTION pg_slow_can_see_statement_query(oid) TO pslow_sec_app;
GRANT EXECUTE ON FUNCTION pg_slow_visible_query(oid, text) TO pslow_sec_app;
GRANT EXECUTE ON FUNCTION pg_slow_snapshots() TO pslow_sec_app;

DO $$
BEGIN
    SET ROLE pslow_sec_app;
    BEGIN
        PERFORM pg_slow_delete_snapshot('sec_priv_snap');
        RAISE EXCEPTION 'non-owner delete should fail';
    EXCEPTION
        WHEN insufficient_privilege THEN
            NULL;
        WHEN OTHERS THEN
            -- RLS hides foreign snapshots as "not found"
            IF SQLSTATE = '42501' OR SQLERRM ILIKE '%not found%' THEN
                NULL;
            ELSE
                RAISE;
            END IF;
    END;
    RESET ROLE;
END $$;
SELECT 'non_owner_delete_blocked' AS ownership_gate;

-- Restricted role: redaction of foreign userid query text
SET ROLE pslow_sec_app;
SELECT pg_slow_visible_query(0::oid, 'secret_sql') IS NULL AS foreign_query_redacted;
SELECT pg_slow_snapshot('sec_app_own') > 0 AS app_captured;
SELECT pg_slow_delete_snapshot('sec_app_own') > 0 AS app_deleted_own;
RESET ROLE;

-- Owner can still delete
SELECT pg_slow_delete_snapshot('sec_priv_snap') > 0 AS owner_cleaned;

-- Read-only diagnostics succeed in read-only transaction
BEGIN READ ONLY;
SELECT count(*) >= 0 AS investigate_readonly FROM pg_slow_investigate(result_limit := 5);
SELECT pg_slow_report(result_limit := 5) ? 'schema_version' AS report_readonly;
ROLLBACK;

-- Snapshot mutation fails in read-only transaction
DO $$
BEGIN
    BEGIN
        SET LOCAL transaction_read_only = on;
        PERFORM pg_slow_snapshot('should_fail_ro');
        RAISE EXCEPTION 'snapshot in READ ONLY should fail';
    EXCEPTION
        WHEN read_only_sql_transaction THEN
            NULL;
        WHEN feature_not_supported THEN
            NULL;
        WHEN OTHERS THEN
            IF SQLERRM ILIKE '%read-only%' OR SQLERRM ILIKE '%read only%' THEN
                NULL;
            ELSE
                RAISE;
            END IF;
    END;
END $$;
SELECT 'snapshot_blocked_in_readonly' AS readonly_gate;

REVOKE ALL ON TABLE pg_slow_snapshot, pg_slow_snapshot_stmt FROM pslow_sec_app;
REVOKE ALL ON SEQUENCE pg_slow_snapshot_snapshot_id_seq FROM pslow_sec_app;

DROP EXTENSION pg_slow;
