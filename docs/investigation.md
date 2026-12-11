# Investigation workflows

Practical starting points. Full API: [api.md](api.md).

## PostgreSQL feels slow right now

```sql
SELECT finding_id, investigation_priority, title, observation_status,
       entity_type, supporting_evidence, investigation_steps
FROM pg_slow_investigate(mode => 'incident');
```

Prioritize `CRITICAL` / `HIGH` findings with `DIRECTLY_OBSERVED` status (blockers, long/idle transactions, vacuum horizon pressure). Follow `investigation_steps` into `pg_slow_root_blockers()`, `pg_slow_blocking_tree()`, and `pg_slow_transactions()`. Do not auto-terminate sessions.

## Performance regressed after a deploy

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

`HIGH_IMPACT_LATENCY_REGRESSION` is not the same as `WORKLOAD_VOLUME_INCREASE`. Incomparable windows are reported explicitly.

Snapshot capture requires an explicit `EXECUTE` grant and persists extension-owned data.

## Queries are blocked

```sql
SELECT * FROM pg_slow_root_blockers();
SELECT * FROM pg_slow_blocking_tree();
SELECT * FROM pg_slow_blocking();
```

Inspect the root holder’s transaction age and state before any manual cancel/terminate outside `pg_slow`.

## Machine-readable report

```sql
SELECT jsonb_pretty(pg_slow_report(mode => 'incident'));
```

Contract: [api.md](api.md) (JSON report section) and [`schemas/pg_slow_report.schema.json`](../schemas/pg_slow_report.schema.json).
