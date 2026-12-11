# Security model (v1.0.3)

## Architecture summary

| Concern | Mechanism |
|---|---|
| Read-only diagnostics | `SECURITY INVOKER` — no privilege escalation |
| Privileged snapshot lifecycle | Narrow `SECURITY DEFINER` + hardened `search_path` |
| Caller identity under DEFINER | `current_setting('role')` when `SET ROLE` is active, else `SESSION_USER` |
| Query visibility | Redact at **capture** and again on API **read** to effective caller’s native rights |
| Direct table mutation | Owner-write trigger + FORCE RLS + revoked DML/TRUNCATE for non-owners |
| Relocatability | `relocatable = false` |

## Read-only diagnostics

Ranking, investigate, report, contention, structural, and configuration helpers run as the caller. They cannot see more statement text or activity than the caller’s PostgreSQL privileges allow (`pg_stat_statements`, `pg_stat_activity`, catalogs, allowlisted `pg_settings`).

## Privileged snapshot lifecycle

These entry points are `SECURITY DEFINER` (extension owner) with fixed `search_path`:

- `pg_slow_snapshot`
- `pg_slow_delete_snapshot` / prune helpers
- `pg_slow_reassign_snapshot_owner`
- `pg_slow_bind_local_snapshot_ownership`
- Related delta/header paths that authorize via ownership helpers

Authorization still checks the **effective** caller. DEFINER is used to implement RLS-safe lifecycle and consistent ownership checks—not to bypass PostgreSQL role security for arbitrary SQL.

Persistent snapshot creation is **not** granted to `PUBLIC`:

```sql
GRANT EXECUTE ON FUNCTION pg_slow_snapshot(text, text) TO snapshot_writer_role;
```

```sql
REVOKE ALL ON TABLE pg_slow_snapshot_stmt FROM monitor_role;
REVOKE INSERT, UPDATE, DELETE, TRUNCATE ON pg_slow_snapshot FROM monitor_role;
```

Header `SELECT` on `pg_slow_snapshot` may be granted so owners can list their rows under RLS.

## Historical query visibility

- At capture, only statement identities/text the effective caller may see are stored.
- On historical API read, results are redacted again under **current** authorization (ownership alone does not expand visibility).
- Table owner / superuser can still read stored stmt rows directly if they hold table privileges—do not grant stmt `SELECT` to consumers.

## Ownership authorization

| Column | Purpose |
|---|---|
| `ownership_system_identifier` | Management binding to a **live** cluster |
| `cluster_system_identifier` | Historical capture provenance for comparisons only |
| `created_by_oid` / `ownership_state` | Owner OID + `VERIFIED` / `LEGACY_UNVERIFIED` |

Rules:

- Manage/delete: `VERIFIED` + matching `created_by_oid` + matching **ownership** system id
- Missing/mismatched ownership binding → table owner / superuser only
- `LEGACY_UNVERIFIED` → admin recovery required
- Historical `cluster_system_identifier` is **not** used for manage authorization
- Cross-cluster compares: known differing historical ids → rejected; missing historical id → `UNCERTAIN` (never auto-`VALID`)
- `1.0.2→1.0.3` does **not** auto-bind ownership (restore into another cluster is indistinguishable from same-cluster upgrade)

## Administrative recovery

```sql
-- Confirmed same-cluster upgrade only (not a restore from elsewhere):
SELECT pg_slow_bind_local_snapshot_ownership();
SELECT pg_slow_bind_local_snapshot_ownership('snap_name_or_id');

-- Wrong owner, LEGACY_UNVERIFIED, or post-restore reassignment:
SELECT pg_slow_reassign_snapshot_owner('snap_name_or_id', 'intended_owner_role');
-- Sets VERIFIED + ownership_system_identifier = this cluster
-- Does not rewrite historical cluster_system_identifier
```

## Known restore limitations

- `pg_dump` of a database does not record extension **version** in `CREATE EXTENSION`; restore may install `default_version` from the control file on the destination.
- Snapshot table write guards block raw `COPY` unless the restore session disables user triggers (superuser `pg_restore --disable-triggers` or equivalent).
- Restoring without disabling triggers can rewrite `created_by` via the owner-guard trigger to the restoring role.
- After restore onto another cluster, do **not** run `pg_slow_bind_local_snapshot_ownership()` without reviewing OID/name collisions; prefer explicit `pg_slow_reassign_snapshot_owner`.
- Role OID reuse on the destination can make a different principal match `created_by_oid`; unbound ownership after upgrade is intentional mitigation until an administrator binds or reassigns.

## Role classes

| Role class | Intended privileges |
|---|---|
| Read-only diagnostic consumer | `EXECUTE` on diagnostic APIs only (no snapshot capture) |
| Snapshot creator / owner | Explicit `EXECUTE` on snapshot lifecycle; header `SELECT` as needed |
| Snapshot administrator / extension owner | Table ownership; bind / reassign; recover ambiguous rows |
| Monitoring (`pg_read_all_stats`) | Broader live + historical text where native rules allow |
