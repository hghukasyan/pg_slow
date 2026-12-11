-- Upgrade path through 1.0.2
CREATE EXTENSION IF NOT EXISTS pg_stat_statements;

-- Path A: 0.4.0 -> ... -> 1.0.2
CREATE EXTENSION pg_slow VERSION '0.4.0';
SELECT extversion AS v040 FROM pg_extension WHERE extname = 'pg_slow';
SELECT pg_slow_snapshot('up_102') > 0 AS snap_040;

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
SELECT pg_slow_report() ? 'schema_version' AS report_ok;
SELECT snapshot_count >= 1 AS snap_preserved FROM pg_slow_storage();
SELECT ownership_state = 'LEGACY_UNVERIFIED' AS legacy_marked
FROM pg_slow_snapshot WHERE snapshot_name = 'up_102';
SELECT created_by_oid IS NOT NULL AS owner_oid_present
FROM pg_slow_snapshot WHERE snapshot_name = 'up_102';
-- Table owner / superuser can still delete legacy rows
SELECT pg_slow_delete_snapshot('up_102') > 0 AS snap_deleted;

DROP EXTENSION pg_slow;

-- Path B: fresh 1.0.0 -> 1.0.2 (chains 1.0.1 then 1.0.2)
CREATE EXTENSION pg_slow VERSION '1.0.0';
SELECT extversion AS v100_fresh FROM pg_extension WHERE extname = 'pg_slow';
SELECT pg_slow_snapshot('pre_102') > 0 AS snap_pre;
ALTER EXTENSION pg_slow UPDATE TO '1.0.2';
SELECT extversion AS v102_from_100 FROM pg_extension WHERE extname = 'pg_slow';
SELECT snapshot_count >= 1 AS snap_intact FROM pg_slow_storage();
SELECT ownership_state = 'LEGACY_UNVERIFIED' AS oid_legacy_after_upgrade
FROM pg_slow_snapshot WHERE snapshot_name = 'pre_102';
SELECT count(*) >= 0 AS full_ok FROM pg_slow_investigate(mode := 'full', result_limit := 20);
SELECT pg_slow_delete_snapshot('pre_102') > 0 AS deleted_pre;

DROP EXTENSION pg_slow;

-- Path C: 1.0.1 -> 1.0.2
CREATE EXTENSION pg_slow VERSION '1.0.1';
SELECT extversion AS v101_fresh FROM pg_extension WHERE extname = 'pg_slow';
SELECT pg_slow_snapshot('from_101') > 0 AS snap_101;
ALTER EXTENSION pg_slow UPDATE TO '1.0.2';
SELECT extversion AS v102_from_101 FROM pg_extension WHERE extname = 'pg_slow';
SELECT ownership_state = 'LEGACY_UNVERIFIED' AS from_101_legacy
FROM pg_slow_snapshot WHERE snapshot_name = 'from_101';
SELECT NOT e.extrelocatable AS not_relocatable
FROM pg_extension e WHERE e.extname = 'pg_slow';
SELECT pg_slow_delete_snapshot('from_101') > 0 AS deleted_101;

DROP EXTENSION pg_slow;

-- Path D: chain from 0.3.0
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
SELECT extversion AS v102_from_030 FROM pg_extension WHERE extname = 'pg_slow';
SELECT count(*) >= 0 AS classic_ok FROM pg_slow(5,1);
SELECT count(*) = 1 AS summary_ok FROM pg_slow_investigation_summary();
SELECT pg_slow_visible_query(
    (SELECT oid FROM pg_roles WHERE rolname = current_user),
    'x'
) = 'x' AS visibility_helper_ok;

DROP EXTENSION pg_slow;
