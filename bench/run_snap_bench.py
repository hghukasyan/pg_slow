#!/usr/bin/env python3
"""Lean snapshot/regression overhead benchmark for pg_slow 0.3.0."""
from __future__ import annotations

import os
import statistics
import subprocess
import tempfile
from pathlib import Path

HOST = os.environ.get("PGHOST", "/tmp")
PORT = os.environ.get("PGPORT", "5432")
DB = os.environ.get("PGDATABASE", "postgres")
TARGET = int(os.environ.get("BENCH_ENTRIES", "200"))
ITERS = int(os.environ.get("ITERATIONS", "21"))

PSQL = [
    "psql",
    "-v",
    "ON_ERROR_STOP=1",
    "-h",
    HOST,
    "-p",
    PORT,
    "-d",
    DB,
    "-X",
    "-q",
]


def run(sql: str, tuples: bool = False) -> str:
    cmd = PSQL + (["-Atc", sql] if tuples else ["-c", sql])
    return subprocess.check_output(cmd, text=True)


def measure(label: str, sql: str) -> tuple[float, float]:
    times: list[float] = []
    for _ in range(ITERS):
        out = subprocess.check_output(
            PSQL + ["-c", f"EXPLAIN (ANALYZE, TIMING OFF, SUMMARY ON) {sql}"],
            text=True,
        )
        for line in out.splitlines():
            if "Execution Time:" in line:
                times.append(float(line.split()[2]))
    times = sorted(times[1:])
    med = statistics.median(times)
    p95 = times[int(0.95 * (len(times) - 1))]
    print(f"{label} median_ms={med:.3f} p95_ms={p95:.3f}")
    return med, p95


def main() -> None:
    ver = run("SELECT version();", True).strip()
    pss = run(
        "SELECT extversion FROM pg_extension WHERE extname='pg_stat_statements';",
        True,
    ).strip()
    ext = run(
        "SELECT extversion FROM pg_extension WHERE extname='pg_slow';", True
    ).strip()

    run("SELECT pg_stat_statements_reset();")
    run("DROP SCHEMA IF EXISTS slow_bench CASCADE; CREATE SCHEMA slow_bench;")
    stmts = ["BEGIN;"]
    stmts += [f"CREATE UNLOGGED TABLE slow_bench.t_{i}(x int);" for i in range(1, TARGET + 1)]
    stmts += ["COMMIT;"]
    stmts += [f"SELECT count(*) FROM slow_bench.t_{i};" for i in range(1, TARGET + 1)]
    with tempfile.NamedTemporaryFile("w", suffix=".sql", delete=False) as fh:
        fh.write("\n".join(stmts))
        path = fh.name
    subprocess.check_call(PSQL + ["-f", path], stdout=subprocess.DEVNULL)
    os.unlink(path)

    actual = int(
        run(
            "SELECT count(*) FROM pg_stat_statements "
            "WHERE queryid IS NOT NULL AND dbid = "
            "(SELECT oid FROM pg_database WHERE datname = current_database());",
            True,
        )
    )
    print(f"actual_tracked_entries={actual}")

    run("SELECT deleted_count FROM pg_slow_prune_snapshots(0,false);")
    run(
        "SELECT pg_slow_snapshot('bench_a'); "
        "SELECT pg_sleep(0.02); "
        "SELECT pg_slow_snapshot('bench_b'); "
        "SELECT pg_sleep(0.02); "
        "SELECT pg_slow_snapshot('bench_c'); "
        "SELECT pg_sleep(0.02); "
        "SELECT pg_slow_snapshot('bench_d');"
    )

    rows = []
    for label, sql in [
        ("pg_slow_snapshot()", "SELECT pg_slow_snapshot(NULL)"),
        ("pg_slow_delta()", "SELECT * FROM pg_slow_delta('bench_a','bench_b',50)"),
        (
            "pg_slow_regressions()",
            "SELECT * FROM pg_slow_regressions('bench_a','bench_b','bench_c','bench_d',50)",
        ),
        (
            "pg_slow_compare_summary()",
            "SELECT * FROM pg_slow_compare_summary('bench_a','bench_b','bench_c','bench_d')",
        ),
        ("pg_slow_storage()", "SELECT * FROM pg_slow_storage()"),
        ("pg_slow()", "SELECT * FROM pg_slow(10,1)"),
    ]:
        med, p95 = measure(label, sql)
        rows.append((label, med, p95))

    storage_rows = []
    for n in (10, 50, 100):
        run("SELECT deleted_count FROM pg_slow_prune_snapshots(0,false);")
        run(
            "DO $$ BEGIN "
            f"FOR i IN 1..{n} LOOP PERFORM pg_slow_snapshot('grow_' || i); END LOOP; "
            "END $$;"
        )
        sc = run(
            "SELECT snapshot_count||'|'||statement_row_count||'|'||total_bytes||'|'||total_pretty "
            "FROM pg_slow_storage();",
            True,
        ).strip()
        print(f"storage_snapshots={n} => {sc}")
        storage_rows.append((n, *sc.split("|", 3)))
        run("SELECT deleted_count FROM pg_slow_prune_snapshots(0,false);")

    run("DROP SCHEMA IF EXISTS slow_bench CASCADE;")

    out = Path(__file__).resolve().parent / "results" / "snap_bench.md"
    out.parent.mkdir(parents=True, exist_ok=True)
    out.write_text(
        f"""# pg_slow 0.3.0 benchmark results

## Environment

- PostgreSQL: {ver}
- pg_stat_statements: {pss}
- pg_slow: {ext}
- OS: Darwin arm64
- Iterations: {ITERS} (first discarded; median/p95 of remaining)
- Method: EXPLAIN (ANALYZE, TIMING OFF, SUMMARY ON)
- Actual tracked entries: {actual}
- Note: host was disk-constrained; larger 5k/10k tracked-entry matrices were not re-measured in this pass.

## Function overhead

| API | median_ms | p95_ms |
|---|---:|---:|
"""
        + "\n".join(f"| {a} | {b:.3f} | {c:.3f} |" for a, b, c in rows)
        + """

## Storage growth

| snapshots | snapshot_count | statement_rows | total_bytes | pretty |
|---:|---:|---:|---:|---|
"""
        + "\n".join(
            f"| {n} | {sc} | {sr} | {tb} | {tp} |"
            for n, sc, sr, tb, tp in storage_rows
        )
        + "\n"
    )
    print(f"wrote {out}")


if __name__ == "__main__":
    main()
