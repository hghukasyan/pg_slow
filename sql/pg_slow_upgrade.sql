-- Upgrade path: 0.1.0 -> 0.2.0
CREATE EXTENSION IF NOT EXISTS pg_stat_statements;
CREATE EXTENSION pg_slow VERSION '0.1.0';

SELECT extversion AS installed_old
FROM pg_extension
WHERE extname = 'pg_slow';

-- Classic API works on 0.1.0
SELECT count(*) >= 0 AS classic_works_on_010
FROM pg_slow(5, 1);

ALTER EXTENSION pg_slow UPDATE TO '0.2.0';

SELECT extversion AS upgraded_to
FROM pg_extension
WHERE extname = 'pg_slow';

-- Classic signature preserved
SELECT count(*) >= 0 AS classic_works_after_upgrade
FROM pg_slow(5, 1);

-- New APIs available
SELECT count(*) >= 0 AS extended_works
FROM pg_slow(5, 1, 'total', 'current_database');

SELECT count(*) >= 0 AS diagnose_works
FROM pg_slow_diagnose(5, 1);

SELECT tracked_entries >= 0 AS summary_works
FROM pg_slow_summary();

DROP EXTENSION pg_slow;
