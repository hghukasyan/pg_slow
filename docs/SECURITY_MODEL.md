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
| Read-only diagnostic consumer | `EXECUTE` on diagnostic APIs only (no `pg_slow_snapshot`) |
| Snapshot creator / owner | Explicit `EXECUTE` on `pg_slow_snapshot`; delete/prune as needed |
| Snapshot administrator / extension owner | Table ownership; `pg_slow_reassign_snapshot_owner`; ambiguous restored ownership |
| Monitoring (`pg_read_all_stats`) | Broader live + historical query text/queryid where native rules allow |

Persistent snapshot creation is **not** granted to `PUBLIC`. Operators must grant writers explicitly:

```sql
GRANT EXECUTE ON FUNCTION pg_slow_snapshot(text, text) TO snapshot_writer_role;
```

Do **not** grant `SELECT`/`INSERT`/`UPDATE`/`DELETE`/`TRUNCATE` on `pg_slow_snapshot_stmt` to consumers. Statement text and query identifiers are exposed only through redacting APIs. Header `SELECT` on `pg_slow_snapshot` may be granted for listing owned snapshots under RLS.

```sql
REVOKE ALL ON TABLE pg_slow_snapshot_stmt FROM monitor_role;
REVOKE INSERT, UPDATE, DELETE, TRUNCATE ON pg_slow_snapshot FROM monitor_role;
```

## Ownership vs historical provenance

| Column | Purpose |
|---|---|
| `ownership_system_identifier` | Management authorization binding to a live cluster |
| `cluster_system_identifier` | Historical capture provenance for interval comparisons only |

- `VERIFIED` + matching `created_by_oid` + matching `ownership_system_identifier` ⇒ owner may manage
- Missing/mismatched **ownership** binding ⇒ table owner/superuser only
- `LEGACY_UNVERIFIED` or NULL ownership binding ⇒ admin-only until `pg_slow_reassign_snapshot_owner`
- Historical `cluster_system_identifier` is **not** used for manage/delete authorization
- Cross-cluster compares are rejected when both historical ids are known and differ; missing historical id marks comparison `UNCERTAIN` (never auto-VALID)
- Upgrade from 1.0.2 does **not** auto-bind ownership (restore-into-another-cluster is indistinguishable from same-cluster upgrade). Unbound `VERIFIED` rows stay admin-only until recovery.
- Upgrade does **not** fabricate historical `cluster_system_identifier`

### Administrative recovery

```sql
-- Same-cluster upgrade only (admin confirms DB was not restored from elsewhere):
SELECT pg_slow_bind_local_snapshot_ownership();           -- all unbound VERIFIED rows
SELECT pg_slow_bind_local_snapshot_ownership('snap_id'); -- one row

-- After restore into another cluster, or for LEGACY_UNVERIFIED / wrong owner:
SELECT pg_slow_reassign_snapshot_owner('snap_name_or_id', 'intended_owner_role');
-- Sets VERIFIED + ownership_system_identifier = this cluster.
-- Does not rewrite historical cluster_system_identifier.
```
