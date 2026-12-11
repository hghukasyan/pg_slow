# Diagnostic identifier registry (v0.9.0)

Public finding `id` values from `pg_slow_investigate` / `pg_slow_report` and common module signals. Preserve these for v1.0.0 consumers unless a correctness issue forces a change.

## Investigation priorities

`CRITICAL`, `HIGH`, `MEDIUM`, `INFO`

## Observation statuses

`DIRECTLY_OBSERVED`, `SUPPORTED_HYPOTHESIS`, `PARTIAL_EVIDENCE`, `INCOMPARABLE`, `OBSERVATION_INCOMPLETE`, `INSUFFICIENT_EVIDENCE`

## Summary / empty

| ID | Meaning |
|---|---|
| `NO_SIGNIFICANT_SIGNAL_OBSERVED` | No findings met filters; **not** proof of health |

## Contention / sessions

| ID | Scope | Notes |
|---|---|---|
| `ROOT_BLOCKER_OBSERVED` | live | Direct blocking root |
| `IDLE_TRANSACTION_BLOCKING_WORKLOAD` | live | Idle-in-xact root |
| `LONG_RUNNING_TRANSACTION_BLOCKING_WORKLOAD` | live | Long xact root |
| `MULTI_LEVEL_BLOCKING_CHAIN` | live | Depth ≥ 2 |
| `LONG_RUNNING_TRANSACTION` | live | Non-root long xact |
| `VACUUM_HORIZON_RETENTION_CANDIDATE` | live | xmin/XID retention |
| `CONNECTION_CAPACITY_PRESSURE` | live | High util vs max_connections |
| `HIGH_IDLE_CONNECTION_SHARE` | live | Idle share observation |
| `IDLE_TRANSACTION_CONCENTRATION` | live | Idle-in-xact count |
| `ACTIVE_WAIT_CONCENTRATION` | live | Wait-event grouping |

## Workload / regressions

| ID | Scope | Notes |
|---|---|---|
| `HIGH_IMPACT_QUERY` | cumulative | total_exec_time dominance |
| `HIGH_TEMPORARY_BLOCK_ACTIVITY` | db stats | temp bytes/files |
| `HIGH_IMPACT_LATENCY_REGRESSION` | historical | mean latency |
| `WORKLOAD_VOLUME_INCREASE` | historical | calls up, not latency |
| `TEMPORARY_BLOCK_ACTIVITY_REGRESSION` | historical | |
| `WAL_GENERATION_REGRESSION` | historical | |
| `SHARED_BLOCK_READ_REGRESSION` | historical | not physical disk proof |
| `PLANNING_OVERHEAD_REGRESSION` | historical | |
| `QUERY_RESOURCE_REGRESSION` | historical | catch-all |
| `INCOMPARABLE_REGRESSION_WINDOW` | historical | reset/eviction/scope |
| `HISTORICAL_INTERVALS_NOT_SUPPLIED` | workload mode | incomplete |

## Maintenance / structural

| ID | Notes |
|---|---|
| `HIGH_TRANSACTION_ID_AGE` | |
| `HIGH_MULTIXACT_AGE` | |
| `VACUUM_THRESHOLD_EXCEEDED` | estimate |
| `MAINTENANCE_BACKLOG_CANDIDATE` | |
| `STRUCTURALLY_EQUIVALENT_INDEX_REVIEW` | not drop advice |
| `INVALID_INDEX_REQUIRES_REVIEW` | |
| `LARGE_LOW_USAGE_INDEX_REVIEW` | low usage ≠ unnecessary |
| `LOW_HOT_UPDATE_RATIO_WITH_HIGH_UPDATE_ACTIVITY` | fillfactor not auto-cause |
| `STATISTICS_FRESHNESS_REVIEW` | |

## Configuration / observability

Category signals from `pg_slow_config_*` (examples): `AUTOVACUUM_DISABLED`, `HIGH_PLANNING_OVERHEAD`, `PLANNER_METHOD_DISABLED`, `CONNECTION_CAPACITY_PRESSURE`, `TEMP_ACTIVITY_REQUIRES_MEMORY_REVIEW`, plus allowlisted parameter reviews. Config finding IDs are `CONFIG:<category>:<signal>` internally before normalization to `signal` as `finding_id` in investigate.

## Completeness

| ID | Notes |
|---|---|
| `MISSING_STATEMENT_STATISTICS` | PSS unavailable |
| `IO_TIMING_UNAVAILABLE` | track_io_timing off |
| `HISTORICAL_LIVE_INDEPENDENT` | full mode time-window caveat |

## Delta statuses

`VALID`, `NEW_ENTRY`, `MISSING_ENTRY`, `COUNTER_RESET`, `UNCERTAIN`, `INCOMPARABLE`
