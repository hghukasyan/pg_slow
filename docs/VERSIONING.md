# Versioning policy

`pg_slow` uses [Semantic Versioning](https://semver.org/) for both the project release and the PostgreSQL extension `extversion` (they stay aligned).

## PATCH (`x.y.Z`)

- Correctness fixes
- Security fixes
- Performance improvements that preserve public semantics
- Documentation corrections

## MINOR (`x.Y.0`)

- Backward-compatible functionality
- Additional optional capabilities / columns / parameters with defaults
- Compatible report-schema extensions (additive fields only)

## MAJOR (`X.0.0`)

- Breaking public API changes
- Incompatible storage changes requiring explicit migration
- Incompatible JSON report `schema_version` changes

## Extension vs project version

| Artifact | Source of truth |
|---|---|
| Extension SQL version | `pg_slow.control` `default_version` and `sql/pg_slow--*.sql` |
| Packaged metadata | `META.json` |
| Git release tag | `vMAJOR.MINOR.PATCH` (maintainers only; not automated here) |

Unsupported: promising compatibility for undocumented internal helpers, or across unsupported PostgreSQL major upgrades of historical `queryid` comparisons.

## Stable vs advanced vs internal

See `tests/contracts/public-api.json` and `docs/API.md`.
