# pg_slow 0.9.0 — Release Candidate

Final RC before 1.0.0. Focus: security, API stability, distribution, and operational reliability. **No new major diagnostics.**

## Highlights

- Stable public API inventory + automated contract check (`tests/contracts/`)
- Historical query-text redaction aligned with `pg_stat_statements` visibility
- Snapshot delete/prune ownership gates (creator, table owner, or superuser)
- Documented versioning, security model, identifier registry, JSON report schema
- Upgrade path `0.8.0 → 0.9.0` (and verified chains through prior versions)
- Privilege / production-safety regression test (`pg_slow_security`)

## Upgrade

```sql
ALTER EXTENSION pg_slow UPDATE TO '0.9.0';
```

Snapshot rows and public signatures are preserved. Installations with shared monitoring roles that previously deleted each others' snapshots will now require creator/owner/superuser authorization.

## Limitations (documented, not blockers for RC)

- PostgreSQL 14–16 install matrix in CI; local verification centers on 17/18 where available
- `created_by` is a role **name**; renames orphan ownership until table owner cleans up
- Direct `SELECT` on snapshot tables (after explicit GRANT) still exposes stored text — do not grant broadly
- `pg_upgrade` cross-major `queryid` comparability: **UNVERIFIED / treat as incomparable**
- Large-schema soak benchmarks: reuse 0.8.0 methodology; security gates add negligible INVOKER checks

## Not in scope

Automatic monitoring, remediation, C code, new runtime dependencies, background workers.
