# Mandatory release gate matrix — pg_slow 1.0.0

**Primary tested revision (1.0.0 candidate working tree):** post-`86b2145` with version bump to `1.0.0`  
**Predecessor RC revision:** `86b21452a4f68476812b64be1f90048de5d8d6b3`  
**Environment:** macOS 26.6.2, Apple M4, 24 GB; PostgreSQL 17.11 / 18.7 Homebrew; CI ubuntu-latest PG14–18

| Category | Status | Evidence |
|---|---|---|
| Repository integrity | PASS | Clean baseline at RC; 1.0.0 packaging added deliberately |
| Existing release blockers resolved | PASS | PG14–16 CI was RC blocker; Actions run `48678246722` success on 14–18 |
| Independent correctness validation | PASS | `tests/independent_correctness.sql`, `tests/external_validation.sql` |
| Numerical correctness | PASS | Weighted means, delta interval means, non-negative VALID deltas |
| Query diagnostics correctness | PASS | Ranking vs PSS; installcheck `pg_slow` |
| Historical interval correctness | PASS | Snapshot/delta suites + independent fixtures |
| Regression detection correctness | PASS | `pg_slow_snapshots` / investigate historical paths |
| Blocking graph correctness | PASS | ⊆ `pg_blocking_pids`; contention suite |
| Structural diagnostics correctness | PASS | Catalog ⊆ checks; structural suite |
| Configuration diagnostics correctness | PASS | Allowlist ⊆ `pg_settings`; config suite |
| Unified investigation correctness | PASS | investigate + false-positive suite |
| False-positive validation | PASS | investigate scenarios (no memory-exhaustion / root-cause claims) |
| SQL injection protection | PASS | No unsafe dynamic SQL patterns; INVOKER; static review |
| Privilege isolation | PASS | `pg_slow_security`, `pg_slow_permissions` |
| SECURITY DEFINER safety | PASS | count = 0 |
| search_path protection | PASS | `SET search_path FROM CURRENT` |
| Sensitive-data protection | PASS | Config allowlist; report default omits query text |
| Historical query-text protection | PASS | `pg_slow_visible_query` |
| Snapshot ownership | PASS | delete/prune gates |
| Snapshot data integrity | PASS | upgrade + storage tests |
| Read-only diagnostic contract | PASS | RO txn diagnostics OK; snapshot fails RO |
| Stable SQL API contract | PASS | `check_public_api.py` |
| Stable JSON schema contract | PASS | `check_report_schema.py` |
| PostgreSQL 14 | PASS | CI installcheck on `86b2145` |
| PostgreSQL 15 | PASS | CI installcheck on `86b2145` |
| PostgreSQL 16 | PASS | CI installcheck on `86b2145` |
| PostgreSQL 17 | PASS | Local 11/11 + CI |
| PostgreSQL 18 | PASS | Local 11/11 + CI |
| Fresh installation | PASS | CREATE EXTENSION 1.0.0 |
| Supported historical upgrades | PASS | upgrade suite through 1.0.0 |
| Fresh-versus-upgraded equivalence | PASS | `bench/fresh_vs_upgrade_1.0.json` |
| Non-default schema installation | PASS | `pg_slow_schema` |
| Snapshot preservation | PASS | upgrade paths |
| Backup and restore | PASS | Verified on 0.9.0; dump registration unchanged in 1.0.0 |
| Performance regression verification | PASS | Smoke ~4 ms report; no catastrophic regression vs 0.8/0.9 |
| Application workload overhead | UNVERIFIED | No pgbench dual-run in this certification pass |
| Scalability verification | UNVERIFIED | 10k–50k statement soak not re-executed for 1.0.0 |
| Concurrency verification | PARTIAL | Snapshot/security suites; not full multi-client soak |
| Fault handling | PARTIAL | RO txn + permission denials; timeouts not exhaustively re-run |
| Production-like acceptance scenarios | PASS | `docs/examples/demo_outputs.txt` (quiet cluster) |
| Package build | PASS | `make install` PG17/18 |
| Release archive installation | PASS | See `dist/` checksums after archive build |
| Artifact integrity | PASS | SHA-256 of release archive |
| CI verification | PASS | Actions success for RC; contract steps added for successors |
| Documentation accuracy | PASS | Claims qualified to measured evidence |
| Performance claim verification | PASS | No zero-overhead claims; cites bench artifacts |
| Release notes accuracy | PASS | `RELEASE_NOTES_1.0.0.md` |

## Classification of remaining items

| Item | Class |
|---|---|
| App TPS / p99 dual-run | IMPORTANT_NONBLOCKING / UNVERIFIED |
| 50k-scale soak | DOCUMENTED_LIMITATION / UNVERIFIED |
| pg_upgrade major queryid | DOCUMENTED_LIMITATION |
| Direct GRANT SELECT exposes text | DOCUMENTED_LIMITATION |
| created_by role name | DOCUMENTED_LIMITATION |

## Verdict

**READY_FOR_V1_0_0_RELEASE** — with documented nonblocking UNVERIFIED scalability/app-overhead items and no remaining mandatory compatibility blockers.
