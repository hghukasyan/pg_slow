# pg_slow 0.7.0 investigation benchmarks

Generated: 2026-12-10T23:55:43.995041+00:00
PostgreSQL: 17.11 (Homebrew)
Extension: 0.8.0

## Environment

- Tracked statements: 214
- Client sessions: 1
- User relations: 2
- Iterations/sample: 21

## Results (ms)

| API | median | p95 | p99 | rows |
|---|---:|---:|---:|---:|
| `investigate_default` | 3.789 | 7.782 | 11.514 | 1 |
| `investigate_incident` | 3.759 | 6.035 | 7.693 | 1 |
| `investigate_workload` | 3.695 | 3.961 | 5.085 | 12 |
| `investigate_maintenance` | 5.836 | 8.789 | 12.276 | 1 |
| `investigate_configuration` | 65.142 | 66.188 | 69.512 | 22 |
| `investigate_full` | 69.365 | 77.749 | 93.471 | 32 |
| `investigation_summary` | 3.607 | 3.924 | 4.285 | 1 |
| `report` | 3.739 | 4.183 | 4.448 | 1 |
| `root_blockers_alone` | 0.095 | 0.277 | 0.632 | 0 |
| `config_report_alone` | 60.916 | 62.168 | 62.372 | 21 |

## Application overhead (sparse)

- Baseline loops / 1.5s: 28095
- With sparse investigate / 1.5s: 3541
- Relative delta: -87.4%

Unified investigation collects mode-scoped evidence; full mode is explicitly opt-in.
