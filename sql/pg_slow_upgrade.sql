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

-- Path B: 1.0.2 -> 1.0.3
CREATE EXTENSION pg_slow VERSION '1.0.2';
SELECT extversion AS v102_fresh FROM pg_extension WHERE extname = 'pg_slow';
SELECT pg_slow_snapshot('from_102') > 0 AS snap_102;
ALTER EXTENSION pg_slow UPDATE TO '1.0.3';
SELECT extversion AS v103_from_102 FROM pg_extension WHERE extname = 'pg_slow';
SELECT count(*) = 0 AS write_gate_gone
FROM pg_catalog.pg_class c
JOIN pg_namespace n ON n.oid=c.relnamespace
JOIN pg_extension e ON e.extname='pg_slow' AND e.extnamespace=n.oid
WHERE c.relname='pg_slow_internal_write_gate';
SELECT snapshot_count >= 1 AS snap_preserved_102 FROM pg_slow_storage();
SELECT NOT has_function_privilege('public', 'pg_slow_snapshot(text,text)', 'EXECUTE')
    AS upgrade_public_no_snapshot_execute;
SELECT NOT has_table_privilege('public', 'pg_slow_snapshot_stmt', 'SELECT')
    AS upgrade_public_no_stmt_select;
SELECT pg_slow_delete_snapshot('from_102') > 0 AS deleted_102;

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
