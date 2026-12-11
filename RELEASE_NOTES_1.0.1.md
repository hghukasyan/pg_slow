# pg_slow 1.0.1 — Critical security and correctness

Corrective release. No new diagnostics.

## Fixes

| ID | Summary |
|---|---|
| FIX-001 | RLS on snapshot tables blocks cross-user direct SELECT/UPDATE/DELETE bypass |
| FIX-002 | Owner identity uses `created_by_oid`; same role name after recreate does not inherit |
| FIX-003 | Deallocation between snapshots ⇒ `UNCERTAIN` for shared identities |
| FIX-004 | `interval_mean_plan_time_ms` = Δplan / Δplans |

## Intentional privilege guidance change

Monitoring roles should **not** be granted `UPDATE` on `pg_slow_snapshot_stmt`. Prefer:

```sql
GRANT SELECT, INSERT, DELETE ON pg_slow_snapshot TO monitor_role;
GRANT SELECT, INSERT, DELETE ON pg_slow_snapshot_stmt TO monitor_role;
GRANT UPDATE (captured_at_end, entry_count) ON pg_slow_snapshot TO monitor_role;
```

Existing broad `UPDATE` grants remain until revoked by the operator; RLS still prevents cross-owner row changes.

## Upgrade

```sql
ALTER EXTENSION pg_slow UPDATE TO '1.0.1';
```

Snapshot data preserved. `created_by_oid` backfilled when the role name still exists.

## Remaining (not in 1.0.1 scope / deferred)

- FIX-005..012 tracked for follow-up (relocatability, modular SQL, config perf, etc.)
- Orphaned snapshots (role gone) are manageable by table owner/superuser only
