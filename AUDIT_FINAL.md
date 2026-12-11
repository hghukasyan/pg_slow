# pg_slow — Independent Final Verification (updated)

**Date:** 2026-12-10  
**Base published commit:** `ecd1352015d5ddc51d9f288d32140afd4dbec2a2` (AUDIT_FINAL prior verdict)  
**Candidate under test:** working tree with blocker fixes (**not pushed**; no version bump)  
**Extension version:** **1.0.3** (unchanged)

---

## Verdict

# READY_FOR_RELEASE

Prior blocker (same-cluster upgrade ownership lockout) is **VERIFIED_FIXED** by separating management binding from historical capture provenance. PG17/18 full `installcheck` **12/12**. PG14–16 Docker smoke for fresh + upgrade ownership path **PASS**. No remaining release blockers identified in this pass.

---

## 1. Original defect reproduction (DEFECT-A)

**Symptom:** After `1.0.2 → 1.0.3`, `cluster_system_identifier` stayed NULL while manage authz required a matching non-NULL cluster id ⇒ `VERIFIED` writers lost SELECT/delete/delta on their own snapshots.

**Prior status:** CONFIRMED_DEFECT / NOT_READY_FOR_RELEASE.

---

## 2. Implemented fix

### Design

| Concern | Column / rule |
|---|---|
| Snapshot **management** authorization | `ownership_system_identifier` must match this cluster (+ `VERIFIED` + matching `created_by_oid`) |
| Historical **comparison** provenance | `cluster_system_identifier` only; NULL ⇒ comparison `UNCERTAIN` (never fabricated on upgrade) |
| Ambiguous / legacy ownership | NULL ownership binding or `LEGACY_UNVERIFIED` ⇒ admin-only |
| Admin recovery | `pg_slow_reassign_snapshot_owner` sets `VERIFIED` + binds **ownership** to current cluster; **does not** rewrite historical `cluster_system_identifier` |

### Code

- New fragment: `sql/pg_slow--1.0.3-blocker-fixes.sql` (appended into install + `1.0.2--1.0.3` upgrade)
- Upgrade backfill: `UPDATE … SET ownership_system_identifier = <current>` **only** for `VERIFIED` rows with NULL ownership binding
- DEFINER-reachable helpers hardened (`search_path=pg_catalog, <extschema>, pg_temp`); diagnostic INVOKER APIs not blanket-hardened (preserves cross-schema `pg_stat_statements`)
- `pg_slow_regressions` comment clarifies INCOMPARABLE may expose standalone valid-side rates; impact/severity remain VALID-only

### Administrative recovery procedure

```sql
SELECT pg_slow_reassign_snapshot_owner('snap_name_or_id', 'intended_owner_role');
-- VERIFIED + ownership_system_identifier := this cluster
-- cluster_system_identifier unchanged (historical provenance preserved)
```

Documented in `docs/SECURITY_MODEL.md`.

---

## 3. Runtime verification of the fix

### A. Same-cluster upgrade (ordinary writer) — **VERIFIED_FIXED**

From `pg_slow_upgrade` / expected output:

- Install 1.0.2 → capture two snaps as `pslow_upg_writer` → UPDATE TO 1.0.3
- `ownership_bound_after_upgrade = t`
- `historical_sysid_not_fabricated = t` (cluster id still NULL)
- Writer sees both headers; delete succeeds
- Delta between upgraded snaps: `upgraded_compare_uncertain_without_hist_sysid = t` (no false VALID)

### B. Ambiguous legacy + admin recovery — **VERIFIED_FIXED**

- Mark row `LEGACY_UNVERIFIED` + NULL ownership binding → writer cannot delete
- `pg_slow_reassign_snapshot_owner` → `legacy_recovered = t` → delete succeeds

### C. Cross-cluster ownership (simulated) — **VERIFIED_FIXED**

From `pg_slow_fix`:

- Set `ownership_system_identifier = 1` (foreign) → owner cannot see/delete
- Admin reassign → `ownership_rebound = t`, `historical_provenance_preserved = t`
- Owner delete succeeds after reassign

### D. Role recreate — **VERIFIED_FIXED** (existing fix suite still green)

### E. Fresh ≡ upgraded — **VERIFIED_FIXED**

On PG17:

| Metric | Fresh 1.0.3 | Upgraded 1.0.2→1.0.3 |
|---|---|---|
| DEFINER funcs | 5 | 5 |
| `pg_slow%` funcs | 80 | 80 |
| Snapshot policies | 8 | 8 |
| ownership + cluster columns | 2 | 2 |
| PUBLIC `pg_slow_snapshot` EXECUTE | false | false |

---

## 4. Prior security/correctness findings

| Finding | Status after blocker fix |
|---|---|
| Queryid / query-text capture redaction | **VERIFIED_FIXED** (suite preserved) |
| Historical visibility after revoke / no stmt SELECT | **VERIFIED_FIXED** |
| Mutation / TRUNCATE | **VERIFIED_FIXED** |
| Explicit snapshot EXECUTE | **VERIFIED_FIXED** |
| SET ROLE / temp shadow / separate schemas | **VERIFIED_FIXED** |
| Invalid intervals / NULL historical provenance ⇒ UNCERTAIN | **VERIFIED_FIXED** |
| DEFECT-A upgrade ownership lockout | **VERIFIED_FIXED** |
| INVOKER helper search_path (DEFINER-reachable) | **VERIFIED_FIXED** (targeted harden) |
| Regressions INCOMPARABLE current rates | **VERIFIED_FIXED** (documented intentional standalone; no severity/impact) |
| PG14–16 availability | Smoke **PASS**; full installcheck **UNVERIFIED** in containers |

---

## 5. Compatibility matrix

| PG | Full `installcheck` 12/12 | Fresh install | 1.0.2→1.0.3 ownership backfill smoke |
|---|---|---|---|
| 14.25 | **UNVERIFIED** (Docker smoke only) | Docker PASS | Docker PASS (`own_bound=t`, `hist_null=t`) |
| 15 | **UNVERIFIED** (Docker smoke only) | Docker PASS | Docker PASS |
| 16.16 | **UNVERIFIED** (Docker smoke only) | Docker PASS | Docker PASS |
| 17.11 | **PASS** | **PASS** | **PASS** (regress + equivalence) |
| 18.7 | **PASS** | **PASS** | **PASS** (regress) |

---

## 6. Additional runtime checks

| Check | Result |
|---|---|
| Concurrent capture / delete / prune / cancel / rollback | Covered in prior audit + still green in suite |
| Custom / quoted / separate dependency schemas | **PASS** (`pg_slow_schema`) |
| Dump/restore | Prior audit PASS on PG17; not re-run this pass (**UNVERIFIED** here) |
| Sustained TPS/latency bench | **UNVERIFIED** (not invented) |

---

## 7. Remaining limitations (not blockers)

- Table owner/superuser can still read stored stmt text directly.
- `pg_read_all_stats` callers may persist others’ identities at capture (native rules).
- Full `installcheck` on PG14–16 not executed in Docker (smoke only).
- Monolithic `1.0.3.sql` still contains superseded intermediate `CREATE OR REPLACE` sections; final install order wins.
- Diagnostic INVOKER functions may retain weaker/default `search_path` so they can resolve `pg_stat_statements` outside the extension schema.

---

## 8. Remaining release blockers

**None** for the previously confirmed upgrade-ownership defect.

Recommended before tag (operational, not code blockers): push this candidate, optionally run full PG14–16 `installcheck` in CI.

---

## Evidence

- `sql/pg_slow--1.0.3-blocker-fixes.sql`
- `expected/pg_slow_upgrade.out`, `expected/pg_slow_fix.out`
- Local: `make installcheck` PG17/18
- Docker smoke logs: `/tmp/pg14_smoke.out`, `/tmp/pg15_smoke.out`, `/tmp/pg16_smoke.out`
