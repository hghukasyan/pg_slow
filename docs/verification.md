# Verification evidence

Authoritative acceptance record for the current extension line. Do not merge results from different commits into one “run”.

## Latest verified extension

| Field | Value |
|---|---|
| Extension version | **1.0.3** |
| Source revision (acceptance evidence) | recorded in release provenance / Git tag at publish time |
| PostgreSQL targets | **14–18** |
| License | Apache-2.0 |

## Regression coverage

`make installcheck` (12 suites):

`pg_slow`, `pg_slow_upgrade`, `pg_slow_schema`, `pg_slow_snapshots`, `pg_slow_contention`, `pg_slow_structural`, `pg_slow_config`, `pg_slow_investigate`, `pg_slow_perf`, `pg_slow_security`, `pg_slow_permissions`, `pg_slow_fix`

Additional checks (CI on PostgreSQL 17):

```sh
python3 tests/contracts/check_public_api.py
python3 tests/contracts/check_report_schema.py
psql -v ON_ERROR_STOP=1 -f tests/independent_correctness.sql
psql -v ON_ERROR_STOP=1 -f tests/external_validation.sql
```

## Security verification coverage

Regression and adversarial suites cover:

- Capture-time query redaction and unauthorized `queryid` exclusion
- Consumer denial of `SELECT` on `pg_slow_snapshot_stmt`
- Explicit `EXECUTE` required for `pg_slow_snapshot`
- Snapshot ownership / manage denial for non-owners
- Cross-cluster ownership non-auto-bind on `1.0.2→1.0.3`
- DEFINER `search_path` hardening expectations

## Upgrade verification

- Chained upgrade scripts through `sql/pg_slow--1.0.2--1.0.3.sql`
- `sql/pg_slow_upgrade.sql` regression path
- Fresh install vs upgrade schema equivalence exercised during 1.0.3 acceptance
- Cross-cluster dump/restore + upgrade: matching role OID on destination does not auto-authorize management after upgrade; admin bind/reassign required

## Cross-cluster ownership

Verified pattern: dump from cluster A, restore into independently initialized cluster B with a colliding role OID, upgrade to 1.0.3, confirm management remains denied until administrator reassignment/bind.

## Compatibility matrix

| PostgreSQL | Verification method | Result (1.0.3 acceptance) |
|---|---|---|
| 14 | Docker `scripts/docker_installcheck.sh 14` | 12/12 passed |
| 15 | Docker `scripts/docker_installcheck.sh 15` | 12/12 passed |
| 16 | Docker `scripts/docker_installcheck.sh 16` | 12/12 passed |
| 17 | Local `make installcheck` | 12/12 passed |
| 18 | Local `make installcheck` | 12/12 passed |

CI workflow: [`.github/workflows/ci.yml`](../.github/workflows/ci.yml) (matrix 14–18). Treat live GitHub Actions status as current CI evidence; do not invent badge results.

## Reproducible commands

```sh
make install
make installcheck
./scripts/docker_installcheck.sh 17
./scripts/make_release_archive.sh
```

## Known limitations (verification scope)

- Table owner/superuser can still read stored statement text directly.
- `pg_read_all_stats` callers may persist broader identities at capture under native rules.
- Dump/restore of snapshot tables typically needs superuser `--disable-triggers`.
- `pg_slow_bind_local_snapshot_ownership()` is admin-only and unsafe after cross-cluster restore without ownership review.
- Monolithic install SQL may contain intermediate `CREATE OR REPLACE` sections; final install order wins.
- No third-party security certification.

See [limitations.md](limitations.md) and [security.md](security.md).
