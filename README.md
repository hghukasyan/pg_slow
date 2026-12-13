<p align="center">
  <img src="assets/pg_slow-logo.jpg" alt="pg_slow" width="420" />
</p>

# pg_slow

SQL-native PostgreSQL performance investigation.

**Website:** [hghukasyan.github.io/pg_slow](https://hghukasyan.github.io/pg_slow/)

A PostgreSQL extension for investigating slow queries, workload regressions, lock contention, structural issues and configuration signals directly from SQL.

[![Website](https://img.shields.io/badge/website-hghukasyan.github.io%2Fpg__slow-171917)](https://hghukasyan.github.io/pg_slow/)
[![Version](https://img.shields.io/badge/version-1.0.3-blue)](https://github.com/hghukasyan/pg_slow)
[![PostgreSQL](https://img.shields.io/badge/PostgreSQL-14%E2%80%9318-336791)](docs/compatibility.md)
[![License](https://img.shields.io/badge/license-Apache%202.0-green)](LICENSE)
[![CI](https://github.com/hghukasyan/pg_slow/actions/workflows/ci.yml/badge.svg)](https://github.com/hghukasyan/pg_slow/actions/workflows/ci.yml)

PostgreSQL exposes rich performance statistics, but incident investigation usually means joining several system views, catalogs and historical windows by hand. `pg_slow` is a SQL investigation layer over those observations: prioritized findings, supporting evidence and follow-up steps—without an external agent, background worker or separate monitoring service.

It does **not** auto-remediate. Snapshot APIs persist extension-owned data when you capture history explicitly.

```sql
SELECT finding_id,
       investigation_priority,
       title,
       observation_status,
       entity_type,
       left(supporting_evidence, 120) AS evidence,
       left(investigation_steps, 120) AS next_steps
FROM pg_slow_investigate();
```

Illustrative quiet-cluster result:

```text
 finding_id                    | investigation_priority | title                         | observation_status
 NO_SIGNIFICANT_SIGNAL_OBSERVED| INFO                   | No significant signal observed| DIRECTLY_OBSERVED
```

Verified contention example (isolated test database): an idle/active holder blocking three waiters produced one principal `MULTI_LEVEL_BLOCKING_CHAIN` / `HIGH` finding with `transitive_blocked=3`, pointing to `pg_slow_root_blockers()` and `pg_slow_blocking_tree()`—not automatic terminate.

## Quick start

**1. Prerequisites.** PostgreSQL 14–18. Load `pg_stat_statements` (restart required):

```conf
shared_preload_libraries = 'pg_stat_statements'
```

**2. Install from source.**

```sh
make
sudo make install
```

**3. Create extensions.**

```sql
CREATE EXTENSION pg_stat_statements;
CREATE EXTENSION pg_slow;
```

**4. Investigate.**

```sql
SELECT * FROM pg_slow_investigate();                 -- incident mode (default)
SELECT * FROM pg_slow_investigate(mode => 'workload');
SELECT * FROM pg_slow();                             -- classic total-time ranking
SELECT jsonb_pretty(pg_slow_report());
```

Details: [docs/installation.md](docs/installation.md).

## Capabilities

| Area | Purpose | Representative API |
|---|---|---|
| Unified investigation | Prioritized findings with evidence | `pg_slow_investigate()` |
| Query performance | Total-time ranking and per-query signals | `pg_slow()`, `pg_slow_diagnose()` |
| Historical regressions | Manual intervals; latency vs volume separated | `pg_slow_snapshot()`, `pg_slow_regressions()` |
| Lock contention | Live blockers, waits, long transactions | `pg_slow_root_blockers()`, `pg_slow_blocking_tree()` |
| Structural health | Index/table/vacuum catalog observations | `pg_slow_structural()`, `pg_slow_vacuum()` |
| Configuration | Allowlisted settings correlated with evidence | `pg_slow_config_report()` |
| JSON reporting | Machine-readable investigation contract (`schema_version` 1.0) | `pg_slow_report()` |

Complete reference: [docs/api.md](docs/api.md).

Investigation modes: `incident` (default, low cost), `workload`, `maintenance`, `configuration`, `full` (explicit, highest cost). Prefer `incident` / `workload` for frequent checks.

## Workflows

### PostgreSQL is slow right now

```sql
SELECT * FROM pg_slow_investigate(mode => 'incident');
```

Focus on `CRITICAL` / `HIGH` findings with `DIRECTLY_OBSERVED` status. Follow `investigation_steps`; do not terminate sessions from inside `pg_slow`.

### Performance regressed after deployment

```sql
SELECT pg_slow_snapshot('b0');
-- baseline workload
SELECT pg_slow_snapshot('b1');
SELECT pg_slow_snapshot('c0');
-- current workload
SELECT pg_slow_snapshot('c1');

SELECT * FROM pg_slow_investigate(
    mode => 'workload',
    baseline_start => 'b0', baseline_end => 'b1',
    current_start => 'c0', current_end => 'c1'
);
```

Volume increases are not reported as latency regressions. Capture requires an explicit `EXECUTE` grant and writes snapshot tables.

### Queries are blocked

```sql
SELECT * FROM pg_slow_root_blockers();
SELECT * FROM pg_slow_blocking_tree();
```

### Machine-readable investigation

```sql
SELECT pg_slow_report(mode => 'incident');
```

JSON contract: [docs/api.md](docs/api.md). Workflows: [docs/investigation.md](docs/investigation.md).

## Architecture

```text
PostgreSQL statistics & catalogs
        │
        ├─► live contention / sessions
        ├─► statement ranking (pg_stat_statements)
        ├─► structural & vacuum catalogs
        ├─► allowlisted configuration
        └─► optional historical snapshots
                │
                ▼
        evidence correlation
                │
                ▼
   prioritized SQL findings + JSON report
```

Pure SQL / PL/pgSQL. No C extension, no background worker, no external collector.

## Performance

Verified on PostgreSQL **17.11**, extension **0.8.0** (API-compatible path retained by 1.0.x), quiet local Homebrew cluster:

| Call | Median latency |
|---|---|
| `pg_slow_report()` | ~3.8 ms (was ~7.4 ms on 0.7.0; ≈49% faster) |
| `pg_slow_investigate()` incident | ~3.8 ms |

1.0.x security patches do not claim additional performance wins. Methodology and JSON evidence: [docs/performance.md](docs/performance.md). Not zero overhead; validate on your hardware.

## Compatibility

| PostgreSQL | Status |
|---|---|
| 14–18 | Supported; 1.0.3 full `installcheck` verified |
| < 14 | Unsupported |

Evidence: [docs/compatibility.md](docs/compatibility.md), [docs/verification.md](docs/verification.md).

## Security

| Surface | Model |
|---|---|
| Diagnostics (investigate, ranking, contention, structural, config) | `SECURITY INVOKER` |
| Snapshot lifecycle (capture, delete, prune, reassign, bind) | Narrow `SECURITY DEFINER` + fixed `search_path` |

- `pg_slow_snapshot` is **not** granted to `PUBLIC` — grant writers explicitly.
- Do not grant `SELECT` on `pg_slow_snapshot_stmt` to consumers; APIs redact to native visibility.
- Snapshot management requires verified same-cluster ownership (or table owner / superuser).
- Upgrade `1.0.2→1.0.3` does not auto-bind ownership after restore/OID collision risk.

Policy: [SECURITY.md](SECURITY.md). Detail: [docs/security.md](docs/security.md).

## Limitations

- Statistics observations are not causal proof.
- Statement stats may reset or evict; incomparable windows are reported, not invented.
- Some metrics differ across PostgreSQL versions.
- Host CPU and physical disk activity are not always visible from PostgreSQL stats.
- Expensive modes (`full`, heavy configuration) need workload-specific cost review.
- No automatic remediation.

More: [docs/limitations.md](docs/limitations.md).

## Documentation

| Doc | Topic |
|---|---|
| [Website](https://hghukasyan.github.io/pg_slow/) | Playground, docs, and benchmarks |
| [docs/installation.md](docs/installation.md) | Install and configuration |
| [docs/api.md](docs/api.md) | Public SQL API and JSON schema |
| [docs/investigation.md](docs/investigation.md) | Diagnostic workflows |
| [docs/snapshots.md](docs/snapshots.md) | Historical capture and deltas |
| [docs/security.md](docs/security.md) | Permissions and ownership |
| [docs/performance.md](docs/performance.md) | Benchmark methodology |
| [docs/compatibility.md](docs/compatibility.md) | PostgreSQL support matrix |
| [docs/upgrades.md](docs/upgrades.md) | Upgrade, backup, restore |
| [docs/verification.md](docs/verification.md) | Acceptance evidence |
| [docs/limitations.md](docs/limitations.md) | Operational limits |
| [CHANGELOG.md](CHANGELOG.md) | Release history |

## Contributing

See [CONTRIBUTING.md](CONTRIBUTING.md). Run `make installcheck` before opening a PR.

## Security reporting

See [SECURITY.md](SECURITY.md).

## License

Apache License 2.0. See [LICENSE](LICENSE).
