# Release gate — pg_slow 1.0.3

**Base revision:** `8ffbedcc93798b1c561858e125dcdaf18300e304` (v1.0.2 on main)  
**Working tree:** local 1.0.3 (not pushed)  
**Verdict:** READY_FOR_RELEASE

## Before → after security architecture

| | 1.0.2 | 1.0.3 |
|---|---|---|
| Privileged entry points | DEFINER lifecycle + write-gate open/close/is_open | DEFINER lifecycle only |
| Persistent security objects | `pg_slow_internal_write_gate` | none (owner-write trigger) |
| Capture query text | Stored with DEFINER visibility | Redacted to effective caller |
| DEFINER search_path | `FROM CURRENT` (public,public,pg_temp) | `pg_catalog, <extschema>, pg_temp` |
| Direct DML | Gate + RLS | Owner-write trigger + RLS + ACL revoke/TRUNCATE |

## Issue matrix (summary)

| Issue | Confirmed | Result |
|---|---|---|
| P0-001 privileged capture | Yes | PASS — plaintext not persisted |
| P0-002 auth contract | Yes | Documented + ACL revoke |
| P0-003 DEFINER search_path | Yes | PASS |
| P0-004 immutability / TRUNCATE | Yes | PASS |
| P1-001 write-gate removal | Yes | PASS — gate gone |
| P1-002 interval start→start | Yes | PASS self-compare |
| P1-003 stats_since continuity | Yes | Implemented |
| P1-004 legacy capture_consistent | Yes | NULL ⇒ uncertain |
| P1-005 cluster id | Yes | Stored + compare guard |
| P1-006 concurrency | Partial | Sequential dual-capture in suite; multi-backend soak BLOCKED locally |

## Compatibility

| PG14–16 | PG17 | PG18 |
|---|---|---|
| BLOCKED | PASS 12/12 | PASS 12/12 |

Fresh ≡ upgrade: 78 functions (`bench/fresh_vs_upgrade_1.0.3.json`)
