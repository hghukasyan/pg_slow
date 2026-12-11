-- Configuration diagnostics + false-positive checks for pg_slow 0.7.0
CREATE EXTENSION IF NOT EXISTS pg_stat_statements;
CREATE EXTENSION IF NOT EXISTS pg_slow;

SELECT extversion FROM pg_extension WHERE extname = 'pg_slow';

SELECT proname
FROM pg_proc p
JOIN pg_extension e ON e.extname = 'pg_slow' AND p.pronamespace = e.extnamespace
WHERE p.proname LIKE 'pg_slow_config%'
ORDER BY 1;

-- Invalid params
\set VERBOSITY terse
SELECT * FROM pg_slow_config(result_limit := 0);
SELECT * FROM pg_slow_config_memory(available_memory_bytes := -1);
SELECT * FROM pg_slow_config_memory(workload_class := 'NOPE');
SELECT * FROM pg_slow_config_report(min_priority := 'NOPE');
\set VERBOSITY default

-- Inventory shapes
SELECT count(*) >= 1 AS has_config_rows FROM pg_slow_config();
SELECT count(*) >= 1 AS has_changed_or_zero
FROM pg_slow_config(changed_from_default := true);

-- Sensitive / non-allowlisted params must not appear
SELECT count(*) = 0 AS no_password_params
FROM pg_slow_config()
WHERE name ILIKE '%password%' OR name ILIKE '%ssl_pass%';

-- Summary always one row; never claims optimal
SELECT count(*) = 1 AS summary_one FROM pg_slow_config_summary();
SELECT overall_status IN (
  'NO_SIGNIFICANT_SIGNAL_OBSERVED',
  'MEDIUM_PRIORITY_SIGNALS_OBSERVED',
  'HIGH_PRIORITY_SIGNALS_OBSERVED'
) AS summary_status_ok
FROM pg_slow_config_summary();
SELECT NOT (overall_status ILIKE '%OPTIMAL%') AS not_optimal_claim
FROM pg_slow_config_summary();

-- Hardware context optional
SELECT count(*) >= 1 AS memory_without_hw
FROM pg_slow_config_memory();
SELECT bool_or(signal = 'HOST_MEMORY_INFORMATION_UNAVAILABLE') AS host_ram_unknown
FROM pg_slow_config_memory();
SELECT count(*) >= 0 AS memory_with_hw
FROM pg_slow_config_memory(8::bigint * 1024 * 1024 * 1024, 4, 'OLTP');

-- effective_cache_size not described as allocated RAM
SELECT count(*) = 0 AS no_ecs_as_ram
FROM pg_slow_config_memory()
WHERE evidence ILIKE '%effective_cache_size%allocate%RAM%'
   OR investigations ILIKE '%effective_cache_size as PostgreSQL or OS memory%';
-- ensure the clarifying text exists when signal present
SELECT COALESCE((
  SELECT bool_or(investigations ILIKE '%does not allocate RAM%'
              OR investigations ILIKE '%not allocate%'
              OR evidence ILIKE '%does not allocate RAM%')
  FROM pg_slow_config_memory()
  WHERE parameter_name = 'effective_cache_size'
), true) AS ecs_clarified;

-- work_mem exposure is illustrative, not exact
SELECT COALESCE((
  SELECT bool_and(supporting_metric ILIKE '%NOT measured%'
               OR evidence ILIKE '%NOT exact%'
               OR evidence ILIKE '%Illustrative%')
  FROM pg_slow_config_memory()
  WHERE signal = 'CONCURRENT_MEMORY_EXPOSURE'
), true) AS work_mem_not_exact;

-- Category functions callable
SELECT count(*) >= 0 AS wal_ok FROM pg_slow_config_wal();
SELECT count(*) >= 0 AS ckpt_ok FROM pg_slow_config_checkpoints();
SELECT count(*) >= 0 AS conn_ok FROM pg_slow_config_connections();
SELECT count(*) >= 0 AS plan_ok FROM pg_slow_config_planner();
SELECT count(*) >= 0 AS par_ok FROM pg_slow_config_parallel();
SELECT count(*) >= 0 AS av_ok FROM pg_slow_config_autovacuum();
SELECT count(*) >= 0 AS io_ok FROM pg_slow_config_io();
SELECT count(*) >= 0 AS obs_ok FROM pg_slow_config_observability();
SELECT count(*) >= 0 AS cons_ok FROM pg_slow_config_consistency();
SELECT count(*) >= 0 AS report_ok FROM pg_slow_config_report();

-- IO timing unavailable should not claim zero latency
SELECT COALESCE((
  SELECT bool_and(evidence ILIKE '%not be reported as zero latency%'
               OR evidence ILIKE '%≠ zero latency%'
               OR evidence ILIKE '%Missing timing%')
  FROM pg_slow_config_io()
  WHERE signal = 'IO_TIMING_UNAVAILABLE'
), true) AS io_timing_not_zero_claim;

-- Idle connections are not called leaks
SELECT count(*) = 0 AS idle_not_called_leak
FROM pg_slow_config_connections()
WHERE evidence ILIKE '%connection leak%'
   OR investigations ILIKE '%is a connection leak%';

-- Disabled planner methods are INFO, not automatic root cause
SELECT COALESCE((
  SELECT bool_and(priority = 'INFO' AND evidence ILIKE '%not automatically the root cause%')
  FROM pg_slow_config_planner()
  WHERE signal = 'PLANNER_METHOD_DISABLED'
), true) AS disabled_methods_not_root_cause;

-- Session-level override visibility (local only)
SET work_mem = '16MB';
SELECT count(*) >= 1 AS sees_work_mem
FROM pg_slow_config(name_filter := 'work_mem');
RESET work_mem;

-- No mutation helpers
SELECT count(*) = 0 AS no_alter_system_wrappers
FROM pg_proc p
JOIN pg_extension e ON e.extname = 'pg_slow' AND p.pronamespace = e.extnamespace
WHERE p.proname ~* '(alter_system|reload_conf|pg_reload|restart)';

SELECT count(*) = 0 AS no_security_definer
FROM pg_proc p
JOIN pg_extension e ON e.extname = 'pg_slow' AND p.pronamespace = e.extnamespace
WHERE p.proname LIKE 'pg_slow_config%' AND p.prosecdef;

-- Backward compatibility
SELECT count(*) >= 0 AS classic_ok FROM pg_slow(5,1);
SELECT count(*) = 1 AS structural_summary_ok FROM pg_slow_structural_summary();
SELECT count(*) = 0 AS blocking_ok FROM pg_slow_blocking();
SELECT pg_slow_snapshot('cfg_snap') > 0 AS snap_ok;
SELECT pg_slow_delete_snapshot('cfg_snap') > 0 AS snap_del;
