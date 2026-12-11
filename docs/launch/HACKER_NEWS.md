# Hacker News draft — pg_slow 1.0.3

**Title:** Show HN: pg_slow 1.0.3 – SQL-only Postgres investigation (hardened snapshots)

**Body:**

I built pg_slow for prioritized PostgreSQL diagnostics that stay honest about uncertainty — on top of pg_stat_statements / catalogs, without background workers or auto-tuning.

```sql
SELECT * FROM pg_slow_investigate();
SELECT pg_slow_report();
```

1.0.3 is a corrective 1.0.x release (no new diagnostics): capture-time query redaction, no PUBLIC snapshot EXECUTE, and upgrade ownership that does not auto-bind after restore (OID collision safe), with admin bind/reassign for same-cluster recovery.

Pure SQL extension for PostgreSQL 14–18; full installcheck green on all five. Limitations documented: not monitoring-as-a-service, “no findings” ≠ healthy, not an external security audit certification.

https://github.com/hghukasyan/pg_slow
