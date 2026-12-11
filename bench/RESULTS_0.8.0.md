# pg_slow 0.8.0 performance results

Generated: 2026-12-10T23:56:00.566069+00:00
PostgreSQL: 17.11 (Homebrew)
Extension: 0.8.0

## Optimized medians (ms)

| API | median | p95 | rows |
|---|---:|---:|---:|
| `investigate_default` | 4.011 | 8.555 | 1 |
| `investigate_incident` | 3.803 | 6.245 | 1 |
| `investigate_workload` | 3.949 | 4.782 | 16 |
| `investigate_maintenance` | 5.953 | 9.132 | 1 |
| `investigate_configuration` | 65.57 | 69.452 | 22 |
| `investigate_full` | 68.366 | 69.44 | 32 |
| `investigation_summary` | 3.663 | 3.987 | 1 |
| `report` | 3.753 | 4.151 | 1 |
| `report_full` | 70.144 | 76.164 | 1 |
| `config_report_alone` | 61.674 | 65.724 | 21 |
| `root_blockers_alone` | 0.088 | 0.216 | 0 |

## Comparison vs 0.7.0 baseline

| API | baseline median | optimized median | Δ% | status |
|---|---:|---:|---:|---|
| `investigate_default` | 4.173 | 4.011 | -3.88 | UNCHANGED_WITHIN_VARIABILITY |
| `investigate_incident` | 4.419 | 3.803 | -13.94 | IMPROVED |
| `investigate_workload` | 4.092 | 3.949 | -3.49 | UNCHANGED_WITHIN_VARIABILITY |
| `investigate_maintenance` | 6.628 | 5.953 | -10.18 | IMPROVED |
| `investigate_configuration` | 66.678 | 65.57 | -1.66 | UNCHANGED_WITHIN_VARIABILITY |
| `investigate_full` | 69.48 | 68.366 | -1.6 | UNCHANGED_WITHIN_VARIABILITY |
| `investigation_summary` | 3.684 | 3.663 | -0.57 | UNCHANGED_WITHIN_VARIABILITY |
| `report` | 7.356 | 3.753 | -48.98 | IMPROVED |
| `report_full` | — | 70.144 | — | NEW |
| `config_report_alone` | 63.452 | 61.674 | -2.8 | UNCHANGED_WITHIN_VARIABILITY |
| `root_blockers_alone` | 0.083 | 0.088 | 6.02 | UNCHANGED_WITHIN_VARIABILITY |

Optimizations: single-pass `pg_slow_report`; single blocking-tree in `pg_slow_investigate`; bounded shared vacuum/statistics scans in `pg_slow_config_autovacuum` / `pg_slow_config_planner`; `pg_slow_config_report` child budgets follow `result_limit`.

Baseline environment snapshot: `bench/BASELINE_0.7.0_env.json` (if present) and `bench/BASELINE_0.7.0_results.json`.
