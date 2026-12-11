# Security model (v1.0.1)

## Execution model

- All functions are **SECURITY INVOKER**.
- Functions set `search_path FROM CURRENT` (extension schema + `pg_temp` trailing).
- No background workers, agents, scheduled jobs, or automatic remediation.
- Snapshot authorization uses **FORCE RLS** plus ownership APIs — not SECURITY DEFINER — so `CURRENT_USER` / `SET ROLE` remain correct.

## Privileges

| Object | Default |
|---|---|
| Diagnostic functions | `EXECUTE` to `PUBLIC` |
| Snapshot tables / sequence | **no** `PUBLIC` grants |
| Internal helpers | `EXECUTE` to `PUBLIC` (required for nested INVOKER calls); classified **internal** |

Extension owner can use snapshots immediately. Monitoring roles need explicit grants:

```sql
-- 1.0.1+: RLS enforces per-owner access. Prefer no UPDATE on statement counters.
GRANT SELECT, INSERT, DELETE ON pg_slow_snapshot TO monitor_role;
GRANT SELECT, INSERT, DELETE ON pg_slow_snapshot_stmt TO monitor_role;
GRANT UPDATE (captured_at_end, entry_count) ON pg_slow_snapshot TO monitor_role;
GRANT USAGE, SELECT ON SEQUENCE pg_slow_snapshot_snapshot_id_seq TO monitor_role;
```

Do **not** grant unrestricted `UPDATE` on `pg_slow_snapshot_stmt` to monitoring consumers. Existing broad grants remain until revoked by the operator; FORCE RLS still blocks cross-owner row changes.

Granting `SELECT` on snapshot tables exposes stored historical query text **for rows RLS allows**. Prefer API access; APIs redact query text unless the caller has native `pg_stat_statements` visibility (`superuser`, `pg_read_all_stats`, or statement `userid` = `current_user`).

## Snapshot ownership (FIX-001 / FIX-002)

- `created_by_oid` is the authoritative owner identity (`oid` of the capturing role).
- `created_by` is a **display name** only (not used for authorization).
- `pg_slow_can_manage_snapshot(oid)` / delete / prune require:
  - `created_by_oid` equals the current role OID (`current_user`), or
  - table owner (`pg_slow_snapshot.relowner`), or
  - superuser
- Authorization uses **`current_user`** (honors `SET ROLE`).
- Role rename updates the display name on new captures only; existing rows keep their OID.
- Role drop/recreate with the **same name** does **not** inherit prior snapshots (OID mismatch).
- Orphaned snapshots (role gone / OID unresolved after restore) are manageable by table owner / superuser only.
- Ownership guard trigger prevents forging `created_by` / `created_by_oid` on INSERT/UPDATE.
- FORCE RLS applies to table owner as well for row visibility/DML; superusers bypass RLS.

## Sensitive outputs

Potentially sensitive: query text, usernames, client addresses (activity), configuration values, replication slot names, historical workload metadata.

- Configuration reports use an **allowlist** (`pg_slow_config_param_allowed`).
- `pg_slow_report(..., include_query_text => false)` (default) omits query text from evidence.
- Reports are **not** fully anonymous.

Before sharing reports externally, review findings evidence for query fragments, role names, and host-specific settings.

## Production-safety contract

**Read-only diagnostics** (ranking, diagnose, investigate, structural, config, report, blocking, …) do not modify application data, configuration, or statistics, and do not terminate sessions or execute captured SQL.

**Snapshot lifecycle** (`pg_slow_snapshot`, `pg_slow_delete_snapshot`, `pg_slow_prune_snapshots`) writes only extension-owned snapshot objects.

## Audit notes

| Severity | Finding | Status |
|---|---|---|
| CRITICAL | Direct table DML bypassed ownership / redaction (FIX-001) | Fixed in 1.0.1 (FORCE RLS) |
| HIGH | Role-name ownership reuse after drop/recreate (FIX-002) | Fixed in 1.0.1 (`created_by_oid`) |
| HIGH | Historical query text via `pg_slow_delta` without native visibility | Redact via `pg_slow_visible_query` (0.9+) |
| MEDIUM | Cross-cluster / OID-reuse provenance (FIX-005) | Deferred; treat foreign dumps as untrusted |
| MEDIUM | `relocatable = true` with `SET search_path FROM CURRENT` (FIX-006) | Deferred; prefer install-time custom schema |
| INFORMATIONAL | Internal helpers executable by PUBLIC | Required for INVOKER nesting; contract-marked internal |
