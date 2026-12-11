# Upgrades, backup and restore

## Upgrade

Install the new package files, then:

```sql
ALTER EXTENSION pg_slow UPDATE TO '1.0.3';
```

Supported paths are the chained scripts under `sql/pg_slow--*.sql` (for example `1.0.2--1.0.3`). Fresh install uses `default_version = 1.0.3` from `pg_slow.control`.

### Notes for 1.0.3

- Snapshot rows are preserved.
- Pre-1.0.2 snapshots remain `LEGACY_UNVERIFIED` until `pg_slow_reassign_snapshot_owner`.
- `1.0.2→1.0.3` does **not** auto-bind ownership. After a confirmed same-cluster upgrade:

```sql
SELECT pg_slow_bind_local_snapshot_ownership();
```

- Writers need an explicit grant:

```sql
GRANT EXECUTE ON FUNCTION pg_slow_snapshot(text, text) TO snapshot_writer_role;
```

See [security.md](security.md) and [CHANGELOG.md](../CHANGELOG.md) for the full security history.

## Backup and restore

Snapshot tables are registered with `pg_extension_config_dump`, so extension-aware `pg_dump` / `pg_restore` include snapshot rows when dumping the database.

Notes:

- Restoring into another cluster requires a compatible extension package on the target.
- Snapshot write guards typically require superuser `pg_restore --disable-triggers` (or equivalent) for raw table restore.
- Do not run `pg_slow_bind_local_snapshot_ownership()` after a cross-cluster restore without reviewing ownership; prefer `pg_slow_reassign_snapshot_owner`.
- Schema-only dumps omit snapshot data by design.
- Destination `CREATE EXTENSION` may install the control file’s `default_version` unless the dump records a specific version workflow.

## Release archives

```sh
./scripts/make_release_archive.sh          # packs exact Git revision
shasum -a 256 -c dist/pg_slow-1.0.3.tar.gz.sha256
```
