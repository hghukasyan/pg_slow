# pg_slow benchmark index

- [0.9.0 RC smoke](RESULTS_0.9.0_smoke.json) (security/API release; methodology inherits 0.8.0)
- [0.8.0 performance hardening](RESULTS_0.8.0.md) / [JSON](RESULTS_0.8.0.json)
- [0.7.0 investigation baseline](RESULTS_0.7.0.md) / [JSON](BASELINE_0.7.0_results.json)

- [0.7.0 investigation benchmarks](RESULTS_0.7.0.md) / [JSON](RESULTS_0.7.0.json)
- [0.6.0 configuration](RESULTS_0.6.0.md)
- [0.5.0 structural](RESULTS_0.5.0.md)
- [0.4.0 contention](RESULTS_0.4.0.md)
- [0.3.0 snapshots](RESULTS_0.3.0.md)

# pg_slow 0.2.0 benchmark results

Generated: 2026-12-10T16:59:31Z

## Environment

- PostgreSQL: PostgreSQL 17.11 (Homebrew) on aarch64-apple-darwin25.6.0, compiled by Apple clang version 21.0.0 (clang-2100.1.1.101), 64-bit
- OS: Darwin 25.6.0 arm64
- Hardware: Apple M-series (sysctl machdep.cpu.brand_string)
- shared_buffers: 128MB
- max_connections: 100
- pg_stat_statements.max: 20000
- max_locks_per_transaction: 256
- Iterations per measurement: 31 (first discarded as warmup; median and p95 of remaining 30)
- Method: `EXPLAIN (ANALYZE, TIMING OFF, SUMMARY ON)` execution time of each function call
- Workload generator: `bench/run_bench.sh` creates uniquely named `slow_bench.t_N` relations and runs top-level `SELECT count(*)` against each

Actual tracked entry counts exceed the generation target because both `CREATE TABLE` and `SELECT` statements are recorded by `pg_stat_statements`. Reported timings use the measured actual counts below.

## Summary

| Generation target | Actual tracked entries | `pg_slow()` median / p95 (ms) | `pg_slow(...,'total')` median / p95 (ms) | `pg_slow_diagnose()` median / p95 (ms) | `pg_slow_summary()` median / p95 (ms) |
|---|---:|---:|---:|---:|---:|
| 100 | 205 | 0.877 / 0.987 | 2.026 / 2.347 | 2.401 / 3.078 | 1.808 / 2.266 |
| 1,000 | 2,005 | 2.918 / 3.782 | 4.946 / 5.199 | 4.774 / 6.590 | 3.827 / 4.695 |
| 5,000 | 10,005 | 30.285 / 55.105 | 45.008 / 82.167 | 28.905 / 61.123 | 26.893 / 56.189 |
| 10,000 | 19,005 | 50.867 / 90.903 | 85.710 / 119.511 | 74.325 / 103.971 | 53.873 / 88.402 |

## Reproduce

```sh
export PGHOST=... PGPORT=... PGDATABASE=...
# Ensure pg_stat_statements.max is large enough, then restart PostgreSQL if changed.
./bench/run_bench.sh 1000
```
