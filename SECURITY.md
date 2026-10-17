# Security Policy

## Supported versions

| Version | Supported |
|---|---|
| 0.3.x | Yes |
| 0.2.x | Security fixes only |
| 0.1.x | Security fixes only |

## Scope

`pg_slow` is a read-only diagnostic helper over `pg_stat_statements`, plus optional **manual** snapshot storage.

- Functions are `SECURITY INVOKER`.
- Ranking/diagnose/summary APIs do not expand query-text visibility beyond PostgreSQL’s existing `pg_stat_statements` rules.
- Snapshot tables (`pg_slow_snapshot`, `pg_slow_snapshot_stmt`) have **no PUBLIC grants**. Historical query text is potentially sensitive.
- Snapshot APIs require table privileges; prefer granting access to dedicated monitoring roles rather than PUBLIC.

## Reporting a vulnerability

Please open a private security advisory on the GitHub repository, or email the maintainers if advisories are unavailable. Include PostgreSQL version, extension version, and a minimal reproduction.
