# Security model (v0.9.0)

## Execution model

- All functions are **SECURITY INVOKER**.
- Functions set `search_path FROM CURRENT` (extension schema + `pg_temp` trailing).
- No background workers, agents, scheduled jobs, or automatic remediation.

## Privileges

| Object | Default |
|---|---|
| Diagnostic functions | `EXECUTE` to `PUBLIC` |
| Snapshot tables / sequence | **no** `PUBLIC` grants |
| Internal helpers | `EXECUTE` to `PUBLIC` (required for nested INVOKER calls); classified **internal** |

Extension owner can use snapshots immediately. Monitoring roles need explicit grants:

```sql
GRANT SELECT, INSERT, UPDATE, DELETE ON pg_slow_snapshot, pg_slow_snapshot_stmt TO monitor_role;
GRANT USAGE, SELECT ON SEQUENCE pg_slow_snapshot_snapshot_id_seq TO monitor_role;
```

Granting `SELECT` on snapshot tables exposes stored historical query text to that role. Prefer API access; APIs redact query text unless the caller has native `pg_stat_statements` visibility (`superuser`, `pg_read_all_stats`, or statement `userid` = `current_user`).

## Snapshot ownership

- `created_by` stores `current_user` at capture time (**role name**, not OID).
- `pg_slow_delete_snapshot` / eligible `pg_slow_prune_snapshots` require:
  - creator match on `current_user`, or
  - table owner (`pg_slow_snapshot.relowner`), or
  - superuser
- Authorization uses **`current_user`** (honors `SET ROLE`).
- Role rename / drop leaves orphaned `created_by` names; table owner/superuser can still delete.

## Sensitive outputs

Potentially sensitive: query text, usernames, client addresses (activity), configuration values, replication slot names, historical workload metadata.

- Configuration reports use an **allowlist** (`pg_slow_config_param_allowed`).
- `pg_slow_report(..., include_query_text => false)` (default) omits query text from evidence.
- Reports are **not** fully anonymous.

Before sharing reports externally, review findings evidence for query fragments, role names, and host-specific settings.

## Production-safety contract

**Read-only diagnostics** (ranking, diagnose, investigate, structural, config, report, blocking, …) do not modify application data, configuration, or statistics, and do not terminate sessions or execute captured SQL.

**Snapshot lifecycle** (`pg_slow_snapshot`, `pg_slow_delete_snapshot`, `pg_slow_prune_snapshots`) writes only extension-owned snapshot objects.

## Audit notes (0.9.0)

| Severity | Finding | Fix |
|---|---|---|
| HIGH | Historical query text returned to any role with table `SELECT` via `pg_slow_delta` | Redact via `pg_slow_visible_query` |
| HIGH | Any role with table `DELETE` could delete others' snapshots via API | Ownership gate on delete/prune |
| MEDIUM | Ownership stored as role name | Documented; owner/superuser orphan recovery |
| INFORMATIONAL | Internal helpers executable by PUBLIC | Required for INVOKER nesting; contract-marked internal |
