# Release gate — pg_slow 1.0.2

**Base revision tested:** working tree atop `d735b935fce82be91e7d69ef5c768e75478e3d05` (v1.0.1 on main)  
**Verdict:** READY_FOR_RELEASE (local); do not push/tag until maintainer explicitly requests

## Issue matrix

| Issue | Severity | Confirmed | Root cause | Affected | Fix | Test | Result | Limitations |
|---|---|---|---|---|---|---|---|---|
| P0-001 | CRITICAL | Yes | Unqualified `snapshot_id` → `h.snapshot_id = h.snapshot_id` | stmt RLS policies | Qualify outer column | `pg_slow_fix` two-role | PASS PG17/18 | |
| P0-002 | CRITICAL | Yes | Legacy grants + mutable rows | snapshot tables | Write-gate + DEFINER lifecycle; no UPDATE policy | adversarial DML | PASS | Operators must REVOKE legacy grants for SELECT-text residual |
| P0-003 | HIGH | Yes | 1.0.1 name→OID backfill | `created_by_oid` migration | `LEGACY_UNVERIFIED` + reassign API | role recreate | PASS | Cross-cluster OID meaning still local |
| P0-004 | HIGH | Yes | SELECT exposes stored query; ownership ≠ text ACL | APIs + table SELECT | Effective-role redaction in APIs | revoke after capture | PASS | Direct SELECT with column grants still residual risk |
| P1-001 | MEDIUM | Yes | Selective reset undetectable via dealloc alone | `pg_slow_delta` | `stats_since` when present | synthetic fixture | PASS | Older pss without column stays dealloc-based |
| P1-002 | MEDIUM | Yes | Mid-capture metadata drift | `pg_slow_snapshot` | `capture_consistent` | covered in capture path | PASS | Not atomic workload-wide |
| P1-003 | MEDIUM | Yes | Raw deltas on UNCERTAIN/RESET | `pg_slow_delta` | NULL unless VALID | fixtures | PASS | |
| P1-004 | MEDIUM | Yes | `relocatable=true` unsafe | control | `relocatable=false` | upgrade assert | PASS | Custom schema install OK |
| P1-005 | — | Yes | Weak tests | `pg_slow_fix` | adversarial suite | installcheck | PASS | |
| P1-006 | — | Yes | Fresh vs upgrade | scripts | 1.0.1→1.0.2 path | `pg_slow_upgrade` | PASS | |
| P2-001 | — | Partial | docs/version | packaging | bumped to 1.0.2 | local | PASS local | No push yet |

## Compatibility

| Check | PG14 | PG15 | PG16 | PG17 | PG18 |
|---|---|---|---|---|---|
| installcheck 12/12 | BLOCKED | BLOCKED | BLOCKED | PASS | PASS |

## Security architecture

1. FORCE RLS with **qualified** stmt correlation  
2. Non-forgeable write-gate table (no PUBLIC grants)  
3. DEFINER lifecycle using `current_setting('role')` / `SESSION_USER` for SET ROLE  
4. LEGACY_UNVERIFIED not auto-claimable  
5. relocatable = false  

## Verdict

**READY_FOR_RELEASE**
