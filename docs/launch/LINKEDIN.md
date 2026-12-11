# LinkedIn draft

I just tagged the engineering milestone I’ve been building toward with **pg_slow 1.0.0** — a SQL-only PostgreSQL extension for performance investigation.

The problem I kept hitting: `pg_stat_statements` and catalogs already have the evidence, but turning them into a prioritized, honest investigation still means a lot of custom SQL — and it’s easy to over-claim (CPU, disk, “root cause”, “healthy”).

pg_slow stays intentionally small:

- pure SQL / PL/pgSQL (no C, no agents, no auto-tuning)
- `pg_slow_investigate()` / `pg_slow_report()` as primary entry points
- manual snapshots for regressions (latency vs volume kept separate)
- SECURITY INVOKER, snapshot ownership, query-text visibility aligned with PostgreSQL rules

v1.0.0 freezes the public API and JSON report schema for 1.x. Verified with installcheck on PostgreSQL 14–18 (CI) and local 17/18 runs. Measured report latency is a few milliseconds on a quiet lab cluster — not “zero overhead.”

Limitations are documented on purpose: no continuous monitoring, no automatic remediation, and “no findings” never means the database is healthy.

Repo: https://github.com/hghukasyan/pg_slow
