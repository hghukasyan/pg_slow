# Public API contract (v0.9.0 → v1.0.0)

Machine-readable inventory: [`tests/contracts/public-api.json`](../tests/contracts/public-api.json).

Validate an installed extension:

```sh
PGHOST=... PGPORT=... PGDATABASE=... python3 tests/contracts/check_public_api.py
```

## Classes

| Class | Meaning |
|---|---|
| `stable_public` | Will not break in 0.9.x / 1.0.x without a MAJOR bump |
| `advanced_public` | Public; may gain optional parameters or columns in MINOR releases |
| `internal` | Helpers for nesting; may change without notice |

## Stable entry points (intended v1.0.0 surface)

- Ranking / diagnose: `pg_slow`, `pg_slow_diagnose`, `pg_slow_summary`
- Snapshots: `pg_slow_snapshot`, `pg_slow_snapshots`, `pg_slow_delete_snapshot`, `pg_slow_delta`, `pg_slow_regressions`, `pg_slow_prune_snapshots`, `pg_slow_storage`
- Contention: `pg_slow_blocking`, `pg_slow_waits`, `pg_slow_connections`, `pg_slow_transactions`, `pg_slow_incident`
- Structural: `pg_slow_tables`, `pg_slow_indexes`, `pg_slow_unused_indexes`, `pg_slow_vacuum`, `pg_slow_structural`, `pg_slow_structural_summary`
- Configuration: `pg_slow_config`, `pg_slow_config_summary`, `pg_slow_config_report`, category helpers
- Unified: `pg_slow_investigate`, `pg_slow_investigation_summary`, `pg_slow_report`

## Guarantees

- No silent renames of public parameters or output columns
- No SECURITY DEFINER in the shipped API
- `SET search_path FROM CURRENT` on extension functions
- Snapshot table data is not granted to `PUBLIC`

## Non-guarantees

- Internal helper signatures
- Exact error message wording (SQLSTATE for permission denial is stable where documented)
- Absolute timestamps / live observations across independent invocations
