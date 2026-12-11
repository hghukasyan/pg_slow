# Security model (v1.0.3)

## Boundary (simplified)

1. **Snapshot lifecycle** (`pg_slow_snapshot`, delete, prune, reassign) is narrowly scoped **SECURITY DEFINER**.
2. DEFINER `search_path` is `pg_catalog, <extension schema>, pg_temp` (`pg_temp` last).
3. **Caller identity** under DEFINER uses `current_setting('role')` when `SET ROLE` is active, else `SESSION_USER`.
4. **Query text is redacted at capture** to the effective caller’s native visibility, and again on API read.
5. **No persistent write-gate table.** Direct table mutation is blocked by an owner-write trigger (`CURRENT_USER` must be table owner/superuser) plus FORCE RLS and revoked DML/TRUNCATE for non-owners.
6. Extension is **not relocatable**.

## Roles

| Role class | Intended privileges |
|---|---|
| Read-only diagnostic consumer | `EXECUTE` on diagnostic APIs only |
| Snapshot creator / owner | `EXECUTE` on `pg_slow_snapshot` / delete / prune (PUBLIC by default; may revoke) |
| Snapshot administrator / extension owner | Table ownership; `pg_slow_reassign_snapshot_owner` |
| Monitoring (`pg_read_all_stats`) | Broader live + historical query text where native rules allow |

Do **not** grant `INSERT`/`UPDATE`/`DELETE`/`TRUNCATE` on snapshot tables to monitoring roles.

```sql
REVOKE INSERT, UPDATE, DELETE, TRUNCATE ON pg_slow_snapshot, pg_slow_snapshot_stmt FROM monitor_role;
```

## Ownership

- `VERIFIED` + matching `created_by_oid` ⇒ owner may manage
- `LEGACY_UNVERIFIED` ⇒ table owner/superuser only until `pg_slow_reassign_snapshot_owner`
- `cluster_system_identifier` recorded at capture; cross-cluster compares are rejected when both sides are known and differ
