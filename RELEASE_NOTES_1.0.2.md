# pg_slow 1.0.2 — Security and correctness hardening

Corrective release after 1.0.1. No new diagnostics. Does not rewrite the published 1.0.1 SQL artifacts.

## Critical fixes

| ID | Summary |
|---|---|
| P0-001 | Qualify `pg_slow_snapshot_stmt` RLS (`h.snapshot_id = pg_slow_snapshot_stmt.snapshot_id`) |
| P0-002 | Write-gate + scoped SECURITY DEFINER lifecycle; direct DML blocked even with legacy grants |
| P0-003 | Pre-1.0.2 rows marked `LEGACY_UNVERIFIED`; `pg_slow_reassign_snapshot_owner()` for admins |
| P0-004 | Query-text APIs use effective-role visibility; ownership does not grant text access |

## Correctness

| ID | Summary |
|---|---|
| P1-001 | Feature-detected `stats_since` continuity → `COUNTER_RESET` / `UNCERTAIN` |
| P1-002 | Capture consistency flags when stats metadata changes mid-capture |
| P1-003 | Non-`VALID` delta rows no longer expose interval counter differences |
| P1-004 | `relocatable = false` (custom-schema install still supported) |

## Intentional privilege migration

Monitoring roles should **not** rely on table DML. Prefer EXECUTE-only on snapshot APIs:

```sql
REVOKE INSERT, UPDATE, DELETE ON pg_slow_snapshot, pg_slow_snapshot_stmt FROM monitor_role;
-- Optional: keep SELECT only if needed; query text may still be exposed via SELECT.
```

Existing grants are not auto-revoked from named roles. Write-gate + RLS still block unauthorized mutation.

## Upgrade

```sql
ALTER EXTENSION pg_slow UPDATE TO '1.0.2';
```

Chains `1.0.0 → 1.0.1 → 1.0.2`. Snapshot rows preserved. Legacy ownership requires admin reassignment for non-owner access.
