# PostgreSQL compatibility

## Supported versions

| PostgreSQL | Status |
|---|---|
| 14 | Supported; full `installcheck` verified for 1.0.3 |
| 15 | Supported; full `installcheck` verified for 1.0.3 |
| 16 | Supported; full `installcheck` verified for 1.0.3 |
| 17 | Supported; full `installcheck` verified for 1.0.3 |
| 18 | Supported; full `installcheck` verified for 1.0.3 |
| < 14 | Unsupported |

Runtime dependency: `pg_stat_statements`.

## Version-specific metrics

Some `pg_stat_statements` / catalog fields differ by major version. The extension degrades gracefully where a metric is unavailable (for example certain I/O counters on older majors). Treat cross-major `queryid` comparisons after `pg_upgrade` as incomparable.

## Relocatability

`relocatable = false`. Install into a chosen schema with `CREATE EXTENSION ... WITH SCHEMA`, then leave it there.

## Evidence

See [verification.md](verification.md) for the acceptance matrix and commands.
