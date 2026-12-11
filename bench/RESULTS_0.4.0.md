# pg_slow 0.4.0 contention benchmarks

**Environment**

- PostgreSQL 17.11 (Homebrew), macOS darwin 25.6.0, Apple Silicon developer machine
- Methodology: `bench/run_contention_smoke.py` (psycopg2), real multi-session locks
- Throughput metric: server-side `sum(v)` deltas on a 200-row table (not a client counter)
- Date: 2026-12-10

Raw JSON: [`RESULTS_0.4.0.json`](RESULTS_0.4.0.json)

## Integration / stress scenarios

| Scenario | Result |
|---|---|
| Empty blocking graph | PASS |
| Row-level block, 3 waiters | PASS (1 root, 3 blocked) |
| Row-level block, 10 waiters | PASS (1 root, 10 blocked) |
| Table-level `ACCESS EXCLUSIVE` | PASS |
| Idle-in-transaction blocker | PASS (`IDLE_TRANSACTION_BLOCKER`) |
| Prepared transaction (PID 0) | PASS (`PREPARED_TRANSACTION_BLOCKER`) |

## Diagnostic latency (uncontended, ~6 sessions, n=25)

| API | median ms | p95 ms | p99 ms |
|---|---:|---:|---:|
| `pg_slow_blocking()` | 0.068 | 0.665 | 0.823 |
| `pg_slow_blocking_tree()` | 0.069 | 0.613 | 0.618 |
| `pg_slow_root_blockers()` | 0.112 | 0.509 | 1.077 |
| `pg_slow_transactions()` | 0.063 | 0.222 | 0.621 |
| `pg_slow_waits()` | 0.075 | 0.294 | 1.473 |
| `pg_slow_connections()` | 0.705 | 1.385 | 1.576 |
| `pg_slow_vacuum_horizon()` | 0.049 | 0.620 | 1.604 |
| `pg_slow_incident()` | 0.989 | 2.103 | 2.594 |

## Diagnostic latency (contended, ~15 sessions, ~29 blocking edges, n=15)

| API | median ms | p95 ms | p99 ms |
|---|---:|---:|---:|
| `pg_slow_blocking()` | 0.430 | 1.040 | 1.327 |
| `pg_slow_blocking_tree()` | 0.899 | 1.711 | 2.104 |
| `pg_slow_root_blockers()` | 0.897 | 1.617 | 1.944 |
| `pg_slow_transactions()` | 0.760 | 1.091 | 1.631 |
| `pg_slow_waits()` | 0.262 | 0.382 | 0.879 |
| `pg_slow_connections()` | 1.095 | 1.786 | 2.995 |
| `pg_slow_vacuum_horizon()` | 0.199 | 0.792 | 1.118 |
| `pg_slow_incident()` | 1.834 | 2.918 | 3.439 |

## Application throughput impact

4 workers, 5s windows, ordering without→with→with→without, ~3800–4000 `pg_slow_incident()` calls per “with” window (aggressive continuous poll — **not** a recommended production pattern).

| Mode | TPS (`sum(v)` / s) |
|---|---:|
| Without diagnostics (avg) | 54490.51 |
| With incident polling (avg) | 44736.73 |
| Delta | **-17.9%** |

Interpretation: sparse on-demand incident calls are appropriate; high-frequency polling of lock-manager-backed diagnostics has measurable cost.

## Cross-version smoke

| Version | Fresh 0.4.0 | Upgrade 0.3.0→0.4.0 |
|---|---|---|
| 14 (Docker) | PASS | PASS |
| 15 (Docker) | PASS | PASS |
| 16 (Docker) | PASS | PASS |
| 17 (local installcheck) | PASS | PASS |
| 18 (local installcheck) | PASS | PASS |
