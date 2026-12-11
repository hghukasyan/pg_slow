#!/usr/bin/env python3
"""Large-schema structural diagnostics benchmark for pg_slow 0.5.0."""
from __future__ import annotations

import argparse
import json
import os
import statistics
import sys
import time

try:
    import psycopg
except ImportError:
    import psycopg2 as psycopg  # type: ignore


def connect(dsn: str):
    conn = psycopg.connect(dsn)
    conn.autocommit = True
    return conn


def q(conn, sql, params=None):
    with conn.cursor() as cur:
        cur.execute(sql, params)
        if cur.description is None:
            return None
        return cur.fetchall()


def q1(conn, sql, params=None):
    rows = q(conn, sql, params)
    return rows[0] if rows else None


def ensure_ext(conn):
    q(conn, "CREATE EXTENSION IF NOT EXISTS pg_stat_statements")
    q(conn, "CREATE EXTENSION IF NOT EXISTS pg_slow")
    return q1(conn, "SELECT extversion FROM pg_extension WHERE extname='pg_slow'")[0]


def build_schema(conn, n_tables: int, indexes_per_table: int, schema: str = "pgslow_bench"):
    q(conn, f"DROP SCHEMA IF EXISTS {schema} CASCADE")
    q(conn, f"CREATE SCHEMA {schema}")
    # Parent for FKs
    q(conn, f"CREATE TABLE {schema}.dim (id int PRIMARY KEY)")
    q(conn, f"INSERT INTO {schema}.dim SELECT generate_series(1, 100)")
    for i in range(n_tables):
        t = f"t{i:05d}"
        q(
            conn,
            f"""
            CREATE TABLE {schema}.{t} (
              id int PRIMARY KEY,
              dim_id int REFERENCES {schema}.dim(id),
              a int,
              b int,
              c text
            )
            """,
        )
        # indexes beyond PK
        for j in range(max(0, indexes_per_table - 1)):
            if j == 0:
                q(conn, f"CREATE INDEX ON {schema}.{t} (a)")
            elif j == 1:
                q(conn, f"CREATE INDEX ON {schema}.{t} (a, b)")  # prefix overlap with (a)
            elif j == 2:
                q(conn, f"CREATE INDEX ON {schema}.{t} (b)")
            elif j == 3:
                q(conn, f"CREATE INDEX ON {schema}.{t} (c)")
            else:
                q(conn, f"CREATE INDEX ON {schema}.{t} ((a + {j}))")
        if i % 50 == 0 and i > 0:
            # duplicate pair on occasional tables
            q(conn, f"CREATE INDEX {t}_dup1 ON {schema}.{t} (b, a)")
            q(conn, f"CREATE INDEX {t}_dup2 ON {schema}.{t} (b, a)")


def time_api(conn, sql: str, iterations: int):
    samples = []
    for _ in range(iterations):
        t0 = time.perf_counter()
        q(conn, sql)
        samples.append((time.perf_counter() - t0) * 1000.0)
    samples.sort()
    p95 = samples[max(0, int(round(0.95 * (len(samples) - 1))))]
    p99 = samples[max(0, int(round(0.99 * (len(samples) - 1))))] if len(samples) >= 5 else p95
    return {
        "n": len(samples),
        "median_ms": round(statistics.median(samples), 3),
        "p95_ms": round(p95, 3),
        "p99_ms": round(p99, 3),
    }


def schema_stats(conn, schema: str):
    return {
        "tables": q1(
            conn,
            f"SELECT count(*) FROM pg_class c JOIN pg_namespace n ON n.oid=c.relnamespace "
            f"WHERE n.nspname=%s AND c.relkind='r'",
            (schema,),
        )[0],
        "indexes": q1(
            conn,
            f"SELECT count(*) FROM pg_class c JOIN pg_namespace n ON n.oid=c.relnamespace "
            f"WHERE n.nspname=%s AND c.relkind='i'",
            (schema,),
        )[0],
        "fks": q1(
            conn,
            f"SELECT count(*) FROM pg_constraint con "
            f"JOIN pg_class c ON c.oid=con.conrelid "
            f"JOIN pg_namespace n ON n.oid=c.relnamespace "
            f"WHERE n.nspname=%s AND con.contype='f'",
            (schema,),
        )[0],
    }


APIS = [
    ("pg_slow_indexes", "SELECT * FROM pg_slow_indexes('pgslow_bench', NULL, 0, 100000)"),
    ("pg_slow_unused_indexes", "SELECT * FROM pg_slow_unused_indexes('pgslow_bench', 0, 0, 100000)"),
    ("pg_slow_duplicate_indexes", "SELECT * FROM pg_slow_duplicate_indexes('pgslow_bench', 100000)"),
    ("pg_slow_foreign_keys", "SELECT * FROM pg_slow_foreign_keys('pgslow_bench', 100000)"),
    ("pg_slow_tables", "SELECT * FROM pg_slow_tables('pgslow_bench', 100000)"),
    ("pg_slow_scan_candidates", "SELECT * FROM pg_slow_scan_candidates('pgslow_bench', 0, 0, 0, 100000)"),
    ("pg_slow_hot_updates", "SELECT * FROM pg_slow_hot_updates('pgslow_bench', 0, 1.0, 100000)"),
    ("pg_slow_vacuum", "SELECT * FROM pg_slow_vacuum('pgslow_bench', 100000)"),
    ("pg_slow_statistics", "SELECT * FROM pg_slow_statistics('pgslow_bench', 100000)"),
    ("pg_slow_storage_health", "SELECT * FROM pg_slow_storage_health('pgslow_bench', 100000)"),
    ("pg_slow_index_health", "SELECT * FROM pg_slow_index_health('pgslow_bench', 100000)"),
    ("pg_slow_structural", "SELECT * FROM pg_slow_structural('pgslow_bench', 100000)"),
    ("pg_slow_structural_summary", "SELECT * FROM pg_slow_structural_summary('pgslow_bench')"),
]


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--dsn", default=os.environ.get("PG_SLOW_DSN", "dbname=contrib_regression"))
    ap.add_argument("--tables", default="100,500,1000")
    ap.add_argument("--indexes-per-table", type=int, default=3)
    ap.add_argument("--iterations", type=int, default=11)
    ap.add_argument("--json-out", default="bench/results/structural_bench.json")
    args = ap.parse_args()

    conn = connect(args.dsn)
    ver = ensure_ext(conn)
    report = {
        "extension_version": ver,
        "postgres_version": q1(conn, "SHOW server_version")[0],
        "os": os.uname().sysname + " " + os.uname().release,
        "indexes_per_table": args.indexes_per_table,
        "iterations": args.iterations,
        "sizes": [],
    }

    for n in [int(x) for x in args.tables.split(",") if x.strip()]:
        print(f"building schema tables={n} ...", file=sys.stderr)
        t0 = time.perf_counter()
        build_schema(conn, n, args.indexes_per_table)
        build_s = time.perf_counter() - t0
        stats = schema_stats(conn, "pgslow_bench")
        entry = {"requested_tables": n, "build_seconds": round(build_s, 2), "schema": stats, "apis": {}}
        for name, sql in APIS:
            entry["apis"][name] = time_api(conn, sql, args.iterations)
            # also capture result cardinality once
            entry["apis"][name]["result_rows"] = q1(conn, f"SELECT count(*) FROM ({sql}) s")[0]
        report["sizes"].append(entry)
        print(json.dumps({"tables": n, "summary_ms": entry["apis"]["pg_slow_structural_summary"]}, indent=2), file=sys.stderr)

    q(conn, "DROP SCHEMA IF EXISTS pgslow_bench CASCADE")
    conn.close()
    with open(args.json_out, "w", encoding="utf-8") as f:
        json.dump(report, f, indent=2)
    print(json.dumps({"wrote": args.json_out, "sizes": [s["requested_tables"] for s in report["sizes"]]}, indent=2))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
