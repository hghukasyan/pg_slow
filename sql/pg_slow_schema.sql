-- Non-default extension schema
CREATE EXTENSION IF NOT EXISTS pg_stat_statements;
DROP EXTENSION IF EXISTS pg_slow;
DROP SCHEMA IF EXISTS slow_ext CASCADE;
CREATE SCHEMA slow_ext;
CREATE EXTENSION pg_slow WITH SCHEMA slow_ext;

SELECT n.nspname AS ext_schema, e.extversion
FROM pg_extension e
JOIN pg_namespace n ON n.oid = e.extnamespace
WHERE e.extname = 'pg_slow';

SELECT count(*) >= 0 AS classic_in_schema
FROM slow_ext.pg_slow(5, 1);

SELECT count(*) >= 0 AS extended_in_schema
FROM slow_ext.pg_slow(5, 1, 'total', 'current_database');

SELECT tracked_entries >= 0 AS summary_in_schema
FROM slow_ext.pg_slow_summary();

SELECT slow_ext.pg_slow_snapshot('schema_snap') > 0 AS snap_in_schema;
SELECT slow_ext.pg_slow_delete_snapshot('schema_snap') > 0 AS deleted_schema_snap;

SELECT count(*) = 0 AS blocking_in_schema
FROM slow_ext.pg_slow_blocking();
SELECT count(*) = 1 AS incident_in_schema
FROM slow_ext.pg_slow_incident();
SELECT count(*) = 1 AS connections_in_schema
FROM slow_ext.pg_slow_connections();

SELECT count(*) = 1 AS structural_summary_in_schema
FROM slow_ext.pg_slow_structural_summary();
SELECT count(*) >= 0 AS indexes_in_schema
FROM slow_ext.pg_slow_indexes();

SELECT count(*) = 1 AS config_summary_in_schema
FROM slow_ext.pg_slow_config_summary();
SELECT count(*) >= 0 AS config_in_schema
FROM slow_ext.pg_slow_config();

SELECT count(*) >= 1 AS investigate_in_schema
FROM slow_ext.pg_slow_investigate();
SELECT count(*) = 1 AS investigation_summary_in_schema
FROM slow_ext.pg_slow_investigation_summary();
SELECT slow_ext.pg_slow_report() ? 'schema_version' AS report_in_schema;

DROP EXTENSION pg_slow;
DROP SCHEMA slow_ext;
