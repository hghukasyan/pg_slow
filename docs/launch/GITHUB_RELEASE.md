# GitHub release draft — pg_slow 1.0.3

**Tag:** `v1.0.3`  
**SQL-only** PostgreSQL investigation toolkit (14–18). Corrective 1.0.x security/correctness release. **No new diagnostics.**

> **Note for publishers:** Until this tag is published, GitHub still shows **v1.0.0** as Latest. Publish **v1.0.3** and mark it as the latest release. See `docs/launch/SECURITY_UPGRADE_NOTICE.md`.

### Install

```sh
tar xzf pg_slow-1.0.3.tar.gz && cd pg_slow-1.0.3
make && sudo make install
```

```sql
-- postgresql.conf: shared_preload_libraries = 'pg_stat_statements' (restart)
CREATE EXTENSION pg_stat_statements;
CREATE EXTENSION pg_slow;
SELECT extversion FROM pg_extension WHERE extname = 'pg_slow';  -- 1.0.3
SELECT * FROM pg_slow_investigate();
SELECT pg_slow_report();
```

### Upgrade from 1.0.0–1.0.2

```sql
ALTER EXTENSION pg_slow UPDATE TO '1.0.3';
-- After confirmed same-cluster upgrade (not cross-cluster restore):
SELECT pg_slow_bind_local_snapshot_ownership();
GRANT EXECUTE ON FUNCTION pg_slow_snapshot(text, text) TO snapshot_writer_role;
```

Older GitHub **v1.0.0** artifacts lack these fixes — upgrade when 1.0.3 is available. This is not an external security certification.

### Security improvements (implemented)

- Capture-time query redaction; no PUBLIC snapshot EXECUTE; no consumer stmt SELECT
- DEFINER lifecycle with hardened `search_path`; INVOKER diagnostics unchanged in privilege model
- Ownership binding vs historical provenance; no auto-bind on upgrade after restore OID collision
- Admin recovery: `pg_slow_bind_local_snapshot_ownership` / `pg_slow_reassign_snapshot_owner`

### Compatibility

| PostgreSQL | Full installcheck |
|---|---|
| 14–18 | 12/12 |

### Artifact

Rebuild with `./scripts/make_release_archive.sh` from a clean tree at the release commit. Attach `dist/pg_slow-1.0.3.tar.gz` and `.sha256`. Record SHA-256 from that build in the release body.

### Limitations

Not continuous monitoring. No findings ≠ healthy. Restore/ownership review required after cross-cluster dump/restore. Not an external security audit certification.

Full notes: `RELEASE_NOTES_1.0.3.md`
