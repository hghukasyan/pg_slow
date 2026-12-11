# LinkedIn draft — pg_slow 1.0.3

Shipping **pg_slow 1.0.3**, a corrective release of the SQL-only PostgreSQL investigation toolkit I’ve been hardening for 1.0.x.

Still intentionally small:

- pure SQL / PL/pgSQL (no C agents, no auto-tuning)
- `pg_slow_investigate()` / `pg_slow_report()` as primary entry points
- manual snapshots for regressions
- capture-time query redaction, explicit snapshot writer grants, and safer upgrade ownership after restore

What 1.0.3 tightens: management ownership is not auto-bound on upgrade (avoids OID-collision authorization after restore into another cluster), with administrator-controlled recovery when you confirm same-cluster continuity. Verified with full installcheck on PostgreSQL 14–18.

Limitations stay documented: not continuous monitoring, no automatic remediation, and “no findings” never means healthy. This is engineering verification — not an external security certification.

Repo: https://github.com/hghukasyan/pg_slow  
Release notes: https://github.com/hghukasyan/pg_slow/blob/main/RELEASE_NOTES_1.0.3.md
