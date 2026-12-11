# GitHub release draft — pg_slow 1.0.0

**SQL-only** PostgreSQL investigation toolkit (14–18). Stable public API + JSON report schema 1.0.

### Install

```sh
make && sudo make install
```

```sql
CREATE EXTENSION pg_stat_statements;
CREATE EXTENSION pg_slow;
SELECT * FROM pg_slow_investigate();
SELECT pg_slow_report();
```

### Highlights

- Unified investigation with evidence and explicit uncertainty
- Snapshots / regressions without background collectors
- Contention, structural, and allowlisted configuration diagnostics
- SECURITY INVOKER; snapshot ownership; historical query-text redaction

### Verified

- `make installcheck` on PostgreSQL 17 & 18 (local)
- CI installcheck matrix PostgreSQL 14–18 (RC revision)
- Report median ~4 ms on quiet PG17 lab cluster (`bench/RESULTS_1.0.0_smoke.csv`)

### Limitations

Not continuous monitoring. No findings ≠ healthy. Not anonymous reports. Cross-major `queryid` comparisons after `pg_upgrade` are incomparable.

Full notes: `RELEASE_NOTES_1.0.0.md`
