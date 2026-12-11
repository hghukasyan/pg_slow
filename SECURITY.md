# Security Policy

## Supported versions

| Version | Supported |
|---|---|
| **1.0.3** | Yes — current release |
| 1.0.0–1.0.2 | No — upgrade to **1.0.3** |
| 0.x | No — unsupported; upgrade to **1.0.3** |

Only the latest **1.0.x** patch on `main` is maintained.

## Security model (summary)

| Surface | Model |
|---|---|
| Read-only diagnostics | Mostly **`SECURITY INVOKER`** |
| Snapshot lifecycle | Narrow **`SECURITY DEFINER`** with fixed `search_path` (`pg_catalog`, extension schema, `pg_temp` last) |

Additional controls:

- Capture redacts statement text/identities to the effective caller; API reads redact again under current authorization.
- `pg_slow_snapshot` is **not** granted to `PUBLIC`; writers need an explicit `EXECUTE` grant.
- Do not grant `SELECT` on `pg_slow_snapshot_stmt` to consumers.
- Snapshot management requires verified ownership binding on this cluster (or table owner / superuser).
- `1.0.2→1.0.3` does **not** auto-bind ownership (cross-cluster restore / OID collision mitigation).
- Configuration reporting uses an explicit parameter allowlist.
- No `ALTER SYSTEM`, reload, restart, terminate/cancel, `DROP INDEX`, `VACUUM`, `ANALYZE`, or `REINDEX` wrappers.

Full model: [`docs/security.md`](docs/security.md).

## Upgrade notice (pre-1.0.3)

Published builds before **1.0.3** lack capture redaction, stmt ACL hardening, non-auto ownership bind, and related fixes. Treat older 1.0.x artifacts as outdated and upgrade.

```sql
ALTER EXTENSION pg_slow UPDATE TO '1.0.3';
GRANT EXECUTE ON FUNCTION pg_slow_snapshot(text, text) TO snapshot_writer_role;
-- After confirmed same-cluster upgrade only:
SELECT pg_slow_bind_local_snapshot_ownership();
```

## Reporting a vulnerability

Open a private security advisory on the GitHub repository, or email the maintainers if advisories are unavailable. Include PostgreSQL version, extension version, and a minimal reproduction.
