# Production deployment guide (v1.0.0)

## Prerequisites

- PostgreSQL 14–18
- `shared_preload_libraries = 'pg_stat_statements'` (restart required)
- Extension package installed via PGXS (`make install`)

## Install

```sh
make
sudo make install   # or DESTDIR / package path
```

```sql
CREATE EXTENSION pg_stat_statements;
CREATE EXTENSION pg_slow;                 -- or WITH SCHEMA diagnostics
```

## Recommended permissions

Do **not** grant PUBLIC table access. For a monitoring role:

```sql
GRANT SELECT, INSERT, UPDATE, DELETE
  ON pg_slow_snapshot, pg_slow_snapshot_stmt TO monitor_role;
GRANT USAGE, SELECT ON SEQUENCE pg_slow_snapshot_snapshot_id_seq TO monitor_role;
-- Optional visibility: GRANT pg_read_all_stats TO monitor_role;
```

## Initial diagnostics

```sql
SELECT * FROM pg_slow_investigate();                 -- incident (default)
SELECT * FROM pg_slow();                             -- ranking
SELECT pg_slow_report();                             -- JSON
```

## Invocation patterns (conservative starting points)

| Mode | Suggested use | Notes |
|---|---|---|
| `incident` | Ad-hoc / on-call | Low cost (~few ms quiet cluster) |
| `workload` | After deploys / capacity reviews | Add snapshots for regressions |
| `full` | Infrequent deep dive | Highest cost; **not** for continuous polling |

Local validation required — shared CI runners are not hardware benchmarks.

## Snapshots

- Manual only; prune with `pg_slow_prune_snapshots(keep_last, dry_run)`
- Included in extension-aware dumps via `pg_extension_config_dump`
- Retention is an operational choice; start with keep-last N after validating disk use via `pg_slow_storage()`

## Upgrade / backup

```sql
ALTER EXTENSION pg_slow UPDATE TO '1.0.0';
```

See `docs/BACKUP_RESTORE.md`. Target instance needs matching extension files.

## Sharing reports

Review findings for query fragments, role names, and host-specific settings before external share. Not anonymous.
