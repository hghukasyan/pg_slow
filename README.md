# pg_slow

**SQL-only** PostgreSQL performance investigation toolkit — built on [`pg_stat_statements`](https://www.postgresql.org/docs/current/pgstatstatements.html) and catalog/runtime views.

**v1.0.3** simplifies the **v1.0.x** security boundary: capture-time query redaction, DEFINER `search_path` hardening, owner-write immutability without a write-gate table, and start→start delta intervals. Public APIs stay compatible. No automatic tuning or remediation.

```sql
SELECT * FROM pg_slow_investigate();          -- what should I look at first?
SELECT pg_slow_report();                      -- JSONB report (schema 1.0)
SELECT * FROM pg_slow();                      -- classic total-time ranking
```

| | |
|---|---|
| **PostgreSQL** | 14–18 |
| **Language** | Pure SQL / PL/pgSQL (no C) |
| **Dependencies** | `pg_stat_statements` only |
| **License** | Apache 2.0 |

Intentionally **not** included: background workers, schedulers, agents, dashboards, LLM diagnosis, query rewriting, session kill wrappers, automatic index/VACUUM changes, or configuration auto-tuning.

<p align="center">
  <img src="assets/screenshot-output.png" alt="Example pg_slow ranking output with impact scores" width="920" />
</p>

## Contents

- [Why this exists](#why-this-exists)
- [Requirements](#requirements)
- [Installation](#installation)
- [Quick start](#quick-start)
- [What you get](#what-you-get)
- [Production incident investigation](#production-incident-investigation)
- [Query performance investigation](#query-performance-investigation)
- [Regression detection](#regression-detection)
- [Structural investigation](#structural-investigation)
- [Configuration investigation](#configuration-investigation)
- [JSON report integration](#json-report-integration)
- [Public API reference](#public-api-reference)
- [Observation model](#observation-model)
- [Evidence and causality limitations](#evidence-and-causality-limitations)
- [Permissions and security](#permissions-and-security)
- [PostgreSQL compatibility](#postgresql-compatibility)
- [Performance](#performance)
- [Known limitations](#known-limitations)
- [Upgrade](#upgrade-instructions)
- [Documentation](#documentation)
- [Development](#development)
- [License](#license)

## Why this exists

### Individual latency is not enough

A rare 8-second query can matter less than a 5 ms query executed millions of times. Ranking by **total execution time** shows which statements dominate the observed budget.

### Cumulative averages mix eras

A single `pg_stat_statements` window mixes behavior from before and after a deploy. Comparing two cumulative means is wrong. Interval analysis subtracts additive counters:

```text
interval_mean_exec_time = delta_total_exec_time / delta_calls
```

Never subtract cumulative means, minima, maxima, or standard deviations. Do not invent interval p50/p95/p99 from those statistics.

### Volume is not latency

A query that receives twice the traffic with unchanged mean latency is a **volume** change, not a latency regression. `pg_slow` keeps those classifications separate.

## Requirements

- PostgreSQL **14+**
- Extension **`pg_stat_statements`** loaded via `shared_preload_libraries`
- No other runtime dependencies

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

`pg_stat_statements` must remain resolvable via `search_path`.

## Quick start

```sql
-- Unified investigation (default = lightweight incident mode)
SELECT * FROM pg_slow_investigate();

-- Explicit modes
SELECT * FROM pg_slow_investigate(mode => 'incident');
SELECT * FROM pg_slow_investigate(mode => 'workload');
SELECT * FROM pg_slow_investigate(mode => 'maintenance');
SELECT * FROM pg_slow_investigate(mode => 'configuration');
SELECT * FROM pg_slow_investigate(mode => 'full');  -- opt-in; more expensive

-- Compact summary + JSON report
SELECT * FROM pg_slow_investigation_summary();
SELECT jsonb_pretty(pg_slow_report());

-- Classic ranking (all databases, total time)
SELECT left(query, 72) AS query, calls,
       round(total_exec_time_ms::numeric, 1) AS total_ms,
       impact_score
FROM pg_slow();
```

## What you get

| Area | Entry points | Purpose |
|---|---|---|
| **Unified investigation** | `pg_slow_investigate`, `pg_slow_investigation_summary`, `pg_slow_report` | Prioritized findings with evidence, not opaque scores |
| **Query ranking** | `pg_slow`, `pg_slow_diagnose`, `pg_slow_summary` | Workload share, signals, call-weighted means |
| **Snapshots / regressions** | `pg_slow_snapshot`, `pg_slow_delta`, `pg_slow_regressions` | Manual intervals; latency vs volume kept separate |
| **Contention** | `pg_slow_blocking`, `pg_slow_blocking_tree`, `pg_slow_incident` | Live blockers, waits, long transactions |
| **Structural** | `pg_slow_indexes`, `pg_slow_vacuum`, `pg_slow_structural` | Catalog health — estimates, not drop advice |
| **Configuration** | `pg_slow_config`, `pg_slow_config_report` | Allowlisted settings + conservative observations |

### Investigation modes (cost)

| Mode | Focus | Relative cost |
|---|---|---|
| `incident` (default) | locks, root blockers, long/idle xacts, waits, connections, vacuum horizon | low |
| `workload` | high-impact statements; regressions when snapshot intervals supplied | low–medium |
| `maintenance` | vacuum/stats/HOT/index structural candidates | medium |
| `configuration` | allowlisted settings correlated with observed evidence | medium–high |
| `full` | combines modules with per-module limits | highest; explicit only |

Prefer `incident` / `workload` for frequent checks. Use `full` infrequently — do not poll it every second.

## Production incident investigation

```sql
SELECT finding_id, investigation_priority, title, observation_status,
       entity_type, supporting_evidence, investigation_steps
FROM pg_slow_investigate(mode => 'incident');
```

Verified local example (idle/active holder blocking three waiters): one principal finding `MULTI_LEVEL_BLOCKING_CHAIN` / `HIGH` with `transitive_blocked=3`, not four duplicate high-priority rows. Next steps reference `pg_slow_root_blockers()`, `pg_slow_blocking_tree()`, and `pg_slow_transactions()` — never auto-terminate.

## Query performance investigation

```sql
SELECT * FROM pg_slow_investigate(mode => 'workload');
SELECT * FROM pg_slow();                 -- ranking
SELECT * FROM pg_slow_diagnose(20);      -- per-query signals
```

Cumulative statement counters describe the stats window since reset/eviction, not necessarily the current lock wait.

## Regression detection

Reuse v0.3.0 snapshots (no second snapshot store):

```sql
SELECT pg_slow_snapshot('b0');
-- baseline workload
SELECT pg_slow_snapshot('b1');
SELECT pg_slow_snapshot('c0');
-- current workload
SELECT pg_slow_snapshot('c1');

SELECT * FROM pg_slow_investigate(
    mode => 'workload',
    baseline_start => 'b0', baseline_end => 'b1',
    current_start => 'c0', current_end => 'c1'
);
```

Volume increases are not reported as latency regressions. Incomparable reset/eviction windows surface as `INCOMPARABLE` / incomplete statuses — not fabricated regressions. Plan changes are never claimed without EXPLAIN evidence collected outside automatic `pg_slow` actions.

## Structural investigation

```sql
SELECT * FROM pg_slow_investigate(mode => 'maintenance');
SELECT * FROM pg_slow_duplicate_indexes();
SELECT * FROM pg_slow_vacuum();
```

Structural findings do not recommend `DROP INDEX`, do not treat dead-tuple estimates as physical bloat, and do not claim an old xmin blocks a specific table without sufficient evidence.

## Configuration investigation

```sql
SELECT * FROM pg_slow_investigate(mode => 'configuration');
SELECT * FROM pg_slow_config_report();
```

Non-default settings are not automatically problems. Temporary activity does not prove memory exhaustion. Requested checkpoints are not attributed exclusively to `max_wal_size`.

## JSON report integration

```sql
SELECT pg_slow_report(mode => 'incident');
```

Schema version `1.0` fields include `schema_version`, `extension_version`, `postgres_version`, `generated_at`, `investigation_mode`, `scope`, `observation_window`, `completeness`, `summary`, `findings`, `limitations`. Query text is omitted unless `include_query_text => true` and native privileges allow visibility. No network I/O is performed.

Illustrative quiet-cluster summary status: `NO_SIGNIFICANT_SIGNAL_OBSERVED` (never `DATABASE_IS_HEALTHY`).

## Public API reference

**Stable entry points (v0.9.0 → v1.0.0):** `pg_slow_investigate`, `pg_slow_investigation_summary`, `pg_slow_report`, plus ranking / snapshots / contention / structural / config modules below.

Machine-readable contract: [`tests/contracts/public-api.json`](tests/contracts/public-api.json). Human summary: [`docs/API.md`](docs/API.md).

**Modules:** ranking (`pg_slow`), diagnose/summary, snapshots/delta/regressions, contention (`pg_slow_blocking`, `pg_slow_blocking_tree`, `pg_slow_root_blockers`, `pg_slow_transactions`, `pg_slow_vacuum_horizon`, `pg_slow_waits`, `pg_slow_connections`, `pg_slow_incident`), structural (`pg_slow_indexes` … `pg_slow_structural_summary`), configuration (`pg_slow_config*` family).

## Observation model

Findings carry transparent statuses: `DIRECTLY_OBSERVED`, `SUPPORTED_HYPOTHESIS`, `PARTIAL_EVIDENCE`, `INSUFFICIENT_EVIDENCE`, `INCOMPARABLE`, `OBSERVATION_INCOMPLETE`.

Priorities: `CRITICAL` / `HIGH` / `MEDIUM` / `INFO` (deterministic ordering; not opaque scores).

Entity identity uses query `(dbid,userid,queryid,toplevel)`, session `(pid,backend_start)`, relation `(database,schema,name)`, configuration `(parameter)`. PIDs are not correlated across observation periods solely by value; query IDs are not globally unique.

Evidence relationships (when emitted): `DIRECTLY_RELATED`, `SAME_ENTITY`, `SAME_SCOPE`, `SAME_VALID_INTERVAL`, `POTENTIALLY_RELATED`, `INDEPENDENT`, `RELATIONSHIP_UNCERTAIN`.

Identifier registry: [`docs/IDENTIFIERS.md`](docs/IDENTIFIERS.md).

## Evidence and causality limitations

Correlation is not causation. Live locks and cumulative/historical counters describe different time windows unless proven otherwise. `pg_slow` does not invent temporal links, does not claim root cause from incomplete evidence, and does not auto-remediate.

## Permissions and security

- Diagnostic APIs are mostly **`SECURITY INVOKER`**; snapshot lifecycle uses narrowly scoped **`SECURITY DEFINER`** with hardened `search_path`
- `pg_slow_snapshot` **requires an explicit `EXECUTE` grant** (not granted to `PUBLIC`)
- Do not grant `SELECT` on `pg_slow_snapshot_stmt` to consumers — use redacting APIs for query text/queryid
- Snapshot delete/prune: verified same-cluster owner, table owner, or superuser
- Historical query text/queryid via APIs follow current native visibility (ownership alone does not expand access)
- Configuration reporting uses an explicit parameter allowlist
- Reports are **not** fully anonymous — review before sharing externally

Full model: [`docs/SECURITY_MODEL.md`](docs/SECURITY_MODEL.md) · [`SECURITY.md`](SECURITY.md)

## PostgreSQL compatibility

| Version | Status |
|---|---|
| 14–18 | Supported target |
| 14–16 | Docker full `installcheck` **12/12** (correctness, security, ownership, upgrade, custom/dependency schemas) |
| 17 | Locally verified 1.0.3 (`make installcheck`, **12/12**) |
| 18 | Locally verified 1.0.3 (`make installcheck`, **12/12**) |

## Performance

v1.0.x freezes APIs; latency inherits the 0.8.0 single-pass report hardening. 1.0.1 does **not** claim new performance wins (FIX-008 deferred).

- [`bench/RESULTS_0.8.0.md`](bench/RESULTS_0.8.0.md) — `pg_slow_report()` ~49% faster vs 0.7.0 on PG 17.11 (7.4→3.8 ms median)
- [`bench/RESULTS_1.0.0_smoke.csv`](bench/RESULTS_1.0.0_smoke.csv) — 1.0.0 candidate smoke (~3.9 ms report median, n=40)

Prefer `incident` / `workload` for frequent checks. Do not claim zero overhead.

## Known limitations

- Not continuous monitoring; each call is a point-in-time / stats-window read
- Full mode still invokes bounded existing diagnostics; it is not a free scan
- Historical configuration/index state is unknown during regression analysis
- Absence of findings means `NO_SIGNIFICANT_SIGNAL_OBSERVED`, not guaranteed health
- Cross-major `queryid` comparisons after `pg_upgrade` should be treated as incomparable

## Upgrade instructions

```sql
ALTER EXTENSION pg_slow UPDATE TO '1.0.3';
```

Upgrade preserves snapshot rows. Pre-1.0.2 snapshots remain `LEGACY_UNVERIFIED` until `pg_slow_reassign_snapshot_owner`. Fresh install uses `default_version = 1.0.3`. Release notes: [`RELEASE_NOTES_1.0.3.md`](RELEASE_NOTES_1.0.3.md).

## Documentation

| Doc | Topic |
|---|---|
| [`docs/API.md`](docs/API.md) | Stable vs advanced vs internal API |
| [`docs/VERSIONING.md`](docs/VERSIONING.md) | SemVer policy |
| [`docs/SECURITY_MODEL.md`](docs/SECURITY_MODEL.md) | Privileges, snapshots, query text |
| [`docs/REPORT_SCHEMA.md`](docs/REPORT_SCHEMA.md) | JSON report contract |
| [`docs/IDENTIFIERS.md`](docs/IDENTIFIERS.md) | Finding / signal IDs |
| [`docs/BACKUP_RESTORE.md`](docs/BACKUP_RESTORE.md) | Dump/restore of snapshots |
| [`docs/RELEASE_GATE_0.9.0.md`](docs/RELEASE_GATE_0.9.0.md) | RC verification checklist |

<p align="center">
  <img src="assets/screenshot-queries.png" alt="pg_slow showing query text, calls, total time, share percent, and impact score" width="920" />
</p>

## Query ranking

### Classic API (backward compatible)

```sql
pg_slow(result_limit integer DEFAULT 10, min_calls integer DEFAULT 5)
```

- Scope: **all databases** (0.1.0 behavior preserved)
- Rank: total execution time descending
- Stable call: `SELECT * FROM pg_slow();`

| Column | Description |
|---|---|
| `queryid` | Statement query id |
| `query` | Normalized query text (subject to visibility rules) |
| `calls` | Executions |
| `total_exec_time_ms` | Cumulative execution time (ms) |
| `mean_exec_time_ms` | Mean execution time (ms) |
| `rows` | Rows retrieved or affected |
| `time_share_percent` | Share of eligible total execution time |
| `impact_score` | `CRITICAL` / `HIGH` / `MEDIUM` / `LOW` |

| Share of eligible total time | `impact_score` |
|---|---|
| ≥ 25% | CRITICAL |
| ≥ 10% | HIGH |
| ≥ 3% | MEDIUM |
| < 3% | LOW |

`impact_score` is not a judgment that the query is “bad”. It only labels share of observed time.

### Extended API

```sql
pg_slow(
    result_limit integer,
    min_calls integer,
    rank_by text,
    scope text DEFAULT 'current_database'
)
```

| `rank_by` | Metric |
|---|---|
| `total` | Total execution time |
| `mean` | Mean execution time |
| `max` | Maximum execution time |
| `calls` | Call count |
| `io` | Shared blocks read |
| `temp` | Temporary blocks read + written |
| `wal` | WAL bytes |
| `variance` | Execution-time standard deviation |
| `planning` | Total planning time |

| `scope` | Meaning |
|---|---|
| `current_database` | Default for new APIs; percentages use this DB only |
| `all_databases` | All databases visible in `pg_stat_statements` |

Identity is `(dbid, userid, queryid, toplevel)`. `queryid` alone is **not** globally unique.

Ordering is deterministic with tie-breakers `(metric, total_exec_time, calls, dbid, userid, queryid, toplevel)`.

Example (from a local test workload; illustrative):

```text
 query                                                      | calls | total_ms | mean_ms | time_share_percent | impact_score
------------------------------------------------------------+-------+----------+---------+--------------------+--------------
 SELECT count(*) FROM (SELECT pg_sleep($1) FROM sample_a) s |     5 |    155.2 |    31.0 |               73.9 | CRITICAL
 SELECT count(*) FROM (SELECT pg_sleep($1) FROM sample_b) s |     5 |     54.9 |    11.0 |               26.1 | CRITICAL
```

Useful projection:

```sql
SELECT left(query, 80) AS query,
       calls,
       round(total_exec_time_ms::numeric, 1) AS total_ms,
       round(time_share_percent::numeric, 1) AS share_pct,
       impact_score
FROM pg_slow(10, 5, 'total');
```

## Diagnostics

```sql
pg_slow_diagnose(
    result_limit integer DEFAULT 10,
    min_calls integer DEFAULT 5,
    scope text DEFAULT 'current_database'
)
```

Returns statements with one or more deterministic signals, plus conservative investigation text. Signals are observations, not conclusions about indexes, sequential scans, `work_mem`, CPU saturation, or physical disk I/O.

| Signal | Threshold |
|---|---|
| `HIGH_WORKLOAD_IMPACT` | `time_share_percent >= 10` |
| `HIGH_MEAN_LATENCY` | `mean_exec_time_ms >= 1000` and `calls >= 5` |
| `HIGH_BLOCK_READS` | `shared_blks_read >= 10000`, or (`calls >= 5` and reads/call `>= 100`) |
| `LOW_SHARED_BUFFER_HIT_RATIO` | hit ratio `< 0.90` and `(hit + read) >= 1000` |
| `TEMP_BLOCK_ACTIVITY` | `(temp_blks_read + temp_blks_written) >= 100` |
| `HIGH_EXECUTION_FREQUENCY` | `calls >= 10000` |
| `HIGH_LATENCY_VARIABILITY` | `calls >= 30`, `mean > 0`, and `stddev >= mean` |
| `HIGH_WAL_GENERATION` | `wal_bytes >= 10 MiB` |
| `HIGH_PLANNING_OVERHEAD` | plan time `>= 100 ms` and `>= 20%` of exec time |

Example investigation themes:

- `HIGH_BLOCK_READS` → inspect plans, access paths, selectivity, buffer usage
- `TEMP_BLOCK_ACTIVITY` → investigate sorts/hashes/materialization and memory settings
- `HIGH_EXECUTION_FREQUENCY` → investigate repetition, batching, application caching
- `HIGH_PLANNING_OVERHEAD` → investigate planning complexity / prepared statements
- `HIGH_WAL_GENERATION` → investigate write amplification and update/index maintenance patterns

## Workload summary

```sql
SELECT * FROM pg_slow_summary();                     -- current database
SELECT * FROM pg_slow_summary('all_databases');
```

Includes tracked entry count, total calls, cumulative exec/plan time, **call-weighted** mean latency (`sum(total_exec_time) / sum(calls)`), buffer hit ratio, temp/WAL totals, and top-1/5/10 execution-time contribution.

Cumulative execution time may exceed wall-clock time because statements can run concurrently. `stats_reset` is the `pg_stat_statements` reset timestamp; it does not guarantee every tracked statement was observed for the full interval since that time.

## Snapshots and regressions

Snapshots are **manual**. Nothing is collected in the background. Capture never resets `pg_stat_statements`.

### Practical workflow

1. Capture baseline start  
2. Run a representative workload  
3. Capture baseline end  
4. Deploy an application change or optimize a query  
5. Capture current start  
6. Run a comparable workload  
7. Capture current end  
8. Run `pg_slow_regressions` / `pg_slow_compare_summary`  
9. Investigate high-impact rows  
10. Prune old snapshots  

```sql
SELECT pg_slow_snapshot('base_start');
-- baseline workload
SELECT pg_slow_snapshot('base_end');

-- deploy / optimize

SELECT pg_slow_snapshot('curr_start');
-- current workload
SELECT pg_slow_snapshot('curr_end');

SELECT queryid,
       classifications,
       resource_signals,
       round(baseline_mean_exec_time_ms::numeric, 2) AS b_mean,
       round(current_mean_exec_time_ms::numeric, 2) AS c_mean,
       round(estimated_latency_impact_ms::numeric, 1) AS impact_ms
FROM pg_slow_regressions('base_start', 'base_end', 'curr_start', 'curr_end');

SELECT * FROM pg_slow_compare_summary('base_start', 'base_end', 'curr_start', 'curr_end');
```

Adjacent intervals may share a boundary snapshot (three snapshots total).

### Snapshot lifecycle

```sql
SELECT pg_slow_snapshot('name');                          -- returns snapshot_id
SELECT pg_slow_snapshot(NULL, 'current_database');        -- anonymous
SELECT * FROM pg_slow_snapshots();
SELECT pg_slow_delete_snapshot('name');                   -- name or numeric id text
SELECT * FROM pg_slow_storage();
SELECT * FROM pg_slow_prune_snapshots(10, true);          -- dry-run
SELECT * FROM pg_slow_prune_snapshots(10, false);         -- keep newest 10 by id
```

Names must be unique when provided. Capture is one SQL statement / one transaction; partial rows are not left behind on error. Concurrent workloads still mean `pg_stat_statements` itself is not a perfectly atomic global snapshot.

### Interval delta

```sql
SELECT * FROM pg_slow_delta('before', 'after', 50);
```

Matches identity `(dbid, userid, queryid, toplevel)` and computes additive counter differences, then derives interval means and rates. Rates use elapsed time between snapshot timestamps.

#### Continuity statuses

| Status | Meaning |
|---|---|
| `VALID` | Monotonic counters; interval metrics are safe |
| `NEW_ENTRY` | Present only in the end snapshot |
| `MISSING_ENTRY` | Present only in the start snapshot |
| `COUNTER_RESET` | A counter decreased, or `stats_reset` changed |
| `UNCERTAIN` | Likely eviction/reappearance (`dealloc` increased) or reset ambiguity |
| `INCOMPARABLE` | Unsafe / incompatible comparison |

Negative counter differences are **not** silently replaced with zero. A newly observed entry is not necessarily a new application query; it may have been evicted and tracked again.

### Regression comparison

```sql
pg_slow_regressions(
    baseline_start text,
    baseline_end text,
    current_start text,
    current_end text,
    result_limit integer DEFAULT 50,
    min_calls integer DEFAULT 20,
    relative_latency_threshold double precision DEFAULT 0.20,
    absolute_latency_threshold_ms double precision DEFAULT 1.0
)
```

Compares two independent intervals (A→B vs C→D). Default gates:

- minimum **20** calls per interval
- relative latency change **≥ 20%**
- absolute latency change **≥ 1 ms**

A change from 0.001 ms to 0.002 ms is not treated as an important regression just because the percentage is 100%.

#### Classifications

| Classification | Meaning |
|---|---|
| `LATENCY_REGRESSION` | Mean latency up beyond thresholds |
| `LATENCY_IMPROVEMENT` | Mean latency down beyond thresholds |
| `VOLUME_INCREASE` / `VOLUME_DECREASE` | Calls/sec changed; latency not the primary signal |
| `RESOURCE_REGRESSION` | Meaningful per-call resource worsening |
| `NEWLY_OBSERVED` / `NOT_OBSERVED` | Entry appeared / disappeared between intervals |
| `STABLE` | Within thresholds |
| `INSUFFICIENT_DATA` | Below `min_calls` or otherwise too thin |
| `INCOMPARABLE` | Continuity does not support comparison |

Resource signals (when applicable): `BLOCK_READS_INCREASE`, `TEMP_ACTIVITY_INCREASE`, `WAL_INCREASE`, `PLANNING_OVERHEAD_INCREASE`, `ROWS_PER_CALL_CHANGE`, `BUFFER_HIT_RATIO_DECREASE`.

#### Estimated latency impact

```text
estimated_latency_impact_ms =
  (current_mean_exec_time - baseline_mean_exec_time) × current_calls
```

- Positive → estimated additional cumulative execution time  
- Negative → estimated cumulative savings  

This is **not** CPU savings, wall-clock savings, or proof of causation. Results are ranked by estimated impact, not percentage alone.

### Deterministic fixture examples

From `sql/pg_slow_snapshots.sql` (illustrative of classification behavior):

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

## Live contention diagnostics

v0.4.0 adds **SQL-only, point-in-time** lock/wait/connection helpers over `pg_stat_activity`, `pg_locks`, `pg_blocking_pids()`, prepared transactions, and replication catalogs. No new persistent tables. Observations are not guaranteed atomic under concurrency.

| Function | Purpose |
|---|---|
| `pg_slow_blocking(scope)` | Blocked↔blocking pairs via `pg_blocking_pids()` |
| `pg_slow_blocking_tree(scope, max_depth)` | Bounded blocking chains / root paths |
| `pg_slow_root_blockers(scope)` | Compact root-blocker ranking for incidents |
| `pg_slow_transactions(min_xact_age, scope)` | Long-running / idle-in-transaction sessions |
| `pg_slow_vacuum_horizon(min_xid_age)` | Xmin/XID retention candidates (backends, prepared xacts, slots) |
| `pg_slow_waits(scope)` | Aggregated wait-event snapshot |
| `pg_slow_connections()` | Client connection utilization (instance-wide) |
| `pg_slow_incident(scope)` | First-look incident summary |

Default `scope` for database-filtered APIs is `current_database`. Use `all_databases` for instance-wide activity filtering. Blockers in other databases are still visible when they participate in a blocking relationship. `pg_slow_connections()` and replication-slot horizon rows are inherently instance-wide.

### Important semantics

- **Authoritative blockers:** `pg_blocking_pids()`, not a sole `pg_locks` self-join.
- **Lock wait age:** from `pg_locks.waitstart` when available; otherwise `NULL` (never invent wait duration from query runtime).
- **Relation names:** resolved only for locks in the **current** database; otherwise `NULL`.
- **Prepared transactions:** may appear as blocking PID `0`; they are not merged into one fictional session.
- **Cycles / depth:** traversal is bounded (`max_depth` default 16, max 64). A cycle is reported as observation status, **not** declared a deadlock — PostgreSQL deadlock detection is authoritative.
- **No terminate/cancel:** pg_slow never calls `pg_terminate_backend` / `pg_cancel_backend` and does not emit auto-executable kill commands.
- **Thresholds** (investigation defaults, not universal SLOs): long xact 5 min; idle-in-xact signal context 60s in docs; long lock wait signal 5s; connection util warn ≥80%; vacuum horizon default age 100000.

### Verified examples (illustrative local workload)

Idle-in-transaction root blocker with three waiters (PostgreSQL 17):

```text
-- pg_slow_incident()
 analysis_scope    | blocking_relationships | root_blockers | blocked_sessions | signals
-------------------+------------------------+---------------+------------------+-----------------------------------------------
 current_database  |                      4 |             1 |                3 | {LOCK_CONTENTION,BLOCKING_CHAIN,IDLE_TRANSACTION_BLOCKER}

-- pg_slow_root_blockers()
 blocking_pid | direct_blocked_sessions | transitive_blocked_sessions | signals
--------------+-------------------------+-----------------------------+------------------------------------------
        92855 |                       2 |                           3 | {BLOCKING_CHAIN,IDLE_TRANSACTION_BLOCKER}
```

Prepared-transaction blocker observation:

```text
 blocking_pid | observation_status
--------------+-----------------------------
            0 | PREPARED_TRANSACTION_BLOCKER
```

Empty contention graph returns zero rows from `pg_slow_blocking()` / `pg_slow_blocking_tree()` / `pg_slow_root_blockers()`, while `pg_slow_incident()` still returns one well-formed row (often including `NO_SIGNIFICANT_SIGNAL_OBSERVED`).

## Production incident workflow

1. `SELECT * FROM pg_slow_incident();` — compact point-in-time overview  
2. `SELECT * FROM pg_slow_root_blockers();` — who hurts the most sessions  
3. `SELECT * FROM pg_slow_blocking_tree();` — chain shape / depth  
4. `SELECT * FROM pg_slow_transactions(interval '1 minute');` — long / idle xacts  
5. `SELECT * FROM pg_slow_waits();` — wait-event concentration  
6. `SELECT * FROM pg_slow_vacuum_horizon();` — old xmin / slot retention candidates  
7. `SELECT * FROM pg_slow_connections();` — connection pressure / distribution  

Invoke on demand during an incident. These are **not** designed as a high-frequency continuous poller: `pg_blocking_pids()` touches lock-manager state. On a local PG 17 microbench, aggressive `pg_slow_incident()` polling (~800 calls/s) reduced application UPDATE throughput by about **18%** (server-side `sum(v)` metric). Prefer sparse calls.

## Structural index & table diagnostics

v0.5.0 adds catalog/statistics-based **structural** helpers. No application table scans, no `DROP INDEX`/`CREATE INDEX`/`VACUUM`/`ANALYZE`/`REINDEX`, no exact bloat percentages.

| Function | Purpose |
|---|---|
| `pg_slow_indexes(...)` | Index inventory (sizes, scans, flags, constraints) |
| `pg_slow_unused_indexes(...)` | Low/zero `idx_scan` candidates with protections |
| `pg_slow_duplicate_indexes(...)` | Same-relation structural/prefix overlaps |
| `pg_slow_foreign_keys(...)` | Referencing-side FK btree coverage |
| `pg_slow_tables(...)` | Table access/size/HOT/maintenance counters |
| `pg_slow_scan_candidates(...)` | Large-table sequential scan investigation |
| `pg_slow_hot_updates(...)` | Low HOT ratio with meaningful update activity |
| `pg_slow_vacuum(...)` | Dead tuples / estimated autovacuum thresholds / xid age |
| `pg_slow_statistics(...)` | ANALYZE freshness candidates |
| `pg_slow_storage_health(...)` | Storage observations (not reclaimable-space claims) |
| `pg_slow_index_health(...)` | Invalid/not-ready/build-in-progress indexes |
| `pg_slow_structural(...)` | Prioritized combined investigation report |
| `pg_slow_structural_summary(...)` | Database-level structural counts |

### Protections and correctness notes

- Zero `idx_scan` is **not** proof an index is unused (replicas, rare jobs, resets, quiet windows → `INSUFFICIENT_OBSERVATION`).
- Primary/unique/exclusion/constraint-backed indexes are `CONSTRAINT_PROTECTED`.
- Replica-identity indexes are `REPLICA_IDENTITY_PROTECTED`.
- Duplicate detection compares access method, keys, INCLUDE, opclasses, collations, options, expressions, predicates, uniqueness — not names alone.
- Dead-tuple ratio is **not** physical bloat %.
- Autovacuum threshold math is an investigative estimate, not a scheduler guarantee.
- Never emits executable `DROP INDEX` / `VACUUM FULL` / `REINDEX`.

### Verified fixture examples (illustrative)

```text
-- structurally equivalent indexes
 classification         | index_a     | index_b
------------------------+-------------+-------------
 STRUCTURALLY_EQUIVALENT| child_dup_a | child_dup_b

-- FK without referencing-side index
 coverage_classification
----------------------------
 NO_SUITABLE_INDEX_OBSERVED

-- PK unused-index protection
 classification
----------------------
 CONSTRAINT_PROTECTED
```

## Structural troubleshooting workflow

1. `SELECT * FROM pg_slow_structural_summary();`
2. `SELECT * FROM pg_slow_structural();`
3. `SELECT * FROM pg_slow_unused_indexes();`
4. `SELECT * FROM pg_slow_duplicate_indexes();`
5. `SELECT * FROM pg_slow_foreign_keys();`
6. `SELECT * FROM pg_slow_hot_updates();`
7. `SELECT * FROM pg_slow_vacuum();`
8. `SELECT * FROM pg_slow_statistics();`
9. `SELECT * FROM pg_slow_storage_health();`

These identify **investigation candidates**, not automatically safe schema changes.

## Configuration diagnostics

v0.6.0 adds read-only, evidence-based configuration observations over allowlisted `pg_settings` plus runtime stats.

| Function | Purpose |
|---|---|
| `pg_slow_config(...)` | Allowlisted settings inventory |
| `pg_slow_config_memory(...)` | Memory / temp / illustrative concurrency exposure |
| `pg_slow_config_wal()` | WAL, archiving, durability review signals |
| `pg_slow_config_checkpoints()` | Checkpoint counters (version-aware views) |
| `pg_slow_config_connections()` | Capacity, idle xacts, timeout review |
| `pg_slow_config_planner()` | Planning overhead / disabled methods / stats freshness |
| `pg_slow_config_parallel()` | Worker limits vs observed parallel workers |
| `pg_slow_config_autovacuum()` | Autovacuum settings vs structural vacuum signals |
| `pg_slow_config_io()` | I/O timing availability / temp IO / `pg_stat_io` when present |
| `pg_slow_config_observability()` | What pg_slow can/cannot observe |
| `pg_slow_config_consistency()` | Cross-setting relationships / pending restart |
| `pg_slow_config_report()` | Deduplicated prioritized findings |
| `pg_slow_config_summary()` | Compact counts + `NO_SIGNIFICANT_SIGNAL_OBSERVED` (never “optimal”) |

### Important semantics

- Non-default ≠ misconfiguration.
- `max_connections × work_mem` is **not** exact memory use; exposures are labeled illustrative.
- `effective_cache_size` does not allocate RAM.
- Cumulative WAL/checkpoint counters are not rates without a known interval.
- Disabled I/O timing is not zero latency.
- Hardware RAM/CPU is never auto-detected; optional caller arguments only.
- Never executes `ALTER SYSTEM`, reload, or restart.

### Verified example (illustrative)

```text
-- pg_slow_config_summary().overall_status
 NO_SIGNIFICANT_SIGNAL_OBSERVED
 -- or MEDIUM_PRIORITY_SIGNALS_OBSERVED / HIGH_PRIORITY_SIGNALS_OBSERVED
```

## Configuration troubleshooting workflow

1. `SELECT * FROM pg_slow_config_summary();`
2. `SELECT * FROM pg_slow_config_report();`
3. `SELECT * FROM pg_slow_config_memory();`
4. `SELECT * FROM pg_slow_config_wal();`
5. `SELECT * FROM pg_slow_config_checkpoints();`
6. `SELECT * FROM pg_slow_config_connections();`
7. `SELECT * FROM pg_slow_config_autovacuum();`
8. `SELECT * FROM pg_slow_config_observability();`

Findings are investigation candidates, not automatic tuning instructions.

## Metric definitions

| Metric | Meaning |
|---|---|
| `total_exec_time_ms` | Cumulative execution time (ms), not CPU time |
| `mean` / `min` / `max` / `stddev` | Execution-time distribution stats from `pg_stat_statements` |
| `time_share_percent` | Share of scoped eligible total execution time |
| `shared_blks_*` | Shared buffer hits/reads/dirtied/written |
| `shared_blks_hit_ratio` | `hit / (hit + read)`; NULL when denominator is 0 |
| `temp_blks_*` | Temporary file block activity |
| `wal_bytes` / `wal_records` | WAL volume generated by the statement |
| `total_plan_time_ms` | Planning time (may be 0 when planning stats are disabled) |
| `*_per_call` | Counter / `calls` (NULL when `calls = 0`) |
| `stats_reset` | `pg_stat_statements_info.stats_reset` |
| `dealloc` | Eviction counter from `pg_stat_statements_info` (stored on snapshots) |

Shared block reads are buffer-manager reads, not guaranteed physical disk I/O. Planning and I/O timing depend on PostgreSQL configuration; measured zeros cannot always be distinguished from disabled instrumentation.

## Permissions

| Surface | Default |
|---|---|
| Ranking / diagnose / summary | `EXECUTE` to `PUBLIC` (`SECURITY INVOKER`); query-text visibility follows `pg_stat_statements` |
| Live contention APIs | `EXECUTE` to `PUBLIC` (`SECURITY INVOKER`); visibility follows activity/locks catalogs |
| Snapshot tables | **No PUBLIC grants**; FORCE RLS |
| Snapshot lifecycle functions | **No PUBLIC `EXECUTE`** on `pg_slow_snapshot`; narrowly scoped **`SECURITY DEFINER`** |
| Snapshot delete/prune | Verified same-cluster owner OID, table owner, or superuser |
| Historical query text via APIs | Redacted unless caller has native statement-text visibility |

Roles such as `pg_monitor` / `pg_read_all_stats` improve visibility of other sessions’ query text; ordinary users may see `NULL` query text or incomplete rows. Missing information is returned as `NULL` or incomplete observation status — never fabricated. pg_slow does **not** auto-grant `pg_monitor`.

Extension owner can use snapshot APIs immediately. Writers need explicit grants (prefer EXECUTE-only; do **not** grant stmt table DML):

```sql
GRANT EXECUTE ON FUNCTION pg_slow_snapshot(text, text) TO snapshot_writer_role;
GRANT EXECUTE ON FUNCTION pg_slow_delete_snapshot(text) TO snapshot_writer_role;
GRANT SELECT ON pg_slow_snapshot TO snapshot_writer_role;
GRANT USAGE, SELECT ON SEQUENCE pg_slow_snapshot_snapshot_id_seq TO snapshot_writer_role;
REVOKE ALL ON TABLE pg_slow_snapshot_stmt FROM snapshot_writer_role;
```

Do not grant unrestricted `UPDATE` on statement counters. Historical normalized query text can still contain sensitive fragments. Full model: [`docs/SECURITY_MODEL.md`](docs/SECURITY_MODEL.md).

## Upgrade paths

Supported (verified in `sql/pg_slow_upgrade.sql`):

- `1.0.2 → 1.0.3`
- `1.0.0 → … → 1.0.3`
- `0.9.0 → … → 1.0.3`
- `0.3.0 → … → 1.0.3`

Classic `SELECT * FROM pg_slow();` remains valid. `DROP EXTENSION pg_slow` removes snapshot tables. Snapshot data is registered with `pg_extension_config_dump`.

## Development

```sh
make
make install
make installcheck
PGDATABASE=contrib_regression python3 tests/contracts/check_public_api.py
```

Regression suites: ranking, upgrade, schema, snapshots, contention, structural, config, investigate, perf, security, permissions, **fix** (1.0.1 adversarial).

```text
pg_slow/
├── pg_slow.control          # default_version = 1.0.3
├── sql/                     # install + upgrade scripts + installcheck inputs
├── expected/
├── tests/contracts/         # public API manifest + checker
├── docs/                    # API, security, versioning, release gate
├── schemas/                 # JSON report schema
├── bench/
└── assets/
```

## License

Apache License 2.0. See [LICENSE](LICENSE).
