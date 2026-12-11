# Snapshots and historical analysis

Manual workload snapshots persist extension-owned tables (`pg_slow_snapshot`, `pg_slow_snapshot_stmt`). They are not granted to `PUBLIC`.

## Capture

```sql
-- Requires explicit EXECUTE grant (not PUBLIC):
GRANT EXECUTE ON FUNCTION pg_slow_snapshot(text, text) TO snapshot_writer_role;

SELECT pg_slow_snapshot('before_deploy');
SELECT pg_slow_snapshot('after_deploy', 'post-release window');
SELECT * FROM pg_slow_snapshots();
```

Capture redacts statement text/identities to the effective caller’s native visibility.

## Interval analysis

```sql
SELECT * FROM pg_slow_delta('before_deploy', 'after_deploy');
SELECT * FROM pg_slow_regressions('b0', 'b1', 'c0', 'c1');
```

Interval means use additive counter deltas only:

```text
interval_mean_exec_time = delta_total_exec_time / delta_calls
```

Never subtract cumulative means, minima, maxima, or standard deviations. Do not invent interval percentiles from those statistics.

## Retention

```sql
SELECT * FROM pg_slow_storage();
SELECT * FROM pg_slow_prune_snapshots(keep_last => 20, dry_run => true);
SELECT pg_slow_delete_snapshot('before_deploy');
```

Delete/prune require verified same-cluster ownership, table owner, or superuser.

## Ownership recovery

```sql
SELECT pg_slow_bind_local_snapshot_ownership();  -- confirmed same-cluster only
SELECT pg_slow_reassign_snapshot_owner('snap', 'intended_owner');
```

Details: [security.md](security.md), [upgrades.md](upgrades.md).
