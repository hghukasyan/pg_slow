-- Upgrade path through 1.0.3
CREATE EXTENSION IF NOT EXISTS pg_stat_statements;

-- Path A: 0.4.0 -> ... -> 1.0.3
CREATE EXTENSION pg_slow VERSION '0.4.0';
SELECT extversion AS v040 FROM pg_extension WHERE extname = 'pg_slow';
SELECT pg_slow_snapshot('up_103') > 0 AS snap_040;

ALTER EXTENSION pg_slow UPDATE TO '0.5.0';
SELECT extversion AS v050 FROM pg_extension WHERE extname = 'pg_slow';
SELECT count(*) = 1 AS structural_on_050 FROM pg_slow_structural_summary();

ALTER EXTENSION pg_slow UPDATE TO '0.6.0';
SELECT extversion AS v060 FROM pg_extension WHERE extname = 'pg_slow';
SELECT count(*) = 1 AS config_summary_ok FROM pg_slow_config_summary();

ALTER EXTENSION pg_slow UPDATE TO '0.7.0';
SELECT extversion AS v070 FROM pg_extension WHERE extname = 'pg_slow';
SELECT count(*) >= 1 AS investigate_ok FROM pg_slow_investigate();

ALTER EXTENSION pg_slow UPDATE TO '0.8.0';
SELECT extversion AS v080 FROM pg_extension WHERE extname = 'pg_slow';
SELECT count(*) = 1 AS inv_summary_ok FROM pg_slow_investigation_summary();

ALTER EXTENSION pg_slow UPDATE TO '0.9.0';
SELECT extversion AS v090 FROM pg_extension WHERE extname = 'pg_slow';

ALTER EXTENSION pg_slow UPDATE TO '1.0.0';
SELECT extversion AS v100 FROM pg_extension WHERE extname = 'pg_slow';

ALTER EXTENSION pg_slow UPDATE TO '1.0.1';
SELECT extversion AS v101 FROM pg_extension WHERE extname = 'pg_slow';

ALTER EXTENSION pg_slow UPDATE TO '1.0.2';
SELECT extversion AS v102 FROM pg_extension WHERE extname = 'pg_slow';

ALTER EXTENSION pg_slow UPDATE TO '1.0.3';
SELECT extversion AS v103 FROM pg_extension WHERE extname = 'pg_slow';
SELECT pg_slow_report() ? 'schema_version' AS report_ok;
SELECT snapshot_count >= 1 AS snap_preserved FROM pg_slow_storage();
SELECT ownership_state = 'LEGACY_UNVERIFIED' AS legacy_marked
FROM pg_slow_snapshot WHERE snapshot_name = 'up_103';
SELECT pg_slow_delete_snapshot('up_103') > 0 AS snap_deleted;

DROP EXTENSION pg_slow;

-- Path B: 1.0.2 -> 1.0.3 with ordinary writer ownership continuity
CREATE EXTENSION pg_slow VERSION '1.0.2';
SELECT extversion AS v102_fresh FROM pg_extension WHERE extname = 'pg_slow';
DO $$
BEGIN
    IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'pslow_upg_writer') THEN
        CREATE ROLE pslow_upg_writer LOGIN;
    END IF;
END $$;
GRANT SELECT ON pg_slow_snapshot TO pslow_upg_writer;
GRANT USAGE, SELECT ON SEQUENCE pg_slow_snapshot_snapshot_id_seq TO pslow_upg_writer;
GRANT EXECUTE ON FUNCTION pg_slow_snapshot(text, text) TO pslow_upg_writer;
GRANT EXECUTE ON FUNCTION pg_slow_delete_snapshot(text) TO pslow_upg_writer;
GRANT EXECUTE ON FUNCTION pg_slow_delta(text, text, integer) TO pslow_upg_writer;
SET ROLE pslow_upg_writer;
SELECT pg_slow_snapshot('from_102_a') > 0 AS snap_102_a;
SELECT pg_sleep(0.05);
SELECT pg_slow_snapshot('from_102_b') > 0 AS snap_102_b;
RESET ROLE;
ALTER EXTENSION pg_slow UPDATE TO '1.0.3';
SELECT extversion AS v103_from_102 FROM pg_extension WHERE extname = 'pg_slow';
SELECT count(*) = 0 AS write_gate_gone
FROM pg_catalog.pg_class c
JOIN pg_namespace n ON n.oid=c.relnamespace
JOIN pg_extension e ON e.extname='pg_slow' AND e.extnamespace=n.oid
WHERE c.relname='pg_slow_internal_write_gate';
SELECT snapshot_count >= 2 AS snap_preserved_102 FROM pg_slow_storage();
SELECT NOT has_function_privilege('public', 'pg_slow_snapshot(text,text)', 'EXECUTE')
    AS upgrade_public_no_snapshot_execute;
SELECT NOT has_table_privilege('public', 'pg_slow_snapshot_stmt', 'SELECT')
    AS upgrade_public_no_stmt_select;
-- After upgrade, ownership stays unbound (safe for restore); historical id not fabricated
SELECT bool_and(ownership_system_identifier IS NULL) AS ownership_unbound_after_upgrade,
       bool_and(cluster_system_identifier IS NULL) AS historical_sysid_not_fabricated
FROM pg_slow_snapshot WHERE snapshot_name LIKE 'from_102_%';
-- Writer cannot manage until admin binds local ownership (same-cluster recovery)
GRANT EXECUTE ON FUNCTION pg_slow_snapshot(text, text) TO pslow_upg_writer;
GRANT EXECUTE ON FUNCTION pg_slow_delete_snapshot(text) TO pslow_upg_writer;
GRANT EXECUTE ON FUNCTION pg_slow_delta(text, text, integer) TO pslow_upg_writer;
SET ROLE pslow_upg_writer;
SELECT count(*) = 0 AS writer_blocked_before_bind FROM pg_slow_snapshot;
RESET ROLE;
SELECT pg_slow_bind_local_snapshot_ownership(NULL) = 2 AS admin_bound_local_ownership;
SELECT bool_and(ownership_system_identifier IS NOT NULL) AS ownership_bound_after_admin
FROM pg_slow_snapshot WHERE snapshot_name LIKE 'from_102_%';
SET ROLE pslow_upg_writer;
SELECT count(*) = 2 AS writer_sees_own_after_bind FROM pg_slow_snapshot;
SELECT bool_and(status = 'UNCERTAIN') AS upgraded_compare_uncertain_without_hist_sysid
FROM pg_slow_delta('from_102_a', 'from_102_b', 20);
SELECT pg_slow_delete_snapshot('from_102_a') > 0
   AND pg_slow_delete_snapshot('from_102_b') > 0 AS writer_deleted_after_bind;
RESET ROLE;
-- Ambiguous LEGACY remains non-claimable; admin reassign restores manage
SET ROLE pslow_upg_writer;
SELECT pg_slow_snapshot('legacy_upg') > 0 AS legacy_cap;
RESET ROLE;
BEGIN;
SELECT set_config('pg_slow.reassign', '1', true);
UPDATE pg_slow_snapshot
SET ownership_state = 'LEGACY_UNVERIFIED',
    ownership_system_identifier = NULL
WHERE snapshot_name = 'legacy_upg';
COMMIT;
SET ROLE pslow_upg_writer;
DO $$
BEGIN
    BEGIN
        PERFORM pg_slow_delete_snapshot('legacy_upg');
        RAISE EXCEPTION 'legacy must not be claimable';
    EXCEPTION
        WHEN insufficient_privilege THEN NULL;
        WHEN OTHERS THEN
            IF SQLSTATE = '42501' OR SQLERRM ILIKE '%not found%' THEN NULL; ELSE RAISE; END IF;
    END;
END $$;
RESET ROLE;
SELECT pg_slow_reassign_snapshot_owner('legacy_upg', 'pslow_upg_writer') > 0 AS legacy_reassigned;
SET ROLE pslow_upg_writer;
SELECT ownership_state = 'VERIFIED'
   AND ownership_system_identifier IS NOT DISTINCT FROM pg_slow_current_system_identifier()
    AS legacy_recovered
FROM pg_slow_snapshot
WHERE snapshot_name = 'legacy_upg';
SELECT pg_slow_delete_snapshot('legacy_upg') > 0 AS legacy_deleted;
RESET ROLE;

DROP EXTENSION pg_slow;

-- Path C: chain from 0.3.0 to 1.0.3
CREATE EXTENSION pg_slow VERSION '0.3.0';
ALTER EXTENSION pg_slow UPDATE TO '0.4.0';
ALTER EXTENSION pg_slow UPDATE TO '0.5.0';
ALTER EXTENSION pg_slow UPDATE TO '0.6.0';
ALTER EXTENSION pg_slow UPDATE TO '0.7.0';
ALTER EXTENSION pg_slow UPDATE TO '0.8.0';
ALTER EXTENSION pg_slow UPDATE TO '0.9.0';
ALTER EXTENSION pg_slow UPDATE TO '1.0.0';
ALTER EXTENSION pg_slow UPDATE TO '1.0.1';
ALTER EXTENSION pg_slow UPDATE TO '1.0.2';
ALTER EXTENSION pg_slow UPDATE TO '1.0.3';
SELECT extversion AS v103_from_030 FROM pg_extension WHERE extname = 'pg_slow';
SELECT count(*) >= 0 AS classic_ok FROM pg_slow(5,1);
SELECT count(*) = 1 AS summary_ok FROM pg_slow_investigation_summary();

DROP EXTENSION pg_slow;

-- Fresh 1.0.3 ≡ upgraded ACL surface for snapshot EXECUTE / stmt SELECT
CREATE EXTENSION pg_slow VERSION '1.0.3';
SELECT NOT has_function_privilege('public', 'pg_slow_snapshot(text,text)', 'EXECUTE')
    AS fresh_public_no_snapshot_execute;
SELECT NOT has_table_privilege('public', 'pg_slow_snapshot_stmt', 'SELECT')
    AS fresh_public_no_stmt_select;
SELECT count(*) AS fresh_definer_count
FROM pg_proc p
JOIN pg_extension e ON e.extname = 'pg_slow' AND p.pronamespace = e.extnamespace
WHERE p.prosecdef AND p.proname LIKE 'pg_slow%';
DROP EXTENSION pg_slow;
