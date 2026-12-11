# Contributing to pg_slow

Thanks for helping. `pg_slow` stays intentionally small: a read-only SQL utility on top of `pg_stat_statements`.

## Ground rules

- Prefer pure SQL / PLpgSQL and PGXS.
- Do not add monitoring platforms, HTTP APIs, daemons, collectors, or auto-optimizers.
- Keep the classic API working: `pg_slow()`, `pg_slow(limit)`, `pg_slow(limit, min_calls)`.
- Classic ranking remains by **total** execution time across all databases.
- New APIs should default to `current_database` scope.
- Do not execute captured query text, change plans, or kill sessions.
- Diagnostic suggestions must stay conservative and evidence-based.
- Snapshot tables must not grant PUBLIC read access to historical query text.
- Prefer `SECURITY INVOKER` over `SECURITY DEFINER` for snapshot APIs.
- Keep `sql/pg_slow--0.3.0-additions.sql` in sync when changing snapshot features; regenerate `0.3.0` and `0.2.0--0.3.0` scripts.
- Update `tests/contracts/public-api.json` when changing public signatures; run `tests/contracts/check_public_api.py`.
- Do not expand the public API in patch/RC releases unless required for a release blocker.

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

## Pull requests

- Keep diffs focused and easy to review.
- Update `expected/*.out` when intentional test output changes.
- Keep `sql/pg_slow--0.2.0.sql` and `sql/pg_slow--0.1.0--0.2.0.sql` in sync (upgrade uses `CREATE OR REPLACE`).
- Update `README.md` / `CHANGELOG.md` when behavior or docs change.
- Add a short note explaining *why* the change is needed.

## Reporting bugs

Include:

- PostgreSQL version (`SELECT version();`)
- `pg_slow` version (`SELECT extversion FROM pg_extension WHERE extname = 'pg_slow';`)
- Whether `pg_stat_statements` is loaded (`SHOW shared_preload_libraries;`)
- The exact SQL you ran and the error or unexpected result

## License

By contributing, you agree that your contributions are licensed under the Apache License 2.0.
