# GitHub release draft — pg_slow 1.0.3

**Tag:** `v1.0.3`  
**Commit:** `040a3e1ce0ff7dc842cfd85732e618524cd0b6fc`  
**SQL-only** PostgreSQL investigation toolkit (14–18). Corrective 1.0.x security/correctness release. No new diagnostics.

### Install

```sh
tar xzf pg_slow-1.0.3.tar.gz && cd pg_slow-1.0.3
make && sudo make install
```

```sql
-- postgresql.conf: shared_preload_libraries = 'pg_stat_statements' (restart)
CREATE EXTENSION pg_stat_statements;
CREATE EXTENSION pg_slow;
SELECT * FROM pg_slow_investigate();
SELECT pg_slow_report();
```

### Upgrade

```sql
ALTER EXTENSION pg_slow UPDATE TO '1.0.3';
-- After confirmed same-cluster upgrade (not cross-cluster restore):
SELECT pg_slow_bind_local_snapshot_ownership();
GRANT EXECUTE ON FUNCTION pg_slow_snapshot(text, text) TO snapshot_writer_role;
```

### Security improvements (verified)

- Capture-time query text/queryid redaction to the effective caller
- No `PUBLIC` EXECUTE on `pg_slow_snapshot`; no consumer SELECT on stmt storage
- Management vs historical cluster identifiers separated; upgrade does not auto-bind ownership
- Admin recovery: `pg_slow_bind_local_snapshot_ownership` / `pg_slow_reassign_snapshot_owner`
- DEFINER `search_path` hardening on lifecycle paths; owner-write immutability

### Compatibility

| PostgreSQL | Full installcheck |
|---|---|
| 14 | 12/12 |
| 15 | 12/12 |
| 16 | 12/12 |
| 17 | 12/12 |
| 18 | 12/12 |

### Artifact

- `pg_slow-1.0.3.tar.gz`
- SHA-256: `0ae27b1b5f6bf1af7af6ecc8603a3d75c3cb707265396cf4958cb690c66436ef`

### Limitations

Not continuous monitoring. No findings ≠ healthy. Not an external security certification. Cross-major `queryid` compares after `pg_upgrade` are incomparable. Review ownership after restore from another cluster.

Full notes: `RELEASE_NOTES_1.0.3.md`
