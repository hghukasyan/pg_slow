# pg_slow 1.0.3 — Security boundary simplification

Corrective release after 1.0.2. No new diagnostics. Does not rewrite 1.0.2 artifacts.
In-place audit corrections applied to the unpublished 1.0.3 candidate (no automatic 1.0.4 bump).

**Release version:** 1.0.3 — bind publish artifacts to the Git tag `v1.0.3` and `dist/pg_slow-1.0.3.tar.gz.provenance.txt`.

## Critical

| ID | Summary |
|---|---|
| P0-001 / FIX-001 | Capture persists only statement identities/text the **effective caller** may see |
| FIX-002 | No consumer `SELECT` on `pg_slow_snapshot_stmt`; APIs redact under **current** authorization |
| FIX-007 | `pg_slow_snapshot` not executable by `PUBLIC` — grant writers explicitly |
| P0-002 | Prefer EXECUTE-only snapshot APIs; upgrade revokes residual table DML/TRUNCATE from non-owners |
| P0-003 | DEFINER `search_path` = `pg_catalog, <extschema>, pg_temp` |
| P0-004 | Owner-write trigger replaces forgeable direct mutation even with legacy grants |
| FIX-004 | Management uses `ownership_system_identifier`; historical `cluster_system_identifier` is comparison-only |
| Upgrade safety | `1.0.2→1.0.3` does **not** auto-bind ownership (restore OID collision); admin `pg_slow_bind_local_snapshot_ownership()` for confirmed same-cluster recovery |
| Recovery | `pg_slow_reassign_snapshot_owner` rebinds ownership to this cluster without rewriting historical provenance |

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

## Install

```sh
tar xzf pg_slow-1.0.3.tar.gz
cd pg_slow-1.0.3
make && sudo make install
```

```sql
-- shared_preload_libraries = 'pg_stat_statements' (restart required)
CREATE EXTENSION pg_stat_statements;
CREATE EXTENSION pg_slow;
SELECT extversion FROM pg_extension WHERE extname = 'pg_slow';  -- 1.0.3
```

## Upgrade

```sql
ALTER EXTENSION pg_slow UPDATE TO '1.0.3';
```

```sql
-- Writers must be granted explicitly:
GRANT EXECUTE ON FUNCTION pg_slow_snapshot(text, text) TO snapshot_writer_role;

-- After a confirmed same-cluster upgrade (not a restore from another cluster):
SELECT pg_slow_bind_local_snapshot_ownership();

-- Or reassign a specific snapshot / LEGACY_UNVERIFIED row:
SELECT pg_slow_reassign_snapshot_owner('snap_name_or_id', 'intended_owner_role');

-- Recommended if monitoring roles still hold table privileges:
REVOKE ALL ON TABLE pg_slow_snapshot_stmt FROM monitor_role;
REVOKE INSERT, UPDATE, DELETE, TRUNCATE ON pg_slow_snapshot FROM monitor_role;
```

Upgrade preserves snapshot rows. Pre-1.0.2 snapshots remain `LEGACY_UNVERIFIED` until reassign. Historical `cluster_system_identifier` is never fabricated on upgrade.

## Verified (this candidate)

- Full `installcheck` (12/12) on PostgreSQL **14–18**
- Real cross-cluster dump/restore + upgrade: destination OID collision does not auto-authorize
- Fresh ≡ upgraded normalized schema equivalence
- Release archive install smoke (extension, investigate, report, authorized snapshots, delta, delete, unauthorized reject)

## Known limitations

- Not continuous monitoring; no automatic remediation or query replay
- “No findings” does not mean the database is healthy
- Table owner/superuser can still read stored statement text directly
- `pg_read_all_stats` may persist broader identities at capture under native rules
- Dump/restore of snapshot tables typically needs superuser `--disable-triggers`
- No external security certification; operators must review grants and restore procedures

## Archive

```sh
./scripts/make_release_archive.sh   # requires clean tree; packs exact Git revision
shasum -a 256 -c dist/pg_slow-1.0.3.tar.gz.sha256
```

Companion files (not required inside the tarball): `dist/pg_slow-1.0.3.tar.gz.sha256`, `dist/pg_slow-1.0.3.tar.gz.provenance.txt`.
