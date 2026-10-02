# pg_slow

PostgreSQL performance diagnostics over [`pg_stat_statements`](https://www.postgresql.org/docs/current/pgstatstatements.html).

`pg_slow` is a SQL-only extension for PostgreSQL 14+. It ranks statements by selectable metrics, emits conservative diagnostic signals, and summarizes scoped workload impact. It does not run background workers, store history, rewrite queries, or invent index recommendations.

## Why total time matters

Mean latency alone is incomplete. A rare 8-second query can matter less than a 5 ms query executed millions of times. `pg_slow` emphasizes **total execution time share** within a chosen database scope, then adds supporting metrics (calls, buffers, temp blocks, WAL, planning) for investigation.

## Installation

### 1. Enable `pg_stat_statements`

```conf
shared_preload_libraries = 'pg_stat_statements'
```

Restart PostgreSQL after changing that setting.

### 2. Install extension files (PGXS)

```sh
make
sudo make install
```

`pg_config` must be on your `PATH` (or pass `PG_CONFIG=/path/to/pg_config`).

### 3. Create the extensions

```sql
CREATE EXTENSION pg_stat_statements;
CREATE EXTENSION pg_slow;
```

Non-default schema:

```sql
CREATE SCHEMA slow_ext;
CREATE EXTENSION pg_slow WITH SCHEMA slow_ext;
```

`pg_stat_statements` must remain resolvable via `search_path` (same requirement as querying it directly).

## Quick start

```sql
-- Classic API (unchanged from 0.1.0): all databases, rank by total time
SELECT * FROM pg_slow();
SELECT * FROM pg_slow(20, 5);

-- Extended ranking (defaults to current database)
SELECT * FROM pg_slow(20, 5, 'total');
SELECT * FROM pg_slow(20, 5, 'mean', 'current_database');
SELECT * FROM pg_slow(20, 5, 'io', 'all_databases');

-- Diagnostics
SELECT * FROM pg_slow_diagnose(10);

-- Workload summary
SELECT * FROM pg_slow_summary();
```

## Query ranking

### Classic API

```sql
pg_slow(result_limit integer DEFAULT 10, min_calls integer DEFAULT 5)
```

Preserves 0.1.0 behavior: scans **all databases**, ranks by total execution time, returns the compact column set.

### Extended API

```sql
pg_slow(
    result_limit integer,
    min_calls integer,
    rank_by text,
    scope text DEFAULT 'current_database'
)
```

`rank_by` values: `total`, `mean`, `max`, `calls`, `io`, `temp`, `wal`, `variance`, `planning`.

`scope` values: `current_database`, `all_databases`.

Workload percentages use the selected scope. Ordering is deterministic with tie-breakers `(metric, total_exec_time, calls, dbid, userid, queryid, toplevel)`.

### Example (from a local test workload)

```text
 query                                                      | calls | total_ms | mean_ms | time_share_percent | impact_score
------------------------------------------------------------+-------+----------+---------+--------------------+--------------
 SELECT count(*) FROM (SELECT pg_sleep($1) FROM sample_a) s |     5 |    155.2 |    31.0 |               73.9 | CRITICAL
 SELECT count(*) FROM (SELECT pg_sleep($1) FROM sample_b) s |     5 |     54.9 |    11.0 |               26.1 | CRITICAL
```

## Diagnostics

```sql
SELECT query, signals, observations, investigations
FROM pg_slow_diagnose(10, 5, 'current_database');
```

Example (illustrative, from the same local workload):

```text
 signals                 | investigations
-------------------------+--------------------------------------------------
 {HIGH_WORKLOAD_IMPACT}  | HIGH_WORKLOAD_IMPACT: this statement accounts...
```

A query may carry multiple signals. Signals are deterministic observations with documented thresholds; investigations suggest what to inspect, not what to conclude.

### Diagnostic signals and thresholds

| Signal | Threshold |
|---|---|
| `HIGH_WORKLOAD_IMPACT` | `time_share_percent >= 10` |
| `HIGH_MEAN_LATENCY` | `mean_exec_time_ms >= 1000` and `calls >= 5` |
| `HIGH_BLOCK_READS` | `shared_blks_read >= 10000`, or (`calls >= 5` and reads/call `>= 100`) |
| `LOW_SHARED_BUFFER_HIT_RATIO` | hit ratio `< 0.90` and `(hit+read) >= 1000` |
| `TEMP_BLOCK_ACTIVITY` | `(temp_blks_read + temp_blks_written) >= 100` |
| `HIGH_EXECUTION_FREQUENCY` | `calls >= 10000` |
| `HIGH_LATENCY_VARIABILITY` | `calls >= 30`, `mean > 0`, and `stddev >= mean` |
| `HIGH_WAL_GENERATION` | `wal_bytes >= 10485760` (10 MiB) |
| `HIGH_PLANNING_OVERHEAD` | `total_plan_time_ms >= 100` and `>= 20%` of total exec time |

Shared block reads are buffer-manager reads, not guaranteed physical disk I/O. Execution time is not CPU time.

Signals never assert that an index is required, that a sequential scan is wrong, that `work_mem` must change, or that a specific plan problem exists without plan evidence.

## Workload summary

```sql
SELECT * FROM pg_slow_summary('current_database');
```

Example (illustrative):

```text
 tracked_entries | total_calls | total_ms | weighted_mean_ms | top1 | top5 | top10
-----------------+-------------+----------+------------------+------+------+------
              10 |          18 |    224.5 |            12.47 | 69.1 | 98.7 |  100
```

`weighted_mean_exec_time_ms` is `sum(total_exec_time) / sum(calls)`, not the average of per-query means.

Cumulative execution time may exceed elapsed wall-clock time because statements can run concurrently. `stats_reset` is the `pg_stat_statements` reset timestamp; it is not a guarantee that every tracked statement was observed for the full interval since that time.

## Query identity

Each `pg_stat_statements` entry is identified by `(dbid, userid, queryid, toplevel)`.

`queryid` alone is **not** globally unique. Extended APIs expose `datname`, `userid`, and `toplevel` so rows are not accidentally merged across databases, users, or nested execution contexts.

## Metric definitions

| Metric | Meaning |
|---|---|
| `total_exec_time_ms` | Cumulative execution time (ms) |
| `mean_exec_time_ms` / `min` / `max` / `stddev` | Per-statement execution-time stats |
| `time_share_percent` | Share of scoped eligible total execution time |
| `shared_blks_*` | Shared buffer hits/reads/dirtied/written |
| `shared_blks_hit_ratio` | `hit / (hit + read)`; NULL when denominator is 0 |
| `temp_blks_*` | Temporary file block activity |
| `wal_bytes` / `wal_records` | WAL volume generated by the statement |
| `total_plan_time_ms` / `mean_plan_time_ms` | Planning time (0 when planning stats are disabled) |
| `*_per_call` | Counter divided by `calls` (NULL when `calls = 0`) |
| `impact_score` | CRITICAL ≥25%, HIGH ≥10%, MEDIUM ≥3%, else LOW |

Planning statistics and I/O timing depend on PostgreSQL configuration. Measured zeros cannot always be distinguished from disabled instrumentation.

## Required permissions

- Functions are `SECURITY INVOKER`.
- Execute is granted to `PUBLIC` on the public API functions.
- Visibility of query text follows PostgreSQL’s existing `pg_stat_statements` rules; `pg_slow` does not grant additional access to restricted text.
- No elevated privileges are required beyond those already needed to read `pg_stat_statements`.

## PostgreSQL compatibility

| Version | Status |
|---|---|
| 14 | Verified (`make installcheck` via Docker) |
| 15 | Verified (`make installcheck` via Docker) |
| 16 | Verified (`make installcheck` via Docker) |
| 17 | Verified (`make installcheck` locally) |
| 18 | Verified (`make installcheck` locally) |

## Configuration limitations

- Requires `shared_preload_libraries = 'pg_stat_statements'` (normally).
- Only statements tracked by `pg_stat_statements` are visible (`track`, `max`, `track_utility`, etc.).
- Planning metrics require planning tracking to be enabled in `pg_stat_statements`.
- I/O timing columns from `pg_stat_statements` remain 0 unless `track_io_timing` is on; `pg_slow` does not fabricate timings.

## Known limitations

- No historical snapshots or regression detection in v0.2.0.
- No automatic EXPLAIN, index advice, or query rewriting.
- Classic `pg_slow(limit, min_calls)` still aggregates across all databases for backward compatibility; use the extended API for current-database scope.
- Percentiles are not estimated from min/mean/max/stddev.
- Extension overhead grows with the number of tracked statements; see [`bench/RESULTS.md`](bench/RESULTS.md).

## Upgrade

From 0.1.0:

```sql
ALTER EXTENSION pg_slow UPDATE TO '0.2.0';
```

Existing `SELECT * FROM pg_slow();` and `SELECT * FROM pg_slow(limit, min_calls);` calls remain valid.

## Development

```sh
make
make install
make installcheck
```

Regression tests: `sql/pg_slow.sql`, `sql/pg_slow_upgrade.sql`, `sql/pg_slow_schema.sql`.

Benchmark:

```sh
./bench/run_bench.sh 1000
```

## License

Apache License 2.0. See [LICENSE](LICENSE).
