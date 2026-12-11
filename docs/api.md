# Public SQL API

Extension version: **1.0.3**. Machine-readable contract: [`tests/contracts/public-api.json`](../tests/contracts/public-api.json).

Validate an installed extension:

```sh
PGHOST=... PGPORT=... PGDATABASE=... python3 tests/contracts/check_public_api.py
```

## API classes

| Class | Meaning |
|---|---|
| `stable_public` | Supported through 1.x without breaking changes in MINOR/PATCH |
| `advanced_public` | Public; may gain optional parameters or columns in MINOR releases |
| `internal` | Implementation helpers; may change without notice |

## Stable entry points

| Area | Functions |
|---|---|
| Ranking / diagnose | `pg_slow`, `pg_slow_diagnose`, `pg_slow_summary` |
| Snapshots | `pg_slow_snapshot`, `pg_slow_snapshots`, `pg_slow_delete_snapshot`, `pg_slow_delta`, `pg_slow_regressions`, `pg_slow_prune_snapshots`, `pg_slow_storage` |
| Contention | `pg_slow_blocking`, `pg_slow_blocking_tree`, `pg_slow_root_blockers`, `pg_slow_waits`, `pg_slow_connections`, `pg_slow_transactions`, `pg_slow_incident` |
| Structural | `pg_slow_tables`, `pg_slow_indexes`, `pg_slow_unused_indexes`, `pg_slow_vacuum`, `pg_slow_structural`, `pg_slow_structural_summary` |
| Configuration | `pg_slow_config`, `pg_slow_config_summary`, `pg_slow_config_report`, category helpers |
| Unified | `pg_slow_investigate`, `pg_slow_investigation_summary`, `pg_slow_report` |

## Representative signatures

```sql
pg_slow(result_limit integer DEFAULT 10, min_calls integer DEFAULT 5)

pg_slow_investigate(
    mode text DEFAULT 'incident',
    scope text DEFAULT 'current_database',
    min_priority text DEFAULT 'INFO',
    result_limit integer DEFAULT 50,
    baseline_start text DEFAULT NULL,
    baseline_end text DEFAULT NULL,
    current_start text DEFAULT NULL,
    current_end text DEFAULT NULL,
    include_query_text boolean DEFAULT false
)

pg_slow_snapshot(snapshot_name text DEFAULT NULL, scope text DEFAULT 'current_database')
pg_slow_report(mode text DEFAULT 'incident', ...)
pg_slow_bind_local_snapshot_ownership(snapshot_ref text DEFAULT NULL)
```

Investigation modes: `incident` (default), `workload`, `maintenance`, `configuration`, `full`.

Scopes: `current_database`, `all_databases`.

## Guarantees

- No silent renames of public parameters or output columns in 1.x MINOR/PATCH
- Snapshot table data is not granted to `PUBLIC`
- Read-only diagnostics are `SECURITY INVOKER`
- Snapshot lifecycle (`pg_slow_snapshot`, delete/prune, reassign, bind-local, and `pg_slow_delta`) uses narrowly scoped `SECURITY DEFINER` with fixed `search_path`

## Non-guarantees

- Internal helper signatures
- Exact error message wording (documented SQLSTATE values are stable where stated)
- Absolute timestamps / live observations across independent invocations

## JSON report (`pg_slow_report`)

- Contract: `schema_version` = **`1.0`**
- Machine schema: [`schemas/pg_slow_report.schema.json`](../schemas/pg_slow_report.schema.json)

Required top-level fields: `schema_version`, `extension_version`, `postgres_version`, `generated_at`, `investigation_mode`, `scope`, `observation_window`, `completeness`, `summary`, `findings`, `limitations`.

Semantics:

- `completeness` is `COMPLETE_FOR_SELECTED_MODE` or `PARTIAL`
- Absence of findings yields `NO_SIGNIFICANT_SIGNAL_OBSERVED` (not health certification)
- Query text appears only when `include_query_text => true` and native visibility allows it

## Finding identifiers

Priorities: `CRITICAL`, `HIGH`, `MEDIUM`, `INFO`.

Observation statuses: `DIRECTLY_OBSERVED`, `SUPPORTED_HYPOTHESIS`, `PARTIAL_EVIDENCE`, `INCOMPARABLE`, `OBSERVATION_INCOMPLETE`, `INSUFFICIENT_EVIDENCE`.

Delta statuses: `VALID`, `NEW_ENTRY`, `MISSING_ENTRY`, `COUNTER_RESET`, `UNCERTAIN`, `INCOMPARABLE`.

Common finding IDs include `MULTI_LEVEL_BLOCKING_CHAIN`, `ROOT_BLOCKER_OBSERVED`, `HIGH_IMPACT_QUERY`, `HIGH_IMPACT_LATENCY_REGRESSION`, `WORKLOAD_VOLUME_INCREASE`, `NO_SIGNIFICANT_SIGNAL_OBSERVED`. Preserve these for 1.x consumers unless a correctness issue forces a change.

## Versioning

`pg_slow` uses [Semantic Versioning](https://semver.org/). Extension `extversion`, `pg_slow.control`, and `META.json` stay aligned.

| Change | Version impact |
|---|---|
| Correctness, security, docs, compatible performance | PATCH |
| Backward-compatible features / additive columns | MINOR |
| Breaking API or incompatible report schema | MAJOR |
