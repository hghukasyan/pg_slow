# JSON report schema (`pg_slow_report`)

- Contract version: **`schema_version` = `1.0`**
- Machine schema: [`schemas/pg_slow_report.schema.json`](../schemas/pg_slow_report.schema.json)

## Required top-level fields

`schema_version`, `extension_version`, `postgres_version`, `generated_at`, `investigation_mode`, `scope`, `observation_window`, `completeness`, `summary`, `findings`, `limitations`

## Semantics

- `generated_at` and live findings may differ between independent invocations.
- `completeness` is `COMPLETE_FOR_SELECTED_MODE` or `PARTIAL` (incomplete / incomparable observations present).
- `summary.truncation_status` is `TRUNCATED` when more findings existed than `result_limit`.
- Query text appears in evidence only when `include_query_text => true` **and** native visibility allows it.
- Absence of findings yields overall status `NO_SIGNIFICANT_SIGNAL_OBSERVED`, not health certification.

Additive fields may appear in MINOR releases; incompatible changes require MAJOR + new `schema_version`.
