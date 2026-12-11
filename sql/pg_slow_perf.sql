-- Performance / correctness smoke for pg_slow 0.9.0
CREATE EXTENSION IF NOT EXISTS pg_stat_statements;
CREATE EXTENSION IF NOT EXISTS pg_slow;

SELECT extversion FROM pg_extension WHERE extname = 'pg_slow';

-- Modes remain callable
SELECT count(*) >= 1 AS incident_ok FROM pg_slow_investigate(mode := 'incident');
SELECT count(*) >= 0 AS workload_ok FROM pg_slow_investigate(mode := 'workload');
SELECT count(*) >= 0 AS maint_ok FROM pg_slow_investigate(mode := 'maintenance');
SELECT count(*) >= 0 AS config_ok FROM pg_slow_investigate(mode := 'configuration');
SELECT count(*) >= 0 AS full_ok FROM pg_slow_investigate(mode := 'full', result_limit := 30);

-- Report schema stable; single-pass still returns schema 1.0
SELECT (pg_slow_report()->>'schema_version') = '1.0' AS report_schema;
SELECT jsonb_typeof(pg_slow_report()->'findings') = 'array' AS findings_array;
SELECT (pg_slow_report()->'summary' ? 'overall_status') AS has_overall;

-- Summary never claims health
SELECT NOT (overall_status ILIKE '%HEALTHY%') AS not_health
FROM pg_slow_investigation_summary();

-- Config report still works after autovacuum/planner hardening
SELECT count(*) >= 0 AS config_report_ok FROM pg_slow_config_report(result_limit := 20);
SELECT count(*) >= 0 AS autovacuum_ok FROM pg_slow_config_autovacuum();
SELECT count(*) >= 0 AS planner_ok FROM pg_slow_config_planner();

-- No forbidden remediation language in investigation steps
SELECT count(*) FILTER (
    WHERE investigation_steps ILIKE '%pg_terminate_backend%'
       OR investigation_steps ILIKE '%ALTER SYSTEM%'
       OR investigation_steps ILIKE '%DROP INDEX%'
) = 0 AS no_destructive_steps
FROM pg_slow_investigate(mode := 'full', result_limit := 100);

-- Truncation flag present
SELECT bool_or(truncated IS NOT NULL) AS truncation_flag_present
FROM pg_slow_investigate(mode := 'full', result_limit := 3);
