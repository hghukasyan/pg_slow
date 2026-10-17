# pg_slow

PostgreSQL performance diagnostics over [`pg_stat_statements`](https://www.postgresql.org/docs/current/pgstatstatements.html).

`pg_slow` is a SQL-only extension for PostgreSQL 14+. It ranks statements, emits conservative diagnostic signals, captures **manual** workload snapshots, and compares independent intervals for regressions. It does not run background workers, schedule jobs, rewrite queries, or invent index recommendations.

## Why cumulative averages are not enough

Mean latency from a single cumulative snapshot mixes old and new behavior. Interval analysis subtracts additive counters between two snapshots:

```text
interval_mean_exec_time = delta_total_exec_time / delta_calls
```

Never subtract cumulative means, minima, maxima, or standard deviations. Workload volume (calls/sec) and latency must be separated: twice the traffic with unchanged mean latency is not a latency regression.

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

## Quick start

```sql
SELECT * FROM pg_slow();                          -- classic ranking
SELECT * FROM pg_slow(20, 5, 'total');            -- scoped ranking
SELECT * FROM pg_slow_diagnose(10);
SELECT * FROM pg_slow_summary();

SELECT pg_slow_snapshot('before');
-- run workload
SELECT pg_slow_snapshot('after');
SELECT * FROM pg_slow_delta('before', 'after');
```

## Snapshot workflow (regression detection)

1. Capture baseline start  
2. Run representative workload  
3. Capture baseline end  
4. Deploy / optimize  
5. Capture current start  
6. Run a comparable workload  
7. Capture current end  
8. Compare intervals  
9. Investigate high-impact changes  
10. Prune old snapshots  

```sql
SELECT pg_slow_snapshot('base_start');
-- baseline workload
SELECT pg_slow_snapshot('base_end');

-- deploy change

SELECT pg_slow_snapshot('curr_start');
-- current workload
SELECT pg_slow_snapshot('curr_end');

SELECT queryid, classifications, estimated_latency_impact_ms
FROM pg_slow_regressions('base_start', 'base_end', 'curr_start', 'curr_end');

SELECT * FROM pg_slow_compare_summary('base_start', 'base_end', 'curr_start', 'curr_end');
```

Adjacent intervals may share a boundary snapshot (three snapshots total).

### Example (deterministic fixture output)

```text
 queryid | comparison_status | classifications      | b_mean | c_mean | impact
---------+-------------------+----------------------+--------+--------+--------
     101 | VALID             | {STABLE}             |   10.0 |   10.0 |    0.0
     102 | VALID             | {LATENCY_REGRESSION} |   10.0 |   50.0 | 4000.0
     104 | NEW_ENTRY         | {NEWLY_OBSERVED}     |        |        |
```

```text
 queryid | classifications   | b_cps | c_cps | b_mean | c_mean
---------+-------------------+-------+-------+--------+--------
     201 | {VOLUME_INCREASE} |  1.00 |  2.00 |   10.0 |   10.0
```

Illustrative: estimated impact uses `(current_mean - baseline_mean) * current_calls`. It is not CPU time, wall-clock savings, or proof of causation.

## Snapshot API

```sql
pg_slow_snapshot(snapshot_name text DEFAULT NULL, scope text DEFAULT 'current_database')
  RETURNS bigint

pg_slow_snapshots()
pg_slow_delete_snapshot(snapshot_ref text)   -- name or numeric id text
pg_slow_delta(start_ref text, end_ref text, result_limit integer DEFAULT 100)
pg_slow_regressions(baseline_start, baseline_end, current_start, current_end,
                    result_limit integer DEFAULT 50,
                    min_calls integer DEFAULT 20,
                    relative_latency_threshold float8 DEFAULT 0.20,
                    absolute_latency_threshold_ms float8 DEFAULT 1.0)
pg_slow_compare_summary(...)
pg_slow_storage()
pg_slow_prune_snapshots(keep_last integer, dry_run boolean DEFAULT false)
```

Default regression thresholds: ≥20 calls/interval, ≥20% relative and ≥1 ms absolute latency change. Tiny absolute changes are not treated as important solely because the percentage is large.

### Continuity statuses (`pg_slow_delta`)

| Status | Meaning |
|---|---|
| `VALID` | Monotonic counters; safe interval metrics |
| `NEW_ENTRY` | Present only in the end snapshot |
| `MISSING_ENTRY` | Present only in the start snapshot |
| `COUNTER_RESET` | Counter decreased or `stats_reset` changed |
| `UNCERTAIN` | Likely eviction/reappearance (`dealloc` increased) or reset ambiguity |
| `INCOMPARABLE` | Scope/identity mismatch or unsafe comparison |

Negative counter differences are preserved on `COUNTER_RESET` rows (not silently zeroed). A newly observed entry is not necessarily a new application query; it may have been evicted and tracked again.

Capture is transactional for a single snapshot function call, but `pg_stat_statements` is not a perfectly atomic workload-wide snapshot under concurrency.

## Ranking and diagnostics (v0.2.0)

Classic `pg_slow(limit, min_calls)` still ranks **all databases** by total execution time. Extended ranking, diagnose, and summary APIs are unchanged from 0.2.0. See metric and diagnostic-signal tables in prior release notes / source comments.

## Required permissions

- Ranking/diagnose/summary: `EXECUTE` granted to `PUBLIC`; visibility follows `pg_stat_statements`.
- Snapshot tables: **no PUBLIC grants**. The extension owner can use snapshot APIs. Monitoring roles need explicit grants:

```sql
GRANT SELECT, INSERT, DELETE ON pg_slow_snapshot, pg_slow_snapshot_stmt TO monitor_role;
GRANT USAGE, SELECT ON SEQUENCE pg_slow_snapshot_snapshot_id_seq TO monitor_role;
```

Historical query text is potentially sensitive. Do not grant table `SELECT` broadly.

## Storage

```sql
SELECT * FROM pg_slow_storage();
SELECT * FROM pg_slow_prune_snapshots(keep_last => 10, dry_run => true);
SELECT * FROM pg_slow_prune_snapshots(10, false);
```

Sizes come from `pg_total_relation_size` (physical relation size, not a logical row estimate). Cleanup is manual only. `DROP EXTENSION pg_slow` removes snapshot tables. Snapshot data is registered with `pg_extension_config_dump` for extension-aware dumps.

## PostgreSQL compatibility

| Version | Status |
|---|---|
| 14 | Verified (`installcheck`, Docker) |
| 15 | Verified (`installcheck`, Docker) |
| 16 | **BLOCKED** on this host (Docker I/O failure; not an SQL failure). CI matrix still targets 16. |
| 17 | Verified (`installcheck`, local) |
| 18 | Verified (`installcheck`, local) |

## Upgrade

```sql
ALTER EXTENSION pg_slow UPDATE TO '0.3.0';
```

Supported paths: `0.1.0 → 0.2.0 → 0.3.0` and `0.2.0 → 0.3.0`. Existing `pg_slow()` calls remain valid.

## Known limitations

- Manual snapshots only; no schedulers or background collectors.
- Selective resets and eviction cannot always be proven; uncertain rows are marked explicitly.
- No automatic EXPLAIN, plan capture, or index advice.
- Estimated latency impact is not wall-clock or CPU savings.
- Shared block reads are buffer-manager reads, not guaranteed physical disk I/O.

## Development

```sh
make install
make installcheck
./bench/run_bench.sh 1000
```

## License

Apache License 2.0. See [LICENSE](LICENSE).
