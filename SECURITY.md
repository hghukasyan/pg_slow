# Security Policy

## Supported versions

| Version | Supported |
|---|---|
| **1.0.3** | Yes — current release |
| 1.0.0–1.0.2 | No — upgrade to **1.0.3** |
| 0.x | No — unsupported; upgrade to **1.0.3** |

Only the latest **1.0.x** patch on `main` is maintained. Older 1.0.x and all 0.x lines do not receive further security patches.

## Security architecture (actual)

`pg_slow` is **not** “all `SECURITY INVOKER`.”

| Surface | Model |
|---|---|
| Read-only diagnostics (`pg_slow`, investigate, report, contention, structural, config helpers) | Mostly **`SECURITY INVOKER`** — caller privileges only |
| Snapshot lifecycle (capture, delete, prune, reassign, bind-local ownership, delta that mutates nothing but reads owned rows via DEFINER paths) | Narrowly scoped **`SECURITY DEFINER`** with fixed `search_path` (`pg_catalog`, extension schema, `pg_temp` last) |

Additional controls:

- Configuration reporting uses an explicit parameter allowlist; passwords and unrelated secrets are not exposed.
- The extension does not execute `ALTER SYSTEM`, reload, restart, terminate/cancel wrappers, `DROP INDEX`, `VACUUM`, `ANALYZE`, or `REINDEX`.
- `pg_slow_snapshot` is **not** granted to `PUBLIC`; writers need an explicit `EXECUTE` grant.
- Do not grant `SELECT` on `pg_slow_snapshot_stmt` to consumers; use redacting APIs.
- Snapshot management requires verified ownership binding on this cluster (or table owner / superuser).
- Historical query text/queryid via APIs follows **current** native visibility; capture also redacts to the effective caller at snapshot time.
- Monitoring roles are never auto-granted.

See [`docs/SECURITY_MODEL.md`](docs/SECURITY_MODEL.md) for ownership, recovery, and restore limits.

## Older published releases

If GitHub still lists **v1.0.0** (or any pre-1.0.3 build) as Latest, treat it as **affected / outdated**. Known 1.0.3 fixes (capture redaction, stmt ACL, non-auto ownership bind on upgrade, explicit snapshot EXECUTE, and related hardening) are missing from those artifacts. Upgrade to **v1.0.3** when published.

## Reporting a vulnerability

Please open a private security advisory on the GitHub repository, or email the maintainers if advisories are unavailable. Include PostgreSQL version, extension version, and a minimal reproduction.
