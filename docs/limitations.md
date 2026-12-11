# Limitations

Honest operational limits of a statistics-based SQL diagnostic toolkit.

## Evidence, not proof

- Observations from catalogs and `pg_stat_statements` are not necessarily causal proof.
- Correlation across live locks, cumulative counters, and historical snapshots can span different time windows.
- Absence of findings means `NO_SIGNIFICANT_SIGNAL_OBSERVED`, not that the database is healthy.

## Statistics lifecycle

- PostgreSQL may reset or evict statement entries (`pg_stat_statements` deallocation, crash, manual reset).
- Interval analysis requires compatible observation windows; reset/eviction surfaces as `UNCERTAIN` / `INCOMPARABLE`, not fabricated regressions.
- Cumulative averages mix eras unless you compare explicit snapshot intervals.

## Version and environment gaps

- Some metrics vary across PostgreSQL majors.
- Physical disk activity and host CPU utilization cannot always be inferred from PostgreSQL statistics.
- Historical configuration and index state are unknown during regression analysis.

## Cost and scope

- Each call is a point-in-time / stats-window read — not continuous monitoring.
- `full` and configuration-heavy modes are more expensive; validate cost on the target workload.
- No automatic remediation, session termination, plan changes, or configuration writes.

## Security / restore

- Table owner and superuser can still read stored statement text directly.
- Dump/restore of snapshot tables typically needs trigger-disabling privileges.
- Cross-cluster restore requires careful ownership review before bind/reassign.

See [security.md](security.md) and [verification.md](verification.md).
