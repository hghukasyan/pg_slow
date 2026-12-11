# Backup and restore

Snapshot tables are registered with `pg_extension_config_dump`, so extension-aware `pg_dump` / `pg_restore` include snapshot rows when dumping the database.

Verified on PostgreSQL 17 with custom-format dump/restore: extension version and named snapshots restored.

Notes:

- Restoring into another cluster requires the same (or newer compatible) extension package installed on the target.
- `created_by` stores role names; missing roles after restore do not block reads, but delete authorization falls back to table owner/superuser.
- Schema-only dumps omit snapshot data by design.
