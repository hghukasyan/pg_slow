# Hacker News draft

**Title:** Show HN: pg_slow 1.0 – SQL-only PostgreSQL performance investigation (no agents)

**Body:**

I built pg_slow because I wanted prioritized PostgreSQL diagnostics that stay honest about uncertainty — on top of pg_stat_statements / catalogs, without background workers or auto-tuning.

```sql
SELECT * FROM pg_slow_investigate();
SELECT pg_slow_report();
```

v1.0.0 freezes the public SQL API and JSON report schema. Pure SQL extension for PostgreSQL 14–18. Manual snapshots for regressions (latency vs volume separated). SECURITY INVOKER; snapshot ownership; query text redaction.

Measured report latency ~4ms median on a quiet PG17 lab box. Limitations documented: not monitoring-as-a-service, “no findings” ≠ healthy, cross-major queryid comparisons after pg_upgrade are incomparable.

https://github.com/hghukasyan/pg_slow
