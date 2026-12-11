# Maintainer guide

## Tests

```sh
make install
make installcheck
PGDATABASE=contrib_regression python3 tests/contracts/check_public_api.py
PGDATABASE=contrib_regression python3 tests/contracts/check_report_schema.py
psql -f tests/independent_correctness.sql
psql -f tests/external_validation.sql
```

CI: `.github/workflows/ci.yml` — PostgreSQL 14–18 installcheck; PG17 also runs contract/JSON/independent checks.

## Benchmarks

```sh
# In-session smoke (see bench/RESULTS_1.0.0_smoke.csv methodology)
# Full matrix: bench/run_investigate_bench.py, RESULTS_0.8.0.*
```

Do not overwrite prior RESULT files; add versioned artifacts.

## Adding a diagnostic signal

1. Prefer existing modules; avoid new public functions unless justified.
2. Use explicit observation statuses; never claim root cause without evidence.
3. Update `docs/IDENTIFIERS.md` and false-positive tests.
4. Update `tests/contracts/public-api.json` if signatures/columns change (MINOR+).

## API compatibility

- PATCH/MINOR: no removals or renames of stable public args/columns.
- MAJOR: breaking changes only.
- Internal helpers (`api_class: internal`) may change.

## Extension upgrade

1. Add `sql/pg_slow--X--Y.sql` and fresh `sql/pg_slow--Y.sql`.
2. Bump `pg_slow.control` / `META.json`.
3. Extend `sql/pg_slow_upgrade.sql` + expected.
4. Verify fresh≡upgraded drift.

## Security reports

Reproduce on isolated cluster; prefer INVOKER; never widen PUBLIC table grants; add `pg_slow_security` / `pg_slow_permissions` coverage.

## Release artifacts

```sh
./scripts/make_release_archive.sh   # if present; else see docs/RELEASE_GATE_1.0.0.md
shasum -a 256 dist/pg_slow-*.tar.gz
```

Do not tag/push/publish without explicit maintainer authorization.
