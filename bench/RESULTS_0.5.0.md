# pg_slow 0.5.0 structural benchmarks

**Environment:** PostgreSQL 17.11 (Homebrew), macOS darwin 25.6.0, Apple Silicon  
**Method:** `bench/run_structural_bench.py` — synthetic schemas, 3 indexes/table target, n=9 iterations  
**Raw JSON:** [`RESULTS_0.5.0.json`](RESULTS_0.5.0.json)

## Schema sizes measured

| Requested tables | Physical indexes | Foreign keys | Build seconds |
|---:|---:|---:|---:|
| 100 | 303 | 100 | (see JSON) |
| 500 | 1519 | 500 | (see JSON) |

1,000 / 5,000 / 10,000 table sizes: **UNVERIFIED** locally (procedure reproducible via `--tables`).

## Latency (median / p95 ms)

### 100 tables

| API | median | p95 | rows |
|---|---:|---:|---:|
| `pg_slow_indexes` | 8.4 | 14.2 | 303 |
| `pg_slow_duplicate_indexes` | 3.7 | 5.9 | 101 |
| `pg_slow_structural` | 273.2 | 399.7 | 100 |
| `pg_slow_structural_summary` | 29.5 | 33.7 | 1 |

### 500 tables

| API | median | p95 | rows |
|---|---:|---:|---:|
| `pg_slow_indexes` | 22.1 | 33.9 | 1519 |
| `pg_slow_duplicate_indexes` | 18.8 | 22.1 | 509 |
| `pg_slow_structural` | 96.3 | 105.1 | 102 |
| `pg_slow_structural_summary` | 109.0 | 115.3 | 1 |

Notes: `pg_slow_structural` aggregates multiple diagnostics and is intentionally heavier; first-size runs may include cache warmup effects. Duplicate comparisons are restricted to same-relation pairs.

## Compatibility smoke

| Version | Fresh 0.5.0 | Upgrade 0.4.0→0.5.0 |
|---|---|---|
| 14 Docker | PASS | PASS |
| 15 Docker | PASS | PASS |
| 16 Docker | PASS | PASS |
| 17 installcheck | PASS | PASS |
| 18 installcheck | PASS | PASS |
