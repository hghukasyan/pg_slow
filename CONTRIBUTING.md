# Contributing to pg_slow

Thanks for helping. `pg_slow` stays intentionally small: a SQL investigation toolkit on top of `pg_stat_statements` and catalogs.

## Ground rules

- Prefer pure SQL / PL/pgSQL and PGXS.
- Do not add monitoring platforms, HTTP APIs, daemons, collectors, or auto-optimizers.
- Keep the classic API working: `pg_slow()`, `pg_slow(limit)`, `pg_slow(limit, min_calls)`.
- Classic ranking remains by **total** execution time across all databases.
- New APIs should default to `current_database` scope.
- Do not execute captured query text, change plans, or kill sessions.
- Diagnostic suggestions must stay conservative and evidence-based.
- Snapshot tables must not grant PUBLIC access to historical query text.
- Prefer `SECURITY INVOKER` for diagnostics; use narrowly scoped `SECURITY DEFINER` only for snapshot lifecycle that already requires it.
- Update `tests/contracts/public-api.json` when changing public signatures; run `tests/contracts/check_public_api.py`.
- Do not expand the public API in patch releases unless required for a release blocker.
- Preserve historical `sql/pg_slow--*.sql` install and upgrade scripts required by supported upgrade paths.

## Development setup

1. PostgreSQL 14+ with `pg_stat_statements` available.
2. Set in `postgresql.conf` (and restart):

   ```conf
   shared_preload_libraries = 'pg_stat_statements'
   ```

3. Build and install:

   ```sh
   make
   make install
   ```

4. Run regression tests:

   ```sh
   make installcheck
   ```

5. Optional contract checks (after `CREATE EXTENSION` in the regression database):

   ```sh
   python3 tests/contracts/check_public_api.py
   python3 tests/contracts/check_report_schema.py
   ```

Docker matrix helper: `./scripts/docker_installcheck.sh 17`.

## Pull requests

- Keep diffs focused and easy to review.
- Update `expected/*.out` when intentional test output changes.
- Keep install SQL and matching `--from--to` upgrade scripts consistent.
- Update `README.md` / `CHANGELOG.md` / `docs/` when behavior or docs change.
- Add a short note explaining *why* the change is needed.

## Reporting bugs

Include:

- PostgreSQL version (`SELECT version();`)
- `pg_slow` version (`SELECT extversion FROM pg_extension WHERE extname = 'pg_slow';`)
- Whether `pg_stat_statements` is loaded (`SHOW shared_preload_libraries;`)
- The exact SQL you ran and the error or unexpected result

## License

By contributing, you agree that your contributions are licensed under the Apache License 2.0.
