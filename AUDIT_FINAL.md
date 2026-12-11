# pg_slow — Final Release Acceptance Verification

**Date:** 2026-12-10  
**Extension version:** **1.0.3** (unchanged; no version bump)  
**Release candidate:** this commit (ownership non-auto-bind + acceptance evidence)  
**Prior HEAD before this commit:** `6ef10a76005fc0c9056acd135588406514a7f4e9`  

---

## Verdict

# READY_FOR_RELEASE

Functional acceptance gates passed on the candidate in this commit: real cross-cluster restore→upgrade, full PostgreSQL **14–18** `installcheck`, normalized fresh≡upgrade schema equivalence, and release-archive install smoke. Automatic ownership backfill on `1.0.2→1.0.3` was removed; same-cluster recovery is administrator-controlled via `pg_slow_bind_local_snapshot_ownership()`.

Rebuild `dist/pg_slow-1.0.3.tar.gz` + SHA-256 from this commit before tagging/publishing. Do not tag the prior `6ef10a7` tip (it still auto-bound ownership).

---

## 1. Real cross-cluster legacy upgrade

**Method:** two independently `initdb`’d PostgreSQL 17 clusters (`:55441` / `:55442`).

| Step | Result |
|---|---|
| Install **1.0.2** on cluster A; grant `alice_writer`; capture `hist_a1`/`hist_a2` | PASS (`created_by_oid=16679`, `VERIFIED`) |
| Distinct `system_identifier` A vs B | PASS |
| `pg_dump -Fc` of A/`app` | PASS |
| On B, create `bob_attacker` with **matching OID 16679** | PASS |
| Install **1.0.2** on B; `pg_restore --data-only --disable-triggers` of snapshot tables | PASS (`alice_writer` / `16679` preserved) |
| `ALTER EXTENSION pg_slow UPDATE TO '1.0.3'` | PASS |
| After upgrade: ownership + historical cluster ids remain NULL | PASS |
| `bob_attacker` manage after upgrade? | **Denied** (visible=0; delete `42501`) |
| Admin `pg_slow_reassign_snapshot_owner` | PASS; hist still NULL |
| Same-cluster bind via `pg_slow_bind_local_snapshot_ownership()` | PASS; hist not fabricated |

---

## 2. PostgreSQL 14–18 full regression

| PG | Result |
|---|---|
| 14 Docker `scripts/docker_installcheck.sh 14` | **All 12 tests passed** |
| 15 Docker `scripts/docker_installcheck.sh 15` | **All 12 tests passed** |
| 16 Docker `scripts/docker_installcheck.sh 16` | **All 12 tests passed** |
| 17 local `make installcheck` | **All 12 tests passed** |
| 18 local `make installcheck` | **All 12 tests passed** |

Suite covers correctness, upgrade, schema, snapshots, contention, structural, config, investigate, perf, security, permissions, and fix tests.

---

## 3. Schema equivalence (fresh 1.0.3 vs 1.0.2→1.0.3)

Normalized compare of function defs/args/return/volatility/security/`search_path`/ACL, function body MD5, table ACL + RLS, columns/defaults/ACLs, constraints, indexes, policy expressions, extension deps:

**EQUIV=IDENTICAL** (308/308 lines; FUNC 81, TABLE 3, COL 37, CONSTR 7, INDEX 3, POLICY 8, EXTDEP 88).

---

## 4. Release artifact

| Check | Result |
|---|---|
| `pg_slow.control` / `META.json` / CHANGELOG / README | **1.0.3** |
| Install + `1.0.2--1.0.3` SQL | no ownership auto-bind; admin bind helper present |
| `scripts/make_release_archive.sh` | excludes `.audit*` / `AUDIT_FINAL.md` |
| Archive install in clean Docker PG17 | PASS (`report`, snapshot capture/delete) |

Record SHA-256 of the archive rebuilt from **this** commit at tag time.

---

## 5. Remaining limitations

- Table owner/superuser can still read stored statement text directly.
- `pg_read_all_stats` callers may persist others’ identities at capture (native rules).
- Dump/restore of snapshot tables needs superuser `--disable-triggers` (write guards block raw COPY).
- `pg_slow_bind_local_snapshot_ownership()` is admin-only and unsafe after cross-cluster restore without ownership review.
- Diagnostic INVOKER helpers may retain weaker/default `search_path` for out-of-schema `pg_stat_statements`.
- Monolithic `1.0.3.sql` still contains superseded intermediate `CREATE OR REPLACE` sections; final install order wins.
