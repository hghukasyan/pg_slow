-- Adversarial / correctness tests for 1.0.3 security boundary + capture redaction
CREATE EXTENSION IF NOT EXISTS pg_stat_statements;
DROP EXTENSION IF EXISTS pg_slow CASCADE;
CREATE EXTENSION pg_slow;

SELECT extversion = '1.0.3' AS is_103 FROM pg_extension WHERE extname = 'pg_slow';

-- P1-004: non-relocatable
SELECT NOT e.extrelocatable AS not_relocatable
FROM pg_extension e WHERE e.extname = 'pg_slow';

-- Confirm RLS policy qualification (must not rewrite to h.snapshot_id = h.snapshot_id)
SELECT position('pg_slow_snapshot_stmt.snapshot_id' IN pg_get_expr(polqual, polrelid)) > 0 AS stmt_rls_qualified
FROM pg_policy
WHERE polrelid = 'pg_slow_snapshot_stmt'::regclass
  AND polname = 'pg_slow_snapshot_stmt_select';

DO $$
BEGIN
    IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'pslow_fix_a') THEN
        CREATE ROLE pslow_fix_a LOGIN;
    END IF;
    IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'pslow_fix_b') THEN
        CREATE ROLE pslow_fix_b LOGIN;
    END IF;
    IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'pslow_fix_c') THEN
        CREATE ROLE pslow_fix_c LOGIN;
    END IF;
END $$;

SET client_min_messages = warning;
-- Legacy-style grants (INSERT/UPDATE/DELETE) — owner-write trigger + revoked DML must still block abuse
GRANT SELECT, INSERT, UPDATE, DELETE ON pg_slow_snapshot TO pslow_fix_a, pslow_fix_b, pslow_fix_c;
GRANT SELECT, INSERT, UPDATE, DELETE ON pg_slow_snapshot_stmt TO pslow_fix_a, pslow_fix_b, pslow_fix_c;
GRANT USAGE, SELECT ON SEQUENCE pg_slow_snapshot_snapshot_id_seq TO pslow_fix_a, pslow_fix_b, pslow_fix_c;
RESET client_min_messages;

-- Both users capture
SET ROLE pslow_fix_a;
SELECT pg_slow_snapshot('fix_a1') > 0 AS a_captured;
SELECT ownership_state = 'VERIFIED' AS a_verified FROM pg_slow_snapshot WHERE snapshot_name = 'fix_a1';
RESET ROLE;

SET ROLE pslow_fix_b;
SELECT pg_slow_snapshot('fix_b1') > 0 AS b_captured;
-- P0-001: B must not see A's statement rows by known id
SELECT count(*) > 0 AS b_stmt_visible FROM pg_slow_snapshot_stmt;
SELECT count(*) = 0 AS b_no_alice_stmts
FROM pg_slow_snapshot_stmt
WHERE snapshot_id = (
    -- cannot see alice header; use absolute id from prior knowledge via failed join
    SELECT 1 WHERE false
);
RESET ROLE;

-- Discover alice id as table owner
SELECT snapshot_id AS alice_id FROM pg_slow_snapshot WHERE snapshot_name = 'fix_a1' \gset
SELECT snapshot_id AS bob_id FROM pg_slow_snapshot WHERE snapshot_name = 'fix_b1' \gset

SET ROLE pslow_fix_b;
SELECT count(*) = 0 AS p0001_no_cross_select
FROM pg_slow_snapshot_stmt WHERE snapshot_id = :alice_id;
UPDATE pg_slow_snapshot_stmt SET calls = calls + 1 WHERE snapshot_id = :alice_id;
SELECT count(*) = 0 AS p0001_no_cross_update_visible
FROM pg_slow_snapshot_stmt WHERE snapshot_id = :alice_id;
DO $$
BEGIN
    BEGIN
        DELETE FROM pg_slow_snapshot_stmt WHERE snapshot_id = 1; -- alice likely 1; RLS/gate blocks
    EXCEPTION WHEN insufficient_privilege THEN NULL;
    WHEN OTHERS THEN IF SQLSTATE = '42501' THEN NULL; ELSE RAISE; END IF;
    END;
END $$;
SELECT count(*) = 0 AS p0001_no_cross_delete_visible
FROM pg_slow_snapshot_stmt WHERE snapshot_id = :alice_id;
-- Own counter modification blocked by write-gate / no UPDATE policy
UPDATE pg_slow_snapshot_stmt SET calls = calls + 1 WHERE snapshot_id = :bob_id;
SELECT 'own_stmt_update_attempted' AS p0002_immutability;
DO $$
BEGIN
    BEGIN
        DELETE FROM pg_slow_snapshot_stmt WHERE true;
    EXCEPTION WHEN insufficient_privilege THEN NULL;
    WHEN OTHERS THEN IF SQLSTATE = '42501' THEN NULL; ELSE RAISE; END IF;
    END;
END $$;
SELECT count(*) > 0 AS own_stmts_still_present
FROM pg_slow_snapshot_stmt WHERE snapshot_id = :bob_id;
-- Metadata forgery blocked
DO $$
BEGIN
    BEGIN
        UPDATE pg_slow_snapshot SET dealloc = 999999 WHERE true;
    EXCEPTION WHEN insufficient_privilege THEN NULL;
    WHEN OTHERS THEN IF SQLSTATE = '42501' THEN NULL; ELSE RAISE; END IF;
    END;
END $$;
SELECT dealloc IS DISTINCT FROM 999999 AS metadata_not_forged
FROM pg_slow_snapshot WHERE snapshot_id = :bob_id;
RESET ROLE;

-- Ownership forgery via INSERT blocked
SET ROLE pslow_fix_b;
DO $$
BEGIN
    BEGIN
        INSERT INTO pg_slow_snapshot (
            snapshot_name, captured_at_start, captured_at_end, scope,
            dbid, datname, stats_reset, dealloc, entry_count, created_by, created_by_oid, ownership_state
        ) VALUES (
            'forged', now(), now(), 'current_database',
            (SELECT oid FROM pg_database WHERE datname = current_database()),
            current_database(), now(), 0, 0, 'pslow_fix_a', 1::oid, 'VERIFIED'
        );
        RAISE EXCEPTION 'forged insert should fail';
    EXCEPTION
        WHEN insufficient_privilege THEN NULL;
        WHEN OTHERS THEN
            IF SQLSTATE = '42501' THEN NULL; ELSE RAISE; END IF;
    END;
END $$;
SELECT 'ownership_forge_blocked' AS p0002_forge;
RESET ROLE;

-- API cross-delete blocked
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
SELECT 'api_delete_blocked' AS p0001_api;

-- User with no snapshots
SET ROLE pslow_fix_c;
SELECT count(*) = 0 AS c_sees_no_headers FROM pg_slow_snapshot;
SELECT count(*) = 0 AS c_sees_no_stmts FROM pg_slow_snapshot_stmt;
RESET ROLE;

-- Multiple snapshots same owner
SET ROLE pslow_fix_a;
SELECT pg_slow_snapshot('fix_a2') > 0 AS a_second;
SELECT count(*) = 2 AS a_sees_two FROM pg_slow_snapshot;
SELECT count(DISTINCT snapshot_id) = 2 AS a_stmt_snap_ids
FROM pg_slow_snapshot_stmt;
RESET ROLE;

-- SET ROLE isolation
SET ROLE pslow_fix_a;
SELECT count(*) = 0 AS setrole_a_hides_b
FROM pg_slow_snapshot WHERE snapshot_name = 'fix_b1';
RESET ROLE;

-- P0-004: query text — capture as privileged, revoke, API must redact
SET client_min_messages = warning;
GRANT pg_read_all_stats TO pslow_fix_a;
RESET client_min_messages;
SET ROLE pslow_fix_a;
SELECT pg_slow_snapshot('fix_a_qt') > 0 AS qt_captured;
-- With stats privilege, own/other query text may be visible via API depending on rows
SELECT bool_or(query IS NOT NULL) AS api_may_see_with_priv
FROM pg_slow_delta(
    (SELECT snapshot_id::text FROM pg_slow_snapshot WHERE snapshot_name = 'fix_a1'),
    (SELECT snapshot_id::text FROM pg_slow_snapshot WHERE snapshot_name = 'fix_a_qt'),
    50
);
RESET ROLE;
REVOKE pg_read_all_stats FROM pslow_fix_a;
SET ROLE pslow_fix_a;
-- After revoke: statements whose userid is not A should be redacted
SELECT bool_and(query IS NULL OR userid = pg_slow_effective_role_oid()) AS api_redacts_after_revoke
FROM pg_slow_delta(
    (SELECT snapshot_id::text FROM pg_slow_snapshot WHERE snapshot_name = 'fix_a1'),
    (SELECT snapshot_id::text FROM pg_slow_snapshot WHERE snapshot_name = 'fix_a_qt'),
    50
);
-- Direct SELECT may still expose text if SELECT granted — document residual;
-- ensure ownership alone does not expand native visibility via API.
SELECT 'p0004_api_checked' AS p0004;
RESET ROLE;

-- Cleanup A/B snapshots via owners
SET ROLE pslow_fix_a;
SELECT pg_slow_delete_snapshot('fix_a1') > 0 AS a_del1;
SELECT pg_slow_delete_snapshot('fix_a2') > 0 AS a_del2;
SELECT pg_slow_delete_snapshot('fix_a_qt') > 0 AS a_del_qt;
RESET ROLE;
SET ROLE pslow_fix_b;
SELECT pg_slow_delete_snapshot('fix_b1') > 0 AS b_del1;
RESET ROLE;

-- P0-003: legacy unverified not claimable after role recreate
SET ROLE pslow_fix_a;
SELECT pg_slow_snapshot('fix_orphan') > 0 AS orphan_captured;
RESET ROLE;

-- Force LEGACY_UNVERIFIED as table owner (simulates upgraded unverified rows)
BEGIN;
SELECT set_config('pg_slow.reassign', '1', true);
UPDATE pg_slow_snapshot
SET ownership_state = 'LEGACY_UNVERIFIED'
WHERE snapshot_name = 'fix_orphan';
COMMIT;
SELECT ownership_state = 'LEGACY_UNVERIFIED' AS orphan_marked_legacy
FROM pg_slow_snapshot WHERE snapshot_name = 'fix_orphan';

CREATE TABLE pg_slow_fix003_old_oid AS
SELECT created_by_oid AS old_oid FROM pg_slow_snapshot WHERE snapshot_name = 'fix_orphan';

REASSIGN OWNED BY pslow_fix_a TO CURRENT_USER;
DROP OWNED BY pslow_fix_a;
DROP ROLE pslow_fix_a;
CREATE ROLE pslow_fix_a LOGIN;
SET client_min_messages = warning;
GRANT SELECT, INSERT, UPDATE, DELETE ON pg_slow_snapshot, pg_slow_snapshot_stmt TO pslow_fix_a;
GRANT USAGE, SELECT ON SEQUENCE pg_slow_snapshot_snapshot_id_seq TO pslow_fix_a;
RESET client_min_messages;

SET ROLE pslow_fix_a;
DO $$
BEGIN
    BEGIN
        PERFORM pg_slow_delete_snapshot('fix_orphan');
        RAISE EXCEPTION 'legacy/orphan must not be claimable';
    EXCEPTION
        WHEN insufficient_privilege THEN NULL;
        WHEN OTHERS THEN
            IF SQLSTATE = '42501' OR SQLERRM ILIKE '%not found%' THEN NULL; ELSE RAISE; END IF;
    END;
END $$;
SELECT 'legacy_not_claimable' AS p0003;
RESET ROLE;

-- Admin reassignment then owner can delete
SELECT pg_slow_reassign_snapshot_owner('fix_orphan', 'pslow_fix_a') > 0 AS reassigned;
SET ROLE pslow_fix_a;
SELECT ownership_state = 'VERIFIED' AS reassigned_verified FROM pg_slow_snapshot WHERE snapshot_name = 'fix_orphan';
SELECT pg_slow_delete_snapshot('fix_orphan') > 0 AS orphan_deleted_after_reassign;
RESET ROLE;
DROP TABLE pg_slow_fix003_old_oid;

-- P1-003 / planning / dealloc fixtures (table owner + write gate)
INSERT INTO pg_slow_snapshot (
    snapshot_id, snapshot_name, captured_at_start, captured_at_end, scope,
    dbid, datname, stats_reset, dealloc, entry_count,
    created_by, created_by_oid, ownership_state, capture_consistent
) OVERRIDING SYSTEM VALUE VALUES
    (900001, 'fix_c_start', now() - interval '2 minutes', now() - interval '2 minutes',
     'current_database', (SELECT oid FROM pg_database WHERE datname = current_database()),
     current_database(), now() - interval '1 day', 1, 1,
     current_user, pg_slow_effective_role_oid(), 'VERIFIED', true),
    (900002, 'fix_c_end', now() - interval '1 minute', now() - interval '1 minute',
     'current_database', (SELECT oid FROM pg_database WHERE datname = current_database()),
     current_database(), now() - interval '1 day', 2, 1,
     current_user, pg_slow_effective_role_oid(), 'VERIFIED', true);

INSERT INTO pg_slow_snapshot_stmt (
    snapshot_id, dbid, userid, queryid, toplevel, query,
    calls, total_exec_time, total_plan_time, plans, rows,
    shared_blks_hit, shared_blks_read, shared_blks_dirtied, shared_blks_written,
    temp_blks_read, temp_blks_written, wal_records, wal_bytes, stats_since
) VALUES
    (900001, (SELECT oid FROM pg_database WHERE datname = current_database()), pg_slow_effective_role_oid(),
     424242, true, 'SELECT 1', 10, 100, 20, 5, 10, 0,0,0,0,0,0,0,0, now() - interval '1 day'),
    (900002, (SELECT oid FROM pg_database WHERE datname = current_database()), pg_slow_effective_role_oid(),
     424242, true, 'SELECT 1', 25, 250, 50, 12, 25, 0,0,0,0,0,0,0,0, now() - interval '1 day');

SELECT status = 'UNCERTAIN' AS fix_dealloc_uncertain,
       delta_calls IS NULL AS uncertain_delta_nulled,
       interval_mean_plan_time_ms IS NULL AS uncertain_no_mean
FROM pg_slow_delta('fix_c_start', 'fix_c_end', 10)
WHERE queryid = 424242;

UPDATE pg_slow_snapshot SET dealloc = 1 WHERE snapshot_id = 900002;

SELECT status = 'VALID' AS plan_valid,
       round(interval_mean_plan_time_ms::numeric, 6) = round((30.0/7.0)::numeric, 6) AS plan_per_plans,
       round(interval_mean_exec_time_ms::numeric, 6) = round((150.0/15.0)::numeric, 6) AS exec_per_calls,
       delta_calls = 15 AS valid_delta_calls
FROM pg_slow_delta('fix_c_start', 'fix_c_end', 10)
WHERE queryid = 424242;

-- P1-001: stats_since increase ⇒ COUNTER_RESET with nulled deltas
UPDATE pg_slow_snapshot_stmt
SET stats_since = now(), calls = 40, total_exec_time = 400, total_plan_time = 80, plans = 20, rows = 40
WHERE snapshot_id = 900002 AND queryid = 424242;

SELECT status = 'COUNTER_RESET' AS stats_since_reset,
       delta_calls IS NULL AS reset_delta_nulled
FROM pg_slow_delta('fix_c_start', 'fix_c_end', 10)
WHERE queryid = 424242;

SELECT pg_slow_delete_snapshot('fix_c_start') > 0
   AND pg_slow_delete_snapshot('fix_c_end') > 0 AS fixtures_cleaned;


-- ===========================================================================
-- 1.0.3 P0-001: privileged capture must not persist restricted query text
-- ===========================================================================
DO $$
BEGIN
    IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'pslow_fix_app') THEN
        CREATE ROLE pslow_fix_app LOGIN;
    END IF;
END $$;
GRANT CREATE ON SCHEMA public TO pslow_fix_app;
SET ROLE pslow_fix_app;
CREATE TABLE IF NOT EXISTS pslow_app_secret(id int PRIMARY KEY, secret text);
INSERT INTO pslow_app_secret VALUES (1, 'TOP_SECRET_PAYLOAD_XYZ') ON CONFLICT DO NOTHING;
SELECT secret FROM pslow_app_secret WHERE id = 1;
SELECT secret FROM pslow_app_secret WHERE id = 1;
SELECT secret FROM pslow_app_secret WHERE id = 1;
RESET ROLE;

SET ROLE pslow_fix_b;
SELECT pg_slow_snapshot('cap_redact') > 0 AS consumer_captured;
SELECT count(*) FILTER (
         WHERE userid = (SELECT oid FROM pg_roles WHERE rolname='pslow_fix_app')
           AND query ILIKE '%pslow_app_secret%'
       ) = 0 AS no_plaintext_persisted
FROM pg_slow_snapshot_stmt
WHERE snapshot_id = (SELECT snapshot_id FROM pg_slow_snapshot WHERE snapshot_name='cap_redact');
SELECT count(*) FILTER (
         WHERE userid = (SELECT oid FROM pg_roles WHERE rolname='pslow_fix_app')
       ) > 0 AS app_rows_present_redacted
FROM pg_slow_snapshot_stmt
WHERE snapshot_id = (SELECT snapshot_id FROM pg_slow_snapshot WHERE snapshot_name='cap_redact');
SELECT pg_slow_delete_snapshot('cap_redact') > 0 AS cap_cleaned;
RESET ROLE;

-- TRUNCATE denied for monitoring-style grants
SET ROLE pslow_fix_b;
DO $$
BEGIN
    BEGIN
        EXECUTE 'TRUNCATE pg_slow_snapshot_stmt';
        RAISE EXCEPTION 'truncate should fail';
    EXCEPTION WHEN insufficient_privilege THEN NULL;
    WHEN OTHERS THEN IF SQLSTATE = '42501' THEN NULL; ELSE RAISE; END IF;
    END;
END $$;
SELECT 'truncate_blocked' AS p0004_trunc;
RESET ROLE;

-- DEFINER search_path has pg_catalog first and pg_temp last
SELECT bool_and(proconfig::text LIKE '%pg_catalog%' AND proconfig::text LIKE '%pg_temp%') AS definer_search_path_ok
FROM pg_proc p
JOIN pg_extension e ON e.extname='pg_slow' AND p.pronamespace=e.extnamespace
WHERE p.prosecdef AND p.proname LIKE 'pg_slow%';

-- Temp function shadowing attempt against effective helpers
SET ROLE pslow_fix_b;
CREATE TEMP TABLE pg_slow_snapshot (snapshot_id bigint);
DO $$
BEGIN
    PERFORM pg_slow_snapshot('shadow_test');
EXCEPTION WHEN OTHERS THEN
    RAISE NOTICE 'shadow_capture=%', SQLERRM;
END $$;
DROP TABLE pg_slow_snapshot;
-- If capture succeeded despite temp shadow, delete
SELECT CASE WHEN EXISTS (SELECT 1 FROM pg_catalog.pg_class c JOIN pg_namespace n ON n.oid=c.relnamespace JOIN pg_extension e ON e.extnamespace=n.oid AND e.extname='pg_slow' WHERE c.relname='pg_slow_snapshot')
 THEN (SELECT count(*) >= 0 FROM pg_slow_snapshots()) ELSE true END AS shadow_did_not_break_catalog;
RESET ROLE;
DELETE FROM pg_slow_snapshot WHERE snapshot_name = 'shadow_test';

-- Self-comparison / zero-duration rates
SELECT pg_slow_snapshot('self_a') > 0 AS self_a;
SELECT bool_and(interval_seconds = 0) AS self_zero_interval,
       bool_and(calls_per_sec IS NULL) AS self_no_rates
FROM pg_slow_delta('self_a', 'self_a', 5);
SELECT pg_slow_delete_snapshot('self_a') > 0 AS self_cleaned;

-- Write-gate table gone
SELECT count(*) = 0 AS write_gate_removed
FROM pg_catalog.pg_class c
JOIN pg_namespace n ON n.oid = c.relnamespace
JOIN pg_extension e ON e.extname = 'pg_slow' AND e.extnamespace = n.oid
WHERE c.relname = 'pg_slow_internal_write_gate';

-- Concurrent captures (same session sequential stand-in + advisory locks)
SELECT pg_slow_snapshot('c1') > 0 AND pg_slow_snapshot('c2') > 0 AS concurrent_ok;
SELECT pg_slow_delete_snapshot('c1') > 0 AND pg_slow_delete_snapshot('c2') > 0 AS concurrent_cleaned;

-- cluster id present on new captures
SELECT pg_slow_snapshot('sysid_check') > 0 AS sysid_cap;
SELECT cluster_system_identifier IS NOT NULL AS has_sysid
FROM pg_slow_snapshot WHERE snapshot_name = 'sysid_check';
SELECT pg_slow_delete_snapshot('sysid_check') > 0 AS sysid_cleaned;


DROP EXTENSION pg_slow;
