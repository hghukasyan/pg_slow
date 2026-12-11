#!/usr/bin/env python3
"""Compare pg_slow 0.8.0 timings against preserved 0.7.0 baseline."""
from __future__ import annotations

import json
import os
import platform
import statistics
import subprocess
import time
from datetime import datetime, timezone
from pathlib import Path

try:
    import psycopg
except ImportError:
    import psycopg2 as psycopg  # type: ignore

ITERS = int(os.environ.get("PG_SLOW_BENCH_ITERS", "21"))
ROOT = Path(__file__).resolve().parent
RESULTS = ROOT / "results"


def _dsn() -> str:
    if os.environ.get("PG_SLOW_BENCH_DSN") or os.environ.get("DSN"):
        return os.environ.get("PG_SLOW_BENCH_DSN") or os.environ["DSN"]
    host = os.environ.get("PGHOST", "/tmp")
    port = os.environ.get("PGPORT", "5432")
    db = os.environ.get("PGDATABASE", "postgres")
    return f"host={host} port={port} dbname={db}"


def connect():
    conn = psycopg.connect(_dsn())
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
    ordered = sorted(samples)
    idx = min(len(ordered) - 1, max(0, int(round((p / 100.0) * (len(ordered) - 1)))))
    return ordered[idx]


def main() -> None:
    conn = connect()
    cur = conn.cursor()
    cur.execute("SELECT extversion FROM pg_extension WHERE extname='pg_slow'")
    ver = cur.fetchone()[0]
    workloads = {
        "investigate_default": "SELECT * FROM pg_slow_investigate()",
        "investigate_incident": "SELECT * FROM pg_slow_investigate(mode => 'incident')",
        "investigate_workload": "SELECT * FROM pg_slow_investigate(mode => 'workload')",
        "investigate_maintenance": "SELECT * FROM pg_slow_investigate(mode => 'maintenance')",
        "investigate_configuration": "SELECT * FROM pg_slow_investigate(mode => 'configuration')",
        "investigate_full": "SELECT * FROM pg_slow_investigate(mode => 'full', result_limit => 50)",
        "investigation_summary": "SELECT * FROM pg_slow_investigation_summary()",
        "report": "SELECT pg_slow_report()",
        "report_full": "SELECT pg_slow_report(mode => 'full', result_limit => 50)",
        "config_report_alone": "SELECT * FROM pg_slow_config_report(result_limit => 40)",
        "root_blockers_alone": "SELECT * FROM pg_slow_root_blockers()",
    }
    results = {}
    for name, sql in workloads.items():
        samples = timed(cur, sql)
        cur.execute(sql)
        rows = cur.fetchall()
        results[name] = {
            "median_ms": round(statistics.median(samples), 3),
            "p95_ms": round(pct(samples, 95), 3),
            "p99_ms": round(pct(samples, 99), 3),
            "iters": len(samples),
            "result_rows": len(rows),
        }
        print(f"{name}: {results[name]['median_ms']} ms")
    cur.execute("SHOW server_version")
    pg = cur.fetchone()[0]
    cur.execute("SELECT count(*) FROM pg_stat_statements")
    stmts = cur.fetchone()[0]
    conn.close()

    baseline = json.loads((RESULTS / "BASELINE_0.7.0_results.json").read_text())
    base_b = baseline.get("benchmarks", {})
    cmp = {}
    for key, val in results.items():
        b = base_b.get(key)
        if not b:
            cmp[key] = {"status": "NEW", "optimized_median_ms": val["median_ms"]}
            continue
        rel = 100.0 * (val["median_ms"] - b["median_ms"]) / max(b["median_ms"], 1e-9)
        if abs(rel) < 10:
            status = "UNCHANGED_WITHIN_VARIABILITY"
        elif rel < 0:
            status = "IMPROVED"
        else:
            status = "REGRESSED"
        cmp[key] = {
            "status": status,
            "baseline_median_ms": b["median_ms"],
            "optimized_median_ms": val["median_ms"],
            "baseline_p95_ms": b.get("p95_ms"),
            "optimized_p95_ms": val["p95_ms"],
            "relative_change_pct": round(rel, 2),
        }

    payload = {
        "generated_at": datetime.now(timezone.utc).isoformat(),
        "extension_version": ver,
        "postgres": pg,
        "environment": {
            "tracked_statements": stmts,
            "iters": ITERS,
            "arch": platform.machine(),
            "os": platform.platform(),
        },
        "benchmarks": results,
        "comparison_vs_0_7_0": cmp,
        "git_commit": subprocess.check_output(
            ["git", "rev-parse", "HEAD"], text=True
        ).strip(),
        "optimizations": [
            "pg_slow_report single investigate pass",
            "investigate single blocking_tree materialization",
            "config_autovacuum single bounded vacuum/statistics scan",
            "config_planner bounded statistics scan",
            "config_report child budgets follow result_limit",
        ],
    }
    RESULTS.mkdir(parents=True, exist_ok=True)
    out_json = RESULTS / "perf_compare.json"
    out_json.write_text(json.dumps(payload, indent=2) + "\n")
    print(json.dumps(payload, indent=2))
    print(f"Wrote {out_json}", flush=True)


if __name__ == "__main__":
    main()
