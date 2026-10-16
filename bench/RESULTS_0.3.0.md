# pg_slow 0.3.0 benchmark results

## Environment

- PostgreSQL: PostgreSQL 17.11 (Homebrew) on aarch64-apple-darwin25.6.0, compiled by Apple clang version 21.0.0 (clang-2100.1.1.101), 64-bit
- pg_stat_statements: 1.11
- pg_slow: 0.3.0
- OS: Darwin arm64
- Iterations: 21 (first discarded; median/p95 of remaining)
- Method: EXPLAIN (ANALYZE, TIMING OFF, SUMMARY ON)
- Actual tracked entries: 405
- Note: host was disk-constrained; larger 5k/10k tracked-entry matrices were not re-measured in this pass.

## Function overhead

| API | median_ms | p95_ms |
|---|---:|---:|
| pg_slow_snapshot() | 3.861 | 4.484 |
| pg_slow_delta() | 3.456 | 3.884 |
| pg_slow_regressions() | 8.596 | 8.976 |
| pg_slow_compare_summary() | 13.365 | 14.279 |
| pg_slow_storage() | 0.934 | 1.245 |
| pg_slow() | 1.147 | 1.231 |

## Storage growth

| snapshots | snapshot_count | statement_rows | total_bytes | pretty |
|---:|---:|---:|---:|---|
| 10 | 10 | 4150 | 3915776 | 3824 kB |
| 50 | 50 | 20850 | 9469952 | 9248 kB |
| 100 | 100 | 41800 | 20537344 | 20 MB |
