# Performance methodology and results

Quantitative claims in the README refer to these artifacts. Do not treat shared CI runners as hardware benchmarks.

## Current verified evidence

| Artifact | Extension | PostgreSQL | Role |
|---|---|---|---|
| [`bench/results/RESULTS_0.8.0.json`](../bench/results/RESULTS_0.8.0.json) | 0.8.0 | 17.11 (Homebrew) | Primary latency matrix after single-pass report hardening |
| [`bench/results/BASELINE_0.7.0_results.json`](../bench/results/BASELINE_0.7.0_results.json) | 0.7.0 | 17.11 | Baseline for 0.8.0 comparison |
| [`bench/results/BASELINE_0.7.0_env.json`](../bench/results/BASELINE_0.7.0_env.json) | 0.7.0 | 17.11 | Environment metadata |
| [`bench/results/RESULTS_1.0.0_smoke.json`](../bench/results/RESULTS_1.0.0_smoke.json) | 1.0.0 | local smoke | Post-freeze smoke (no new performance claim vs 0.8.0) |

v1.0.x freezes the public API. Latency inherits the 0.8.0 single-pass report path. Later 1.0.x security patches do not claim new performance wins.

## Headline measurement (0.8.0 vs 0.7.0)

Quiet local cluster, PostgreSQL **17.11**, Apple silicon Homebrew build.

| API | 0.7.0 median (ms) | 0.8.0 median (ms) | Δ |
|---|---:|---:|---|
| `pg_slow_report()` | 7.356 | 3.753 | ≈ −49% |
| `pg_slow_investigate()` incident | 4.419 | 3.803 | modest |
| `pg_slow_investigate()` configuration / full | ~66–69 | ~65–68 | config-dominated |

Method: repeated `EXPLAIN (ANALYZE, TIMING OFF, SUMMARY ON)` timings; see JSON for iteration counts and environment.

## Reproduce

```sh
export PGHOST=... PGPORT=... PGDATABASE=...
./bench/run_bench.sh 1000                 # ranking scale
python3 bench/run_investigate_bench.py    # investigation / report matrix
```

Scripts accept `PGHOST` / `PGPORT` / `PGDATABASE` (or `DSN`). Do not hardcode machine-local paths in committed results.

## Guidance

- Prefer `incident` / `workload` for frequent checks.
- Do not poll `full` continuously.
- Configuration mode cost is dominated by config diagnostics, not ranking.
- These numbers are not “zero overhead” and are not a guarantee for production hardware.
