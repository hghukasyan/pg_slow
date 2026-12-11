# Security Policy

## Supported versions

| Version | Supported |
|---|---|
| 1.0.x | Yes |
| 0.9.x | Security fixes only |
| 0.8.x | Security fixes only |
| 0.7.x | Security fixes only |
| 0.6.x | Security fixes only |
| 0.5.x | Security fixes only |
| 0.4.x | Security fixes only |
| 0.3.x | Security fixes only |
| 0.2.x | Security fixes only |
| 0.1.x | Security fixes only |

## Scope

`pg_slow` is a read-only diagnostic helper over `pg_stat_statements`, optional manual snapshots, contention views, structural catalog diagnostics, allowlisted configuration observations, and the unified investigation report.

- Functions are `SECURITY INVOKER` with `SET search_path FROM CURRENT`.
- Configuration reporting uses an explicit parameter allowlist; passwords and unrelated secrets are not exposed.
- The extension does not execute `ALTER SYSTEM`, configuration reload, or server restart.
- The extension does not wrap terminate/cancel, DROP INDEX, VACUUM, ANALYZE, or REINDEX.
- Snapshot tables have no PUBLIC grants.
- `pg_slow_snapshot` requires an explicit `EXECUTE` grant (not granted to `PUBLIC`).
- Do not grant `SELECT` on `pg_slow_snapshot_stmt` to consumers; use redacting APIs.
- Snapshot delete/prune is limited to creator, table owner, or superuser.
- Historical query text via snapshot APIs is redacted without native statement-text visibility.
- Monitoring roles are never auto-granted.

See also [`docs/SECURITY_MODEL.md`](docs/SECURITY_MODEL.md).

## Reporting a vulnerability

Please open a private security advisory on the GitHub repository, or email the maintainers if advisories are unavailable. Include PostgreSQL version, extension version, and a minimal reproduction.
