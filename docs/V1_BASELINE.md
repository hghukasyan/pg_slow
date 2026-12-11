# v1.0.0 certification baseline

| Field | Value |
|---|---|
| Git revision | `86b21452a4f68476812b64be1f90048de5d8d6b3` |
| Branch | `main` (clean, tracking origin) |
| Extension version at start | `0.9.0` |
| Release tags | none (`v*` empty) |
| OS | macOS (darwin) |
| Arch | aarch64 |
| Local PostgreSQL | 17.11, 18.7 (Homebrew) |
| Docker | available |
| API manifest | `tests/contracts/public-api.json` (69 functions, schema 1.0) |
| RC gate doc | `docs/RELEASE_GATE_0.9.0.md` — READY FOR RC; PG14–16 UNVERIFIED |

## Initial readiness assessment (pre-change)

| Prerequisite | Assessment |
|---|---|
| Feature freeze OK | Yes — 0.9.0 is RC without new diagnostics |
| Security DEFINER | None |
| API contract present | Yes |
| Fresh≡upgrade (PG17) | Yes |
| PG14–18 matrix | **BLOCKED** until executed |
| CI green on matrix | **UNVERIFIED** until checked |
| pg_upgrade major | DOCUMENTED_LIMITATION / UNVERIFIED |
| Performance claims evidence | Partial (0.8.0 + 0.9 smoke) |

**Initial verdict before certification work:** not yet eligible for v1.0.0 solely on 0.9.0 RC evidence; mandatory PostgreSQL 14–16 verification required by support contract.
