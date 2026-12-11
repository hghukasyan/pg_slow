# pg_slow 1.0.3 — Security boundary simplification

Corrective release after 1.0.2. No new diagnostics. Does not rewrite 1.0.2 artifacts.
In-place audit corrections applied to the unpublished 1.0.3 candidate (no automatic 1.0.4 bump).

## Critical

| ID | Summary |
|---|---|
| P0-001 / FIX-001 | Capture persists only statement identities/text the **effective caller** may see |
| FIX-002 | No consumer `SELECT` on `pg_slow_snapshot_stmt`; APIs redact under **current** authorization |
| FIX-007 | `pg_slow_snapshot` not executable by `PUBLIC` — grant writers explicitly |
| P0-002 | Prefer EXECUTE-only snapshot APIs; upgrade revokes residual table DML/TRUNCATE from non-owners |
| P0-003 | DEFINER `search_path` = `pg_catalog, <extschema>, pg_temp` |
| P0-004 | Owner-write trigger replaces forgeable direct mutation even with legacy grants |
| FIX-004 | Ownership requires matching `cluster_system_identifier` (admin for ambiguous restore) |

## Correctness / simplification

| ID | Summary |
|---|---|
| FIX-003 | Resolve `pg_stat_statements` via extension catalog (cross-schema) |
| FIX-005 | Self-compare / zero / overlapping intervals ⇒ `UNCERTAIN` (no confident rates) |
| FIX-006 | Missing cluster identifiers ⇒ uncertain comparison (not verified compatible) |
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
-- Writers must be granted explicitly:
GRANT EXECUTE ON FUNCTION pg_slow_snapshot(text, text) TO snapshot_writer_role;

-- Recommended after upgrade if monitoring roles still hold table privileges:
REVOKE ALL ON TABLE pg_slow_snapshot_stmt FROM monitor_role;
REVOKE INSERT, UPDATE, DELETE, TRUNCATE ON pg_slow_snapshot FROM monitor_role;
```
