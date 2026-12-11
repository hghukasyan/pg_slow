# Installation

## Prerequisites

- PostgreSQL **14–18**
- Extension **`pg_stat_statements`** available and loaded via `shared_preload_libraries`
- No other runtime dependencies

## 1. Enable `pg_stat_statements`

In `postgresql.conf`:

```conf
shared_preload_libraries = 'pg_stat_statements'
```

Restart PostgreSQL after changing that setting. `CREATE EXTENSION` does **not** load the library by itself.

## 2. Install extension files (PGXS)

```sh
make
sudo make install
```

`pg_config` must be on `PATH`, or pass `PG_CONFIG=/path/to/pg_config`.

From a release archive:

```sh
tar xzf pg_slow-1.0.3.tar.gz
cd pg_slow-1.0.3
make && sudo make install
```

## 3. Create the extensions

```sql
CREATE EXTENSION pg_stat_statements;
CREATE EXTENSION pg_slow;
```

Non-default schema:

```sql
CREATE SCHEMA diagnostics;
CREATE EXTENSION pg_slow WITH SCHEMA diagnostics;
```

`pg_stat_statements` must remain resolvable (same database; prefer co-located or a stable `search_path`).

## First diagnostics

```sql
SELECT * FROM pg_slow_investigate();
SELECT * FROM pg_slow();
SELECT pg_slow_report();
```

## Recommended permissions

Do **not** grant table access for routine monitoring. Prefer EXECUTE on diagnostic APIs.

Snapshot capture is **not** granted to `PUBLIC`:

```sql
GRANT EXECUTE ON FUNCTION pg_slow_snapshot(text, text) TO snapshot_writer_role;
```

If a monitoring role previously held table privileges:

```sql
REVOKE ALL ON TABLE pg_slow_snapshot_stmt FROM monitor_role;
REVOKE INSERT, UPDATE, DELETE, TRUNCATE ON pg_slow_snapshot FROM monitor_role;
```

Header `SELECT` on `pg_slow_snapshot` may be granted so owners can list their rows under RLS.

See [security.md](security.md) for the full model.

## Invocation cost guidance

| Mode | Suggested use | Notes |
|---|---|---|
| `incident` | Ad-hoc / on-call | Lowest cost |
| `workload` | After deploys / capacity reviews | Add snapshots for regressions |
| `full` | Infrequent deep dive | Highest cost; not for continuous polling |

Local validation required — shared CI runners are not hardware benchmarks.
