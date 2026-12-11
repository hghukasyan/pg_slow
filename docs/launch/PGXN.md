# PGXN distribution — pg_slow 1.0.3

## Prerequisites

- `META.json` version **1.0.3** (aligned with `pg_slow.control`)
- Release archive built from commit `040a3e1ce0ff7dc842cfd85732e618524cd0b6fc`
- SHA-256: `0ae27b1b5f6bf1af7af6ecc8603a3d75c3cb707265396cf4958cb690c66436ef`

## Package

PGXN expects a distribution tarball whose top-level directory matches the extension name/version layout produced by `scripts/make_release_archive.sh`:

```text
pg_slow-1.0.3/
  META.json
  Makefile
  pg_slow.control
  sql/
  README.md
  ...
```

## Publish (maintainer)

1. Confirm clean tree at the release commit (or commit updated `dist/*.sha256` + launch docs first).
2. Rebuild: `./scripts/make_release_archive.sh`
3. Verify checksum: `shasum -a 256 -c dist/pg_slow-1.0.3.tar.gz.sha256`
4. Upload `dist/pg_slow-1.0.3.tar.gz` via [PGXN Manager](https://manager.pgxn.org/) (or `pgxn-upload` if configured).
5. Confirm the release page shows version **1.0.3** and runtime requires PostgreSQL ≥ 14 / `pg_stat_statements`.

## End-user install via PGXN

```sh
pgxn install pg_slow
# or: pgxn install https://…/pg_slow-1.0.3.tar.gz
```

Then:

```sql
CREATE EXTENSION pg_stat_statements;
CREATE EXTENSION pg_slow;
```

(`shared_preload_libraries = 'pg_stat_statements'` + restart still required.)
