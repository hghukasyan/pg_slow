# Release gate — pg_slow 0.9.0 RC

## Verdict: **READY FOR RC** (local PG17 verified)

| Gate | Status | Evidence |
|---|---|---|
| Installcheck (10 suites) | PASS | `make installcheck` on PostgreSQL 17.11 |
| Fresh vs upgraded drift | PASS | `bench/fresh_vs_upgrade_0.9.json` — 69 funcs / tables identical |
| API contract | PASS | `tests/contracts/check_public_api.py` |
| Security DEFINER count | PASS | 0 |
| Snapshot ownership gate | PASS | `pg_slow_security` |
| Historical query redaction | PASS | `pg_slow_security` under `SET ROLE` |
| External/native validation | PASS | `tests/external_validation.sql` |
| Dump/restore snapshots | PASS | `pg_dump`/`pg_restore` preserved `bak_test` |
| Perf smoke vs 0.8.0 | PASS* | `bench/RESULTS_0.9.0_smoke.json` (~4.2 ms report median; no catastrophic regression) |
| CI matrix PG14–18 | UNVERIFIED locally | Workflow present; run on push |
| pg_upgrade major migration | UNVERIFIED | Document queryid as incomparable across majors |
| Docker PG14–16 soak | BLOCKED locally | No Docker in this environment |

\*Correctness/security prioritized over microbenchmark parity.

## Remaining limitations (acceptable for RC → 1.0.0)

1. `created_by` is a role **name**; renames orphan ownership (table owner/superuser recovery).
2. Direct `SELECT` after explicit table GRANT still exposes stored query text.
3. Reports are not anonymous.
4. Cross-major `queryid` historical comparisons must be treated as incomparable.
5. Quantitative marketing claims must continue to cite `bench/RESULTS_0.8.0.*` methodology; do not claim zero overhead.

## Maintainer checklist before tag

- [ ] CI green on PG 14–18
- [ ] Review `CHANGELOG.md` / `RELEASE_NOTES_0.9.0.md`
- [ ] Confirm no secrets in dump artifacts under `bench/`
- [ ] Tag `v0.9.0` only after explicit maintainer approval (not automated here)
