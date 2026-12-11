# pg_slow 0.6.0 configuration benchmarks

**Environment:** PostgreSQL 17.11 (Homebrew), macOS, Apple Silicon  
**Raw JSON:** [`RESULTS_0.6.0.json`](RESULTS_0.6.0.json)

## Diagnostic latency (n=15, low-activity DB)

| API | median ms | p95 ms | p99 ms |
|---|---:|---:|---:|
| `pg_slow_config_summary` | 85.4 | 91.9 | 97.3 |
| `pg_slow_config_report` | 81.8 | 88.2 | 94.9 |

Individual category functions are typically faster; summary/report aggregate multiple evidence sources.

## Throughput impact

3 workers updating a 100-row table for 3s windows:

| Mode | TPS |
|---|---:|
| Without diagnostics | 38415 |
| With `pg_slow_config_summary()` polling (~8 calls/s) | 23108 |
| Delta | **-39.9%** |

Interpretation: configuration reports are heavier than single-category calls because they union many diagnostics. Use on demand, not as a high-frequency poller.

## Compatibility

| Version | Fresh 0.6.0 | Upgrade 0.5.0→0.6.0 |
|---|---|---|
| 14 Docker | PASS | PASS |
| 15 Docker | PASS | PASS |
| 16 Docker | PASS | PASS |
| 17 installcheck | PASS | PASS |
| 18 installcheck | PASS | PASS |
