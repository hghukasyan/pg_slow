# Release gate — pg_slow 1.0.1

**Base revision (published v1.0.0):** `d9b4eb06bb85ad9d7d44befd66856017d4964ba9`  
**Working tree:** local uncommitted 1.0.1 corrective changes (not pushed / not tagged)  
**Verdict:** `READY_FOR_V1_0_1` for FIX-001–004 security/correctness scope

## Issue matrix

| Issue ID | Severity | Confirmed | Root cause | Affected | Reproduction | Fix | Regression test | Result | Remaining limitations |
|---|---|---|---|---|---|---|---|---|---|
| FIX-001 | CRITICAL | Yes | SECURITY INVOKER + table grants without RLS; ownership only in APIs | `pg_slow_snapshot`, `pg_slow_snapshot_stmt`, delete/prune APIs | Two non-superuser roles: direct SELECT/UPDATE/DELETE on foreign snapshots | FORCE RLS + owner policies; keep INVOKER | `sql/pg_slow_fix.sql` | PASS (PG17/18) | Table owner/superuser still manage orphans; operators must revoke legacy broad UPDATE grants |
| FIX-002 | HIGH | Yes | Ownership keyed by role **name** | `created_by`, `pg_slow_can_manage_snapshot` | Drop/recreate role same name → inherited snapshots | `created_by_oid` + immutable ownership guard; name display-only | `pg_slow_fix` role recreate | PASS | OIDs not stable across restore/clusters; orphans → owner/superuser only |
| FIX-003 | HIGH | Yes | Shared identity stayed VALID after dealloc↑ if counters monotonic | `pg_slow_delta` | Evict → reintroduce → exceed counters → compare | `UNCERTAIN` when dealloc increases for present-in-both | Synthetic fixture in `pg_slow_fix` | PASS | Per-entry stats timestamps not universally available; selective reset without dealloc may still misclassify |
| FIX-004 | MEDIUM | Yes | Mean plan time ÷ `delta_calls` | `pg_slow_delta` `interval_mean_plan_time_ms` | Different plans vs calls counts | ÷ `delta_plans` | Synthetic fixture | PASS | Planning-overhead-per-execution is a separate semantic (not this column) |
| FIX-005 | MEDIUM | Deferred | Provenance / OID reuse / cross-cluster | Snapshots, delta | — | — | — | BLOCKED | Do not treat foreign dumps as comparable |
| FIX-006 | MEDIUM | Deferred | `relocatable=true` + `SET search_path FROM CURRENT` | `pg_slow.control`, functions | — | — | — | deferred | Prefer custom-schema install; relocation unsupported in practice |
| FIX-007 | LOW | Deferred | Vacuous assertions in some suites | expected/* | — | Adversarial/exact fixtures added for 001–004 | `pg_slow_fix` | partial | Broader vacuous-assertion sweep not done |
| FIX-008 | LOW | Deferred | Config/full investigation latency | config/investigate paths | — | — | — | BLOCKED | No 1.0.1 perf claim |
| FIX-009 | LOW | Deferred | Volatility / EXCEPTION WHEN OTHERS | public/internal funcs | — | — | — | deferred | |
| FIX-010 | LOW | Deferred | Monolithic install SQL | `sql/pg_slow--1.0.1.sql` | — | Deferred per risk guidance | — | deferred | Historical scripts preserved |
| FIX-011 | LOW | Deferred | Independent scale benchmarks | bench/* | — | — | — | BLOCKED | Reuse 1.0.0 smoke only |
| FIX-012 | MEDIUM | Partial | Release integrity | control/META/Makefile/docs | Local consistency check | Version bumped to 1.0.1; upgrade path present | fresh≡upgrade JSON | PASS local | No push/tag; PG14–16 CI BLOCKED |

## Compatibility matrix

| Check | PG14 | PG15 | PG16 | PG17 | PG18 |
|---|---|---|---|---|---|
| Fresh 1.0.1 installcheck (12 suites) | BLOCKED (no binary) | BLOCKED | BLOCKED | PASS | PASS |
| Upgrade 1.0.0→1.0.1 | BLOCKED | BLOCKED | BLOCKED | PASS (`pg_slow_upgrade` + drift check) | PASS |
| Adversarial role isolation | — | — | — | PASS | PASS |
| Fresh ≡ upgraded function count | — | — | — | PASS (71 / `created_by_oid`) | — |

## Security architecture decisions

1. **Keep SECURITY INVOKER** — SET ROLE / CURRENT_USER semantics stay correct.
2. **FORCE RLS** on snapshot header + stmt tables — smallest secure model vs DEFINER wrappers.
3. **Owner identity = role OID**; `created_by` display-only; no auto-claim of ambiguous legacy rows after name reuse.
4. **Recommended grants** drop stmt UPDATE; intentional privilege guidance change documented.
5. **Orphans** after role drop / cross-cluster restore: table owner / superuser only.

## Benchmarks

| Metric | Status |
|---|---|
| Before/after FIX-008 | Not run (deferred) — no claimed improvement |
| 1.0.0 smoke baseline | Unchanged reference (`bench/RESULTS_1.0.0_smoke.csv`) |
| Fresh vs upgrade | `bench/fresh_vs_upgrade_1.0.1.json` → ok |

## Remaining release blockers (non-blocking for corrective scope)

- Push/tag/CI for PG14–16 not executed (binaries unavailable locally).
- FIX-005/006/008–011 deferred by design for this patch.

## Verdict

**READY_FOR_V1_0_1**

Do not publish until the maintainer explicitly commits, pushes, and runs remote CI.
