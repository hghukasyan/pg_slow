# PostgreSQL community introduction draft

**Subject:** pg_slow 1.0.0 — SQL-only investigation helper over pg_stat_statements

pg_slow is a PostgreSQL extension (14–18) that organizes existing statistics into investigation findings with explicit observation statuses. It complements native views rather than replacing them:

- ranking / diagnose over `pg_stat_statements`
- optional manual snapshots for interval deltas and regressions
- live blocking via `pg_blocking_pids` / activity
- structural catalog observations and allowlisted `pg_settings` context
- unified `pg_slow_investigate` / `pg_slow_report` (JSONB schema 1.0)

Design constraints: SQL-only, SECURITY INVOKER, no background workers, no automatic remediation, no automatic execution of captured queries.

Stable 1.0.0 freezes the documented public API for 1.x. Installcheck coverage includes PostgreSQL 14–18 (CI) with additional local verification on 17/18.

Feedback welcome on diagnostic accuracy and false-positive wording.

Repo: https://github.com/hghukasyan/pg_slow
