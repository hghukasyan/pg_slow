#!/usr/bin/env python3
"""Benchmark pg_slow 0.7.0 unified investigation APIs."""
from __future__ import annotations

import json
import os
import statistics
import time
from datetime import datetime, timezone

try:
    import psycopg
except ImportError:
    import psycopg2 as psycopg  # type: ignore


DSN = os.environ.get(
    "PG_SLOW_BENCH_DSN",
    "host=/Users/haykghukasyan/pg_slow/.pgdata17 port=55417 dbname=postgres",
)
ITERS = int(os.environ.get("PG_SLOW_BENCH_ITERS", "21"))


def connect(dsn: str):
    conn = psycopg.connect(dsn)
    conn.autocommit = True
    return conn


def timed(cur, sql: str, n: int = ITERS) -> list[float]:
    samples: list[float] = []
    for _ in range(n):
        t0 = time.perf_counter()
        cur.execute(sql)
        cur.fetchall()
        samples.append((time.perf_counter() - t0) * 1000.0)
    return samples


def pct(samples: list[float], p: float) -> float:
    if not samples:
        return float("nan")
    ordered = sorted(samples)
    idx = min(len(ordered) - 1, max(0, int(round((p / 100.0) * (len(ordered) - 1)))))
    return ordered[idx]


def main() -> None:
    conn = connect(DSN)
    try:
        with conn.cursor() as cur:
            cur.execute("CREATE EXTENSION IF NOT EXISTS pg_stat_statements")
            cur.execute("CREATE EXTENSION IF NOT EXISTS pg_slow")
            cur.execute("SELECT extversion FROM pg_extension WHERE extname='pg_slow'")
            extver = cur.fetchone()[0]
            cur.execute("SELECT count(*) FROM pg_stat_statements")
            stmts = cur.fetchone()[0]
            cur.execute(
                "SELECT count(*) FROM pg_stat_activity WHERE backend_type='client backend'"
            )
            sessions = cur.fetchone()[0]
            cur.execute(
                "SELECT count(*) FROM pg_class c JOIN pg_namespace n ON n.oid=c.relnamespace "
                "WHERE c.relkind IN ('r','p','m') AND n.nspname NOT IN ('pg_catalog','information_schema')"
            )
            relations = cur.fetchone()[0]

            workloads = {
                "investigate_default": "SELECT * FROM pg_slow_investigate()",
                "investigate_incident": "SELECT * FROM pg_slow_investigate(mode => 'incident')",
                "investigate_workload": "SELECT * FROM pg_slow_investigate(mode => 'workload')",
                "investigate_maintenance": "SELECT * FROM pg_slow_investigate(mode => 'maintenance')",
                "investigate_configuration": "SELECT * FROM pg_slow_investigate(mode => 'configuration')",
                "investigate_full": "SELECT * FROM pg_slow_investigate(mode => 'full', result_limit => 50)",
                "investigation_summary": "SELECT * FROM pg_slow_investigation_summary()",
                "report": "SELECT pg_slow_report()",
                "root_blockers_alone": "SELECT * FROM pg_slow_root_blockers()",
                "config_report_alone": "SELECT * FROM pg_slow_config_report(result_limit => 40)",
            }

            results = {}
            for name, sql in workloads.items():
                samples = timed(cur, sql)
                # observation/finding counts from one call
                cur.execute(sql)
                rows = cur.fetchall()
                report_bytes = None
                if name == "report":
                    report_bytes = len(json.dumps(rows[0][0], default=str).encode())
                results[name] = {
                    "median_ms": round(statistics.median(samples), 3),
                    "p95_ms": round(pct(samples, 95), 3),
                    "p99_ms": round(pct(samples, 99), 3),
                    "iters": len(samples),
                    "result_rows": len(rows),
                    "report_bytes": report_bytes,
                }

            # Application throughput proxy: sum(generate_series) with/without concurrent diagnose
            def throughput(seconds: float = 1.0) -> int:
                end = time.perf_counter() + seconds
                n = 0
                while time.perf_counter() < end:
                    cur.execute("SELECT sum(v)::bigint FROM generate_series(1,1000) v")
                    cur.fetchone()
                    n += 1
                return n

            base_tps = throughput(1.5)
            # interleaved investigation
            end = time.perf_counter() + 1.5
            n = 0
            while time.perf_counter() < end:
                cur.execute("SELECT sum(v)::bigint FROM generate_series(1,1000) v")
                cur.fetchone()
                if n % 10 == 0:
                    cur.execute("SELECT count(*) FROM pg_slow_investigate(mode => 'incident')")
                    cur.fetchone()
                n += 1
            mixed = n

            payload = {
                "generated_at": datetime.now(timezone.utc).isoformat(),
                "extension_version": extver,
                "postgres": cur.execute("SHOW server_version") or None,
                "environment": {
                    "tracked_statements": stmts,
                    "client_sessions": sessions,
                    "user_relations": relations,
                    "iters": ITERS,
                    "dsn_hint": DSN.split()[0],
                },
                "benchmarks": results,
                "application_overhead": {
                    "baseline_loops_per_1_5s": base_tps,
                    "with_sparse_investigate_loops_per_1_5s": mixed,
                    "relative_delta_pct": round(100.0 * (mixed - base_tps) / max(base_tps, 1), 2),
                    "note": "Sparse investigate every 10th loop; not continuous polling.",
                },
            }
            cur.execute("SHOW server_version")
            payload["postgres"] = cur.fetchone()[0]
    finally:
        conn.close()

    out_json = os.path.join(os.path.dirname(__file__), "RESULTS_0.7.0.json")
    with open(out_json, "w", encoding="utf-8") as f:
        json.dump(payload, f, indent=2)
        f.write("\n")

    lines = [
        "# pg_slow 0.7.0 investigation benchmarks",
        "",
        f"Generated: {payload['generated_at']}",
        f"PostgreSQL: {payload['postgres']}",
        f"Extension: {payload['extension_version']}",
        "",
        "## Environment",
        "",
        f"- Tracked statements: {stmts}",
        f"- Client sessions: {sessions}",
        f"- User relations: {relations}",
        f"- Iterations/sample: {ITERS}",
        "",
        "## Results (ms)",
        "",
        "| API | median | p95 | p99 | rows |",
        "|---|---:|---:|---:|---:|",
    ]
    for name, r in results.items():
        lines.append(
            f"| `{name}` | {r['median_ms']} | {r['p95_ms']} | {r['p99_ms']} | {r['result_rows']} |"
        )
    lines += [
        "",
        "## Application overhead (sparse)",
        "",
        f"- Baseline loops / 1.5s: {base_tps}",
        f"- With sparse investigate / 1.5s: {mixed}",
        f"- Relative delta: {payload['application_overhead']['relative_delta_pct']}%",
        "",
        "Unified investigation collects mode-scoped evidence; full mode is explicitly opt-in.",
        "",
    ]
    out_md = os.path.join(os.path.dirname(__file__), "RESULTS_0.7.0.md")
    with open(out_md, "w", encoding="utf-8") as f:
        f.write("\n".join(lines))
    print(json.dumps(payload, indent=2))


if __name__ == "__main__":
    main()
