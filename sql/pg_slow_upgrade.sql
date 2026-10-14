-- Upgrade path: 0.1.0 -> 0.2.0 -> 0.3.0 and direct 0.2.0 -> 0.3.0
CREATE EXTENSION IF NOT EXISTS pg_stat_statements;

-- Path A: 0.1.0 -> 0.2.0 -> 0.3.0
CREATE EXTENSION pg_slow VERSION '0.1.0';
SELECT extversion AS v010 FROM pg_extension WHERE extname = 'pg_slow';
SELECT count(*) >= 0 AS classic_on_010 FROM pg_slow(5, 1);

ALTER EXTENSION pg_slow UPDATE TO '0.2.0';
SELECT extversion AS v020 FROM pg_extension WHERE extname = 'pg_slow';
SELECT count(*) >= 0 AS extended_on_020
FROM pg_slow(5, 1, 'total', 'current_database');

ALTER EXTENSION pg_slow UPDATE TO '0.3.0';
SELECT extversion AS v030_from_chain FROM pg_extension WHERE extname = 'pg_slow';
SELECT pg_slow_snapshot('upgrade_chain_snap') > 0 AS snap_after_chain;
SELECT pg_slow_delete_snapshot('upgrade_chain_snap') > 0 AS deleted_chain_snap;

DROP EXTENSION pg_slow;

-- Path B: fresh 0.2.0 -> 0.3.0
CREATE EXTENSION pg_slow VERSION '0.2.0';
SELECT extversion AS v020_fresh FROM pg_extension WHERE extname = 'pg_slow';
ALTER EXTENSION pg_slow UPDATE TO '0.3.0';
SELECT extversion AS v030_from_020 FROM pg_extension WHERE extname = 'pg_slow';
SELECT count(*) >= 0 AS classic_after_020_upgrade FROM pg_slow(5, 1);
SELECT snapshot_count >= 0 AS storage_ok FROM pg_slow_storage();

DROP EXTENSION pg_slow;
