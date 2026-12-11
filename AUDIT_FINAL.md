# pg_slow — Independent Final Verification

**Date:** 2026-12-10  
**Auditor role:** Independent PostgreSQL security and correctness review  
**Method:** Live SQL against an isolated PostgreSQL 17 cluster + official `installcheck` on PG 17/18. No code changes in this pass. Previous suite green status was **not** treated as proof.

---

## Verdict

# NOT_READY_FOR_RELEASE

**Primary blocker:** same-cluster upgrade `1.0.2 → 1.0.3` does **not** backfill `cluster_system_identifier`. Existing `VERIFIED` owners lose self-management (SELECT/delete/delta) until an administrator intervenes, while rows remain. Independently reproduced.

Security capture/redaction/EXECUTE/TRUNCATE controls that were re-tested on an isolated cluster are otherwise in good shape on PG 17/18.

---

## 1. Repository state

| Check | Result |
|---|---|
| `git status --short` | empty (clean) |
| `git rev-parse HEAD` | `a4845eb47b435d43db2463c2b2f1ccc11e53cddd` |
| `git ls-remote origin HEAD` | `a4845eb47b435d43db2463c2b2f1ccc11e53cddd` |
| Local vs remote | **MATCH** |
| `git diff --stat` | empty |
| Remote | `origin` → `git@github.com:hghukasyan/pg_slow.git` |

### Recent history

```
a4845eb Harden unpublished 1.0.3: queryid capture, stmt read ACL, cluster ownership, and explicit snapshot EXECUTE.
4be2e9a Release pg_slow 1.0.3: redact capture text and simplify snapshot security.
8ffbedc Release pg_slow 1.0.2: fix stmt RLS correlation and snapshot immutability.
d735b93 Release pg_slow 1.0.1: snapshot RLS, OID ownership, delta continuity.
d9b4eb0 Update 1.0.0 archive checksum after committed-tree rebuild.
```

### Extension version consistency — **VERIFIED**

| Artifact | Version |
|---|---|
| `pg_slow.control` `default_version` | `1.0.3` |
| `META.json` | `1.0.3` |
| `Makefile` `DATA` | includes `pg_slow--1.0.3.sql` and `1.0.2--1.0.3` |
| `README.md` / `CHANGELOG.md` | 1.0.3 |
| Installed `extversion` (isolated cluster) | `1.0.3` |

No version bump performed in this review.

---

## 2. Mandatory security verification

**Environment:** isolated `initdb` cluster  
`PGHOST=/Users/haykghukasyan/pg_slow/.audit_final_pg17` port `55427` (PostgreSQL **17.11**).  
Roles: `audit_app`, `audit_mon`, `audit_ro`, `audit_other` (non-superuser).  
Raw logs: `.audit_final_pg17/independent_verify.out`, `verify_part2.out`, `upgrade_ownership.out`.

| # | Scenario | Expected | Observed | Status |
|---|---|---|---|---|
| S1 | Unauthorized persistent snapshot (`SET ROLE audit_ro; SELECT pg_slow_snapshot(...)`) | `insufficient_privilege` | NOTICE: insufficient_privilege; `public_can_snapshot = f` | **VERIFIED_FIXED** |
| S2 | Restricted queryid/text capture (`audit_mon` without `pg_read_all_stats` after `audit_app` ran secret SELECT) | 0 stored rows for app userid | `restricted_rows_stored=0`, `plaintext_leaks=0`, `with_queryid=0` | **VERIFIED_FIXED** |
| S3a | Privileged capture with `pg_read_all_stats` | May store app identities | `app_rows_while_privileged=4` | Expected under native visibility |
| S3b | After `REVOKE pg_read_all_stats`: direct stmt SELECT | Denied | `mon_stmt_select=f`; NOTICE direct SELECT denied | **VERIFIED_FIXED** |
| S3c | After revoke: API delta redaction | query/queryid null unless own userid | `api_redacts_after_revoke=t` | **VERIFIED_FIXED** |
| S4 | Mutation / TRUNCATE with legacy grants | Denied | UPDATE denied; TRUNCATE denied | **VERIFIED_FIXED** |
| S5 | SET ROLE isolation / cross-owner delete | No foreign headers; delete denied | `other_sees=0`; cross-owner delete denied | **VERIFIED_FIXED** |
| S6 | Recreated role + `LEGACY_UNVERIFIED` | Cannot claim; admin reassign works | claim denied; reassign → VERIFIED → delete ok | **VERIFIED_FIXED** |
| S7 | Cross-cluster OID ownership (`cluster_system_identifier=999999`) | Hidden / delete denied for owner | `visible_after_mismatch=0`; foreign cluster delete denied; admin delete ok | **VERIFIED_FIXED** |
| S8 | Temp shadow `pg_stat_statements` / `pg_slow_snapshot` | Capture uses real extension objects | Capture succeeded; real header row created (`shadow_rows=1`) | **VERIFIED_FIXED** |
| S9 | Separate `pg_stat_statements` schema | Resolve via catalog; capture works | `pss_alt.pg_stat_statements`; `sep_ok=t` | **VERIFIED_FIXED** |
| S10 | Quoted extension schema `"Ext Slow"` | Works | `quoted_ok=t` | **VERIFIED_FIXED** |

### Security permission matrix (installed)

| Object | PUBLIC |
|---|---|
| `EXECUTE pg_slow_snapshot(text,text)` | **false** |
| `SELECT/INSERT pg_slow_snapshot` | **false** |
| `SELECT/UPDATE/TRUNCATE pg_slow_snapshot_stmt` | **false** |
| RLS + FORCE RLS on both snapshot tables | **enabled** |
| DEFINER `pg_slow_snapshot` `search_path` | `pg_catalog, <extschema>, pg_temp` |

### Installed DEFINER set (count=5 on fresh and upgraded)

`pg_slow_snapshot`, `pg_slow_delta`, `pg_slow_delete_snapshot`, `pg_slow_prune_snapshots`, `pg_slow_reassign_snapshot_owner` — all `prosecdef=t` with hardened `search_path`.

### Reproduction snippets (selected)

```sql
-- S1
SET ROLE audit_ro;
SELECT pg_slow_snapshot('should_fail');  -- insufficient_privilege

-- S2 (after audit_app executed secret queries)
SET ROLE audit_mon;
SELECT pg_slow_snapshot('cap_mon');
-- as table owner:
SELECT count(*) FROM pg_slow_snapshot_stmt s
WHERE s.snapshot_id = <sid>
  AND s.userid = (SELECT oid FROM pg_roles WHERE rolname='audit_app');
-- observed 0

-- S7
UPDATE pg_slow_snapshot SET cluster_system_identifier = 999999 WHERE snapshot_name='xcluster';
SET ROLE audit_mon;
SELECT count(*) FROM pg_slow_snapshot WHERE snapshot_name='xcluster';  -- 0
```

---

## 3. Historical correctness verification

Independently calculated expectations vs observed (`verify_part2.out`).

| Case | Expected | Observed | Status |
|---|---|---|---|
| Self-compare | `UNCERTAIN`, `interval_seconds=0`, no rates/deltas | `valid_self=0`, `uncertain_self=77`, `no_rate=t`, `no_delta=t` | **VERIFIED_FIXED** |
| Reversed interval | Error | `end snapshot … captured before start snapshot` | **VERIFIED_FIXED** |
| Overlapping windows | `UNCERTAIN`, rates NULL, interval=60s | `UNCERTAIN`, empty rates, `interval_seconds=60` | **VERIFIED_FIXED** |
| Both cluster ids NULL | No VALID | `valid_both_null=0`, `all_uncertain=t` | **VERIFIED_FIXED** |
| Different cluster ids | Error | rejected `system_identifier 1 vs 2` | **VERIFIED_FIXED** |
| stats_since continuity + dealloc↑ | VALID; Δcalls=15; mean_exec=10; mean_plan=30/7≈4.285714 | `VALID \| 15 \| 10.000000 \| 4.285714` | **VERIFIED_FIXED** |
| Selective stats_since reset | COUNTER_RESET; deltas NULL | `COUNTER_RESET \| t` | **VERIFIED_FIXED** |
| Global stats_reset change | COUNTER_RESET; deltas NULL | `COUNTER_RESET \| t` | **VERIFIED_FIXED** |
| Eviction without dealloc | MISSING_ENTRY / NEW_ENTRY | observed | **VERIFIED_FIXED** |
| Eviction with dealloc↑ (no stats_since) | UNCERTAIN sides | UNCERTAIN | **VERIFIED_FIXED** |
| `capture_consistent=false` | UNCERTAIN | UNCERTAIN; deltas NULL | **VERIFIED_FIXED** |
| Self interval → no VALID rates | 0 bad rates | `bad_self_rates=0` | **VERIFIED_FIXED** |
| Report schema | `schema_version` present | `1.0` | **VERIFIED_FIXED** |
| Downstream `pg_slow_compare_summary` zero baseline interval | No confident baseline rates; not counted comparable | `baseline_calls_per_sec` NULL; `comparable_statements=0`; `regressions=0` | **VERIFIED_FIXED** |
| Downstream `pg_slow_regressions` on zero baseline | Not VALID regression | `INCOMPARABLE`; impact NULL (still surfaces `current_calls_per_sec`) | **VERIFIED_FIXED** with residual display of current rate on INCOMPARABLE |

Legacy snapshots / role recreate: covered in S6 (**VERIFIED_FIXED**).

Reset-during-capture: exercised indirectly via `capture_consistent` fixture; live mid-capture race **UNVERIFIED** beyond unit-level metadata checks.

---

## 4. Concurrency verification

Parallel `psql` sessions on the isolated cluster.

| Case | Observed | Status |
|---|---|---|
| Concurrent snapshot creation | `conc_main` + `conc_other` both present | **VERIFIED_FIXED** |
| Capture concurrent with deletion | delete target gone; `during_del` created | **VERIFIED_FIXED** |
| Capture concurrent with prune | prune deleted older; `p_during` retained with keep_last semantics | **VERIFIED_FIXED** |
| Comparison concurrent with deletion | delta returned rows; delete succeeded (race window, no auth anomaly) | **VERIFIED_FIXED** |
| Cancellation (`statement_timeout=1ms`) | cancelled; `orphan_cancel=0` | **VERIFIED_FIXED** |
| Transaction rollback during capture | `after_rollback=0` | **VERIFIED_FIXED** |

Multi-backend soak under load: **UNVERIFIED** (not executed).

---

## 5. Compatibility verification

| Item | PG14 | PG15 | PG16 | PG17 | PG18 |
|---|---|---|---|---|---|
| Host availability | **BLOCKED** (not installed) | **BLOCKED** | **BLOCKED** | Available 17.11 | Available 18.7 |
| `make installcheck` (12 tests) | **BLOCKED** | **BLOCKED** | **BLOCKED** | **PASS 12/12** (`.pgdata17:55417`) | **PASS 12/12** (`.pgdata18:55433`) |
| Fresh install | — | — | — | **PASS** (`audit_fresh`, ext `1.0.3`) | via installcheck |
| Upgrade 1.0.2→1.0.3 | — | — | — | **PASS** scripts; **ownership gap** below | via installcheck |
| Snapshot preservation on upgrade | — | — | — | rows preserved (`stmts_before=stmts_after=4`) | via installcheck |
| JSON report `schema_version` | — | — | — | `1.0` | via installcheck |
| Custom / quoted schema | — | — | — | **PASS** `"Ext Slow"` | via installcheck schema test |
| Separate dependency schema | — | — | — | **PASS** | via installcheck |
| Backup/restore (`pg_dump`/`pg_restore`) | — | — | — | **PASS** (`backup_snap` restored, ext 1.0.3) | **UNVERIFIED** |
| Fresh vs upgraded DEFINER count | — | — | — | both **5** | — |

---

## 6. Independent installed-definition review

Source: `pg_get_functiondef()` / catalogs on isolated install (not SQL file skimming alone).

### Final effective behavior (matches corrections intent)

- `pg_slow_snapshot`: DEFINER; filters `pg_slow_can_see_statement_query`; uses `pg_slow_pss_regclass`; **no** PUBLIC EXECUTE.
- `pg_slow_can_manage_snapshot_row(oid,text,bigint)`: requires `VERIFIED` + matching OID + **non-NULL matching** `cluster_system_identifier` (or superuser/table owner).
- Policies reference 3-arg manage helper; stmt SELECT policy correlates `pg_slow_snapshot_stmt.snapshot_id`.
- `pg_slow_delta`: DEFINER; redacts queryid/text; marks capture/interval uncertain appropriately.

### Obsolete intermediate definitions in `sql/pg_slow--1.0.3.sql`

The monolithic install file **appends** multiple historical `CREATE OR REPLACE` generations (1.0.2 body → 1.0.3-additions → corrections). Later replaces win at install time. **Installed** definitions matched the final corrections (EXECUTE revoked; capture filter present; hardened DEFINER `search_path`).

**Risk:** maintenance hazard / review confusion if someone reads an early section of the file and assumes it is final. Not a runtime defect on fresh install.

### Residual INVOKER `search_path`

Many INVOKER helpers still show `search_path=public, public, pg_temp` (e.g. `pg_slow_can_see_statement_query`, `pg_slow_can_manage_snapshot_row`). DEFINER lifecycle entry points are hardened. Residual shadowing risk is lower for extension-owned names but is a **known limitation**, not freshly exploited in this pass.

### Column privileges

No column-level ACLs (`attacl`) on snapshot tables — table-level revoke + RLS used. **VERIFIED**.

---

## 7. Previous findings → status

| Prior finding | Status | Notes |
|---|---|---|
| FIX-001 queryid capture leak | **VERIFIED_FIXED** | Independent S2 |
| FIX-002 historical text after revoke / direct SELECT | **VERIFIED_FIXED** | S3; owner direct read remains by design |
| FIX-003 cross-schema pss | **VERIFIED_FIXED** | S9 |
| FIX-004 cross-cluster ownership | **VERIFIED_FIXED** | S7 |
| FIX-005 invalid intervals / rates | **VERIFIED_FIXED** | C1–C3; downstream compare |
| FIX-006 both-NULL provenance | **VERIFIED_FIXED** | C4 |
| FIX-007 PUBLIC snapshot EXECUTE | **VERIFIED_FIXED** | S1 |
| FIX-008 adversarial tests exist | **VERIFIED_FIXED** | plus this independent suite |
| FIX-009 metadata consistency | **VERIFIED_FIXED** | control/META/README/Makefile agree at 1.0.3 |
| Upgrade ownership continuity with new sysid rule | **CONFIRMED_DEFECT** | See blocker |
| PG14–16 verification | **BLOCKED** | not installed on host |

---

## Confirmed fixed issues

All of S1–S10 security cases above except where noted as expected privileged capture; correctness C-suite for delta; concurrency smoke; PG17/18 installcheck; dump/restore on PG17; quoted/separate schemas.

---

## Remaining defects

### DEFECT-A — Upgrade leaves `cluster_system_identifier` NULL (blocker)

- **Status:** **CONFIRMED_DEFECT**
- **Where:** `sql/pg_slow--1.0.2--1.0.3.sql` adds the column / ownership rule but does **not** `UPDATE … SET cluster_system_identifier = <current>` for existing rows.
- **Reproduction:**

```sql
CREATE EXTENSION pg_slow VERSION '1.0.2';
SELECT pg_slow_snapshot('preserve_me');
ALTER EXTENSION pg_slow UPDATE TO '1.0.3';
SELECT cluster_system_identifier FROM pg_slow_snapshot WHERE snapshot_name='preserve_me';
-- observed NULL

-- Assign VERIFIED ownership to non-superuser with NULL sysid:
SET ROLE upg_owner;
SELECT count(*) FROM pg_slow_snapshot WHERE snapshot_name='preserve_me';  -- 0
SELECT pg_slow_delete_snapshot('preserve_me');  -- denied
```

- **Impact:** Same-cluster upgrades convert previously manageable snapshots into admin-only objects without documenting a required reassignment/backfill step. Data is preserved; self-service lifecycle breaks.
- **Why not “ambiguous restore” alone:** `ALTER EXTENSION UPDATE` on the same live cluster is not a cross-cluster restore; current `system_identifier` is knowable and could be backfilled safely.

### DEFECT-B — INVOKER helper `search_path` still `public, public, pg_temp`

- **Status:** **CONFIRMED_DEFECT** (defense-in-depth / residual), not exploited in this pass against extension-owned names.
- **Severity:** Lower than DEFECT-A if `public` CREATE is locked down; higher if untrusted users can create objects in the extension schema’s search path.

### Minor residual

- `pg_slow_regressions` may still emit `current_calls_per_sec` on `INCOMPARABLE` rows when the baseline interval is zero (impact NULL; not counted as regression). Cosmetic / clarity issue: **CONFIRMED_DEFECT** (low).

---

## Remaining release blockers

1. **DEFECT-A** (upgrade ownership lockout for NULL `cluster_system_identifier`) — must fix or explicitly document + provide an admin backfill/`reassign` procedure before calling the upgrade path production-safe.
2. **PG14–16** not executed on this host — matrix incomplete (**BLOCKED**), not by itself a code blocker if CI covers them elsewhere (**UNVERIFIED** here).

---

## Known limitations (accepted if documented)

- Table owner / superuser can read stored statement text/queryid directly (API boundary is for non-owners).
- Callers with `pg_read_all_stats` may persist other roles’ identities at capture time (native visibility).
- Physical vs logical restore vs major-upgrade identity semantics still require admin judgment when provenance is missing.
- Multi-backend long soak **UNVERIFIED**.
- Monolithic `1.0.3.sql` contains superseded intermediate definitions (install-order safe, review hazard).

---

## Evidence index

| Artifact | Path |
|---|---|
| Isolated cluster data | `.audit_final_pg17/data` (stopped after review) |
| Security/correctness log | `.audit_final_pg17/independent_verify.out` |
| Correctness part 2 | `.audit_final_pg17/verify_part2.out` |
| Upgrade ownership | `.audit_final_pg17/upgrade_ownership.out` |
| Upgrade / fresh | `.audit_final_pg17/upgrade_verify.out`, `fresh_verify.out` |
| Restore | `.audit_final_pg17/restore.out` |
| installcheck PG17/18 | `.audit_final_pg17/installcheck17_clean.txt`, `installcheck18_clean.txt` |

---

## Final verdict

**NOT_READY_FOR_RELEASE**

Reason: independently confirmed upgrade ownership regression (DEFECT-A) under the 1.0.3 cluster-provenance authorization model. Do not treat prior green `installcheck` alone as sufficient for release while same-cluster upgraded owners are silently locked out.
