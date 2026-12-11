# Security / upgrade notice — pre-1.0.3 releases

**Status as of preparation:** GitHub Releases still lists **`v1.0.0`** as the only published / Latest release. **v1.0.3 is not yet published** on GitHub Releases at the time of this note.

## Affected

| Artifact | Status |
|---|---|
| GitHub Release **v1.0.0** | Outdated — missing later 1.0.x security/correctness fixes |
| Extension builds **1.0.0–1.0.2** | Do not treat as current; upgrade to **1.0.3** |
| All **0.x** | Unsupported |

Do **not** claim these older versions are secure relative to the 1.0.3 hardening set.

## Issues addressed in 1.0.3 (high level)

- Capture-time query text / queryid redaction to the effective caller
- No consumer `SELECT` on `pg_slow_snapshot_stmt`; API redaction under current auth
- `pg_slow_snapshot` not executable by `PUBLIC`
- Snapshot management vs historical cluster provenance separated
- Upgrade path does not auto-bind ownership after restore (OID collision)
- DEFINER `search_path` hardening on lifecycle paths; owner-write immutability

## Recommended action

1. When **v1.0.3** is published, install or upgrade to it.
2. Until then, treat **v1.0.0** (and any interim 1.0.1/1.0.2 installs) as requiring upgrade planning; restrict who can execute snapshot APIs and who can `SELECT` snapshot stmt tables.
3. After upgrade:

```sql
ALTER EXTENSION pg_slow UPDATE TO '1.0.3';
-- Confirmed same-cluster only:
SELECT pg_slow_bind_local_snapshot_ownership();
GRANT EXECUTE ON FUNCTION pg_slow_snapshot(text, text) TO snapshot_writer_role;
REVOKE ALL ON TABLE pg_slow_snapshot_stmt FROM PUBLIC;
REVOKE ALL ON TABLE pg_slow_snapshot_stmt FROM monitor_role;
```

Full notes: [`RELEASE_NOTES_1.0.3.md`](../../RELEASE_NOTES_1.0.3.md) · [`SECURITY.md`](../../SECURITY.md)
