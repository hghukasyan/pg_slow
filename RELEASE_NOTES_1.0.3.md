# pg_slow 1.0.3 — Security boundary simplification

Corrective release after 1.0.2. No new diagnostics. Does not rewrite 1.0.2 artifacts.

## Critical

| ID | Summary |
|---|---|
| P0-001 | Snapshot capture redacts query text to the **effective caller** before persistence |
| P0-002 | Prefer EXECUTE-only snapshot APIs; upgrade revokes residual table DML/TRUNCATE from non-owners |
| P0-003 | DEFINER `search_path` = `pg_catalog, <extschema>, pg_temp` |
| P0-004 | Owner-write trigger replaces forgeable direct mutation even with legacy grants |

## Correctness / simplification

| ID | Summary |
|---|---|
| P1-001 | Removed persistent write-gate table; DEFINER + owner-write trigger + revoked DML |
| P1-002 | Delta interval uses start→start observation timestamps |
| P1-003 | Equal `stats_since` can remain VALID despite unrelated dealloc growth |
| P1-004 | `capture_consistent IS DISTINCT FROM TRUE` ⇒ uncertain |
| P1-005 | Store `cluster_system_identifier`; refuse different-cluster compares |

## Upgrade

```sql
ALTER EXTENSION pg_slow UPDATE TO '1.0.3';
```

```sql
-- Recommended after upgrade if monitoring roles still hold table DML:
REVOKE INSERT, UPDATE, DELETE, TRUNCATE ON pg_slow_snapshot, pg_slow_snapshot_stmt FROM monitor_role;
```
