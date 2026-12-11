# Release gate — pg_slow 1.0.3

**Published base on origin/main:** `4be2e9a55baf3203698c434f5f04167b4796ffd3` (1.0.3 candidate; no `v1.0.3` tag)  
**Working tree:** in-place corrections to the unpublished 1.0.3 candidate (not pushed/tagged)  
**Verdict:** READY_FOR_RELEASE (after ownership/historical provenance split; see `AUDIT_FINAL.md`)

## Before → after (focused audit)

| | Published 1.0.3 (`4be2e9a`) | Corrected candidate |
|---|---|---|
| Queryid capture | Stored even when text redacted | Persist only caller-visible identities |
| Stmt table SELECT | Residual named-role SELECT possible | Consumer SELECT revoked; API-only text/queryid |
| `pg_stat_statements` | Unqualified name | Resolved via `pg_extension` metadata |
| Ownership | Role OID + VERIFIED | Also requires matching `cluster_system_identifier` |
| Snapshot EXECUTE | PUBLIC | Explicit writer grants only |
| Missing cluster ids | `IS DISTINCT FROM` treated as compatible | Comparison marked `UNCERTAIN` |
| Zero/overlap intervals | Rates possible | `UNCERTAIN`, no confident rates |

## FIX-001 … FIX-009

| Issue | Status | Verification |
|---|---|---|
| FIX-001 queryid visibility | Confirmed → fixed | `pg_slow_fix` non-superuser capture |
| FIX-002 historical visibility | Confirmed → fixed | Capture → revoke → API redact + no stmt SELECT |
| FIX-003 dependency schema | Confirmed → fixed | `pg_slow_schema` + `pss_elsewhere` |
| FIX-004 cross-cluster ownership | Confirmed → fixed | Foreign sysid hides owner manage path |
| FIX-005 interval validation | Confirmed → fixed | Self-compare + overlap fixtures |
| FIX-006 unknown provenance | Confirmed → fixed | Both-NULL ⇒ no VALID rows |
| FIX-007 snapshot CREATE privileges | Confirmed → fixed | Unauthorized EXECUTE denied |
| FIX-008 independent tests | Done | Adversarial suite in `pg_slow_fix` / schema / upgrade |
| FIX-009 release integrity | Done | control/README/CHANGELOG/META aligned at 1.0.3 |

## Compatibility

| PG14–16 | PG17 | PG18 |
|---|---|---|
| BLOCKED (not installed on host) | PASS 12/12 | PASS 12/12 |

Upgrade paths in `pg_slow_upgrade`: snapshot preservation, write-gate removal, PUBLIC EXECUTE/SELECT surface matched on fresh 1.0.3.
