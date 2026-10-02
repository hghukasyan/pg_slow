# Security Policy

## Supported versions

| Version | Supported |
|---|---|
| 0.2.x | Yes |
| 0.1.x | Security fixes only |

## Scope

`pg_slow` is a read-only SQL helper over `pg_stat_statements`. It must never execute captured query text, modify plans, or terminate sessions. Functions are `SECURITY INVOKER` and do not expand query-text visibility beyond PostgreSQL’s existing `pg_stat_statements` rules.

## Reporting a vulnerability

Please open a private security advisory on the GitHub repository, or email the maintainers if advisories are unavailable. Include PostgreSQL version, extension version, and a minimal reproduction.
