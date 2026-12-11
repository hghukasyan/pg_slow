# Security model (v1.0.2)

## Execution model

- Diagnostic APIs remain **SECURITY INVOKER**.
- Snapshot lifecycle (`pg_slow_snapshot`, `pg_slow_delete_snapshot`, `pg_slow_prune_snapshots`, `pg_slow_reassign_snapshot_owner`) uses narrowly scoped **SECURITY DEFINER** plus a non-PUBLIC write-gate table.
- Caller identity under DEFINER uses `current_setting('role')` when `SET ROLE` is active, otherwise `SESSION_USER`.
- Functions set `search_path FROM CURRENT` (extension schema + `pg_temp` trailing).
- Extension is **not relocatable** (`relocatable = false`); custom-schema install is supported.

## Privileges

| Object | Default |
|---|---|
| Diagnostic functions | `EXECUTE` to `PUBLIC` |
| Snapshot tables / sequence / write-gate | **no** `PUBLIC` grants |
| Internal helpers | `EXECUTE` to `PUBLIC` where required for INVOKER nesting |

Recommended monitoring grants (EXECUTE-only for snapshots):

```sql
-- Prefer no table DML. Lifecycle APIs are DEFINER + write-gated.
GRANT USAGE, SELECT ON SEQUENCE pg_slow_snapshot_snapshot_id_seq TO monitor_role; -- optional
-- Do not grant INSERT/UPDATE/DELETE on snapshot tables.
-- Optional SELECT may expose historical query text; prefer APIs.
```

Operators upgrading from 1.0.0/1.0.1 docs that granted table DML should:

```sql
REVOKE INSERT, UPDATE, DELETE ON pg_slow_snapshot, pg_slow_snapshot_stmt FROM monitor_role;
```

Write-gate + FORCE RLS still block unauthorized mutation even if legacy grants remain.

## Snapshot ownership

- `created_by_oid` + `ownership_state`:
  - `VERIFIED` — captured under 1.0.2+; owner OID may manage
  - `LEGACY_UNVERIFIED` — upgraded rows; only table owner/superuser until `pg_slow_reassign_snapshot_owner`
- `created_by` is display-only
- Role recreate with the same name does not inherit VERIFIED ownership of foreign OIDs
- FORCE RLS on header + stmt tables; stmt policies qualify `pg_slow_snapshot_stmt.snapshot_id`

## Query text

- APIs redact via `pg_slow_visible_query` using **effective role** (SET ROLE aware)
- Snapshot ownership does not grant query-text visibility
- Direct `SELECT` on `pg_slow_snapshot_stmt.query` remains a residual risk if that privilege is granted

## Production-safety contract

Read-only diagnostics do not modify application data. Snapshot APIs write only extension-owned snapshot objects through the write-gate.
