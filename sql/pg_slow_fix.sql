-- Adversarial / correctness tests for 1.0.1 (FIX-001..004)
CREATE EXTENSION IF NOT EXISTS pg_stat_statements;
DROP EXTENSION IF EXISTS pg_slow CASCADE;
CREATE EXTENSION pg_slow;

SELECT extversion = '1.0.1' AS is_101 FROM pg_extension WHERE extname = 'pg_slow';

-- Roles
DO $$
BEGIN
    IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'pslow_fix_a') THEN
        CREATE ROLE pslow_fix_a LOGIN;
    END IF;
    IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'pslow_fix_b') THEN
        CREATE ROLE pslow_fix_b LOGIN;
    END IF;
END $$;

SET client_min_messages = warning;
GRANT SELECT, INSERT, DELETE ON pg_slow_snapshot TO pslow_fix_a, pslow_fix_b;
GRANT SELECT, INSERT, DELETE ON pg_slow_snapshot_stmt TO pslow_fix_a, pslow_fix_b;
-- Intentionally no UPDATE on stmt (counter integrity)
GRANT UPDATE (captured_at_end, entry_count) ON pg_slow_snapshot TO pslow_fix_a, pslow_fix_b;
GRANT USAGE, SELECT ON SEQUENCE pg_slow_snapshot_snapshot_id_seq TO pslow_fix_a, pslow_fix_b;
RESET client_min_messages;

-- A captures
SET ROLE pslow_fix_a;
SELECT pg_slow_snapshot('fix_a1') > 0 AS a_captured;
RESET ROLE;

-- FIX-001: B cannot API-delete A's snapshot
DO $$
BEGIN
    SET ROLE pslow_fix_b;
    BEGIN
        PERFORM pg_slow_delete_snapshot('fix_a1');
        RAISE EXCEPTION 'api delete should fail';
    EXCEPTION
        WHEN insufficient_privilege THEN NULL;
        WHEN OTHERS THEN
            IF SQLSTATE = '42501' OR SQLERRM ILIKE '%not found%' THEN NULL; ELSE RAISE; END IF;
    END;
    RESET ROLE;
END $$;
SELECT 'api_delete_blocked' AS fix001_api;

-- FIX-001: B direct DELETE cannot remove A's snapshot
SET ROLE pslow_fix_b;
DELETE FROM pg_slow_snapshot WHERE snapshot_name = 'fix_a1';
SELECT count(*) = 0 AS b_sees_zero_rows_under_rls FROM pg_slow_snapshot WHERE snapshot_name = 'fix_a1';
-- Direct SELECT of A's query text blocked by RLS
SELECT count(*) = 0 AS no_foreign_stmt_visible
FROM pg_slow_snapshot_stmt s
JOIN pg_slow_snapshot h ON h.snapshot_id = s.snapshot_id
WHERE h.snapshot_name = 'fix_a1';
RESET ROLE;
SELECT count(*) = 1 AS still_present_for_owner FROM pg_slow_snapshot WHERE snapshot_name = 'fix_a1';

-- FIX-001: B cannot tamper A's counters even if UPDATE granted later
SET client_min_messages = warning;
GRANT UPDATE ON pg_slow_snapshot_stmt TO pslow_fix_b;
RESET client_min_messages;
SET ROLE pslow_fix_b;
UPDATE pg_slow_snapshot_stmt SET calls = calls + 999999
WHERE snapshot_id IN (SELECT snapshot_id FROM pg_slow_snapshot WHERE snapshot_name = 'fix_a1');
SELECT 'direct_update_rows' AS fix001_upd, count(*) AS updated_rows
FROM pg_slow_snapshot_stmt
WHERE snapshot_id IN (SELECT snapshot_id FROM pg_slow_snapshot WHERE snapshot_name = 'fix_a1');
RESET ROLE;

-- Owner can still delete
SET ROLE pslow_fix_a;
SELECT pg_slow_delete_snapshot('fix_a1') > 0 AS owner_delete_ok;
RESET ROLE;

-- FIX-002: role drop/recreate same name does not own orphaned snapshot
SET ROLE pslow_fix_a;
SELECT pg_slow_snapshot('fix_orphan') > 0 AS orphan_captured;
RESET ROLE;

CREATE TABLE pg_slow_fix002_old_oid AS
SELECT created_by_oid AS old_oid FROM pg_slow_snapshot WHERE snapshot_name = 'fix_orphan';
GRANT SELECT ON pg_slow_fix002_old_oid TO pslow_fix_a;

REASSIGN OWNED BY pslow_fix_a TO CURRENT_USER;
DROP OWNED BY pslow_fix_a;
DROP ROLE pslow_fix_a;
CREATE ROLE pslow_fix_a LOGIN;
SET client_min_messages = warning;
GRANT SELECT, INSERT, DELETE ON pg_slow_snapshot, pg_slow_snapshot_stmt TO pslow_fix_a;
GRANT UPDATE (captured_at_end, entry_count) ON pg_slow_snapshot TO pslow_fix_a;
GRANT USAGE, SELECT ON SEQUENCE pg_slow_snapshot_snapshot_id_seq TO pslow_fix_a;
GRANT SELECT ON pg_slow_fix002_old_oid TO pslow_fix_a;
RESET client_min_messages;

SET ROLE pslow_fix_a;
SELECT pg_slow_current_role_oid() IS DISTINCT FROM (SELECT old_oid FROM pg_slow_fix002_old_oid) AS new_oid_different;
DO $$
BEGIN
    BEGIN
        PERFORM pg_slow_delete_snapshot('fix_orphan');
        RAISE EXCEPTION 'recreated role must not own orphan';
    EXCEPTION
        WHEN insufficient_privilege THEN NULL;
        WHEN OTHERS THEN
            IF SQLSTATE = '42501' OR SQLERRM ILIKE '%not found%' THEN NULL; ELSE RAISE; END IF;
    END;
END $$;
SELECT 'name_reuse_denied' AS fix002;
RESET ROLE;
DROP TABLE pg_slow_fix002_old_oid;

-- Table owner / superuser cleans orphan
SELECT pg_slow_delete_snapshot('fix_orphan') > 0 AS orphan_cleaned_by_owner;

-- FIX-003: dealloc increase ⇒ UNCERTAIN for identities in both snapshots
-- Insert synthetic snapshots as table owner (superuser)
INSERT INTO pg_slow_snapshot (
    snapshot_id, snapshot_name, captured_at_start, captured_at_end, scope,
    dbid, datname, stats_reset, dealloc, entry_count, created_by, created_by_oid
) OVERRIDING SYSTEM VALUE VALUES
    (900001, 'fix_c_start', now() - interval '2 minutes', now() - interval '2 minutes',
     'current_database', (SELECT oid FROM pg_database WHERE datname = current_database()),
     current_database(), now() - interval '1 day', 1, 1, current_user, pg_slow_current_role_oid()),
    (900002, 'fix_c_end', now() - interval '1 minute', now() - interval '1 minute',
     'current_database', (SELECT oid FROM pg_database WHERE datname = current_database()),
     current_database(), now() - interval '1 day', 2, 1, current_user, pg_slow_current_role_oid());

INSERT INTO pg_slow_snapshot_stmt (
    snapshot_id, dbid, userid, queryid, toplevel, query,
    calls, total_exec_time, total_plan_time, plans, rows,
    shared_blks_hit, shared_blks_read, shared_blks_dirtied, shared_blks_written,
    temp_blks_read, temp_blks_written, wal_records, wal_bytes
) VALUES
    (900001, (SELECT oid FROM pg_database WHERE datname = current_database()), pg_slow_current_role_oid(),
     424242, true, 'SELECT 1', 10, 100, 20, 5, 10, 0,0,0,0,0,0,0,0),
    (900002, (SELECT oid FROM pg_database WHERE datname = current_database()), pg_slow_current_role_oid(),
     424242, true, 'SELECT 1', 25, 250, 50, 12, 25, 0,0,0,0,0,0,0,0);

SELECT status = 'UNCERTAIN' AS fix003_dealloc_uncertain,
       interval_mean_plan_time_ms IS NULL AS uncertain_no_mean
FROM pg_slow_delta('fix_c_start', 'fix_c_end', 10)
WHERE queryid = 424242;

-- FIX-004: without dealloc increase, plan mean uses delta_plans (50-20)/(12-5)=30/7
UPDATE pg_slow_snapshot SET dealloc = 1 WHERE snapshot_id = 900002;
SELECT status = 'VALID' AS fix004_valid,
       round(interval_mean_plan_time_ms::numeric, 6) = round((30.0/7.0)::numeric, 6) AS fix004_plan_per_plans,
       round(interval_mean_exec_time_ms::numeric, 6) = round((150.0/15.0)::numeric, 6) AS fix004_exec_per_calls
FROM pg_slow_delta('fix_c_start', 'fix_c_end', 10)
WHERE queryid = 424242;

SELECT pg_slow_delete_snapshot('fix_c_start') > 0 AND pg_slow_delete_snapshot('fix_c_end') > 0 AS fixtures_cleaned;

DROP EXTENSION pg_slow;
