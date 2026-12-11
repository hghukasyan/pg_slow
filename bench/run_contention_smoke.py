#!/usr/bin/env python3
"""Multi-session contention smoke + lean latency benchmarks for pg_slow 0.4.0.

Uses real PostgreSQL sessions (psycopg). Cleans up prepared xacts / sessions.
Does not modify production instances — connect to an isolated test database.
"""
from __future__ import annotations

import argparse
import json
import os
import statistics
import sys
import threading
import time
from concurrent.futures import ThreadPoolExecutor, wait
from contextlib import contextmanager
from dataclasses import dataclass, asdict
from typing import Callable, Iterable, List, Optional

try:
    import psycopg
except ImportError:  # pragma: no cover
    import psycopg2 as psycopg  # type: ignore


def connect(dsn: str):
    conn = psycopg.connect(dsn)
    conn.autocommit = True
    return conn


@contextmanager
def session(dsn: str):
    conn = connect(dsn)
    try:
        yield conn
    finally:
        try:
            conn.close()
        except Exception:
            pass


def q(conn, sql: str, params=None):
    with conn.cursor() as cur:
        cur.execute(sql, params)
        if cur.description is None:
            return None
        return cur.fetchall()


def q1(conn, sql: str, params=None):
    rows = q(conn, sql, params)
    return rows[0] if rows else None


@dataclass
class Latency:
    name: str
    samples_ms: List[float]
    sessions: int
    blocking_edges: int
    chain_depth: int

    @property
    def median(self) -> float:
        return statistics.median(self.samples_ms)

    @property
    def p95(self) -> float:
        if len(self.samples_ms) < 2:
            return self.samples_ms[0]
        ordered = sorted(self.samples_ms)
        idx = max(0, int(round(0.95 * (len(ordered) - 1))))
        return ordered[idx]

    @property
    def p99(self) -> float:
        if len(self.samples_ms) < 5:
            return self.p95
        ordered = sorted(self.samples_ms)
        idx = max(0, int(round(0.99 * (len(ordered) - 1))))
        return ordered[idx]


def time_sql(conn, sql: str, iterations: int) -> List[float]:
    samples = []
    for _ in range(iterations):
        t0 = time.perf_counter()
        q(conn, sql)
        samples.append((time.perf_counter() - t0) * 1000.0)
    return samples


def ensure_extension(dsn: str) -> None:
    with session(dsn) as conn:
        q(conn, "CREATE EXTENSION IF NOT EXISTS pg_stat_statements")
        q(conn, "CREATE EXTENSION IF NOT EXISTS pg_slow")
        ver = q1(conn, "SELECT extversion FROM pg_extension WHERE extname='pg_slow'")
        print(f"extension version: {ver[0]}")


def cleanup_locks(dsn: str) -> None:
    with session(dsn) as conn:
        # Rollback any leftover prepared transactions from previous runs
        rows = q(conn, "SELECT gid FROM pg_prepared_xacts") or []
        for (gid,) in rows:
            try:
                q(conn, f"ROLLBACK PREPARED '{gid}'")
            except Exception as exc:  # noqa: BLE001
                print(f"warn: rollback prepared {gid}: {exc}", file=sys.stderr)
        q(conn, "DROP TABLE IF EXISTS pg_slow_contention_t")


def scenario_row_block(dsn: str, waiters: int = 3) -> dict:
    """One idle-in-transaction blocker, N waiting UPDATEs."""
    cleanup_locks(dsn)
    barrier = threading.Barrier(waiters + 1)
    blocker_ready = threading.Event()
    stop = threading.Event()
    results = {"edges": 0, "roots": 0, "transitive": 0, "ok": False}

    def blocker():
        with session(dsn) as conn:
            q(conn, "DROP TABLE IF EXISTS pg_slow_contention_t")
            q(conn, "CREATE TABLE pg_slow_contention_t (id int PRIMARY KEY, v int)")
            q(conn, "INSERT INTO pg_slow_contention_t VALUES (1, 0)")
            conn.autocommit = False
            with conn.cursor() as cur:
                cur.execute("UPDATE pg_slow_contention_t SET v = v + 1 WHERE id = 1")
            blocker_ready.set()
            barrier.wait(timeout=30)
            # Hold until diagnostics sampled
            stop.wait(timeout=60)
            conn.rollback()
            conn.autocommit = True

    def waiter():
        with session(dsn) as conn:
            blocker_ready.wait(timeout=30)
            conn.autocommit = True
            # Issue blocking UPDATE with statement_timeout to avoid hanging forever
            q(conn, "SET statement_timeout = '15s'")
            barrier.wait(timeout=30)
            try:
                q(conn, "UPDATE pg_slow_contention_t SET v = v + 1 WHERE id = 1")
            except Exception:
                pass

    threads = [threading.Thread(target=blocker, daemon=True)]
    threads += [threading.Thread(target=waiter, daemon=True) for _ in range(waiters)]
    for t in threads:
        t.start()

    # Wait until lock waiters appear
    deadline = time.time() + 20
    with session(dsn) as diag:
        while time.time() < deadline:
            n = q1(
                diag,
                """
                SELECT count(*) FROM pg_stat_activity
                WHERE wait_event_type = 'Lock'
                  AND pid <> pg_backend_pid()
                """,
            )[0]
            if n >= waiters:
                break
            time.sleep(0.05)

        edges = q1(diag, "SELECT count(*) FROM pg_slow_blocking()")[0]
        roots = q(diag, "SELECT blocking_pid, transitive_blocked_sessions FROM pg_slow_root_blockers()")
        tree = q(diag, "SELECT max(chain_depth), count(*) FROM pg_slow_blocking_tree()")
        incident = q1(
            diag,
            "SELECT blocking_relationships, root_blockers, blocked_sessions FROM pg_slow_incident()",
        )
        results.update(
            {
                "edges": edges,
                "roots": len(roots or []),
                "transitive": max((r[1] for r in (roots or [])), default=0),
                "max_depth": (tree[0][0] if tree else None),
                "incident": {
                    "blocking_relationships": incident[0],
                    "root_blockers": incident[1],
                    "blocked_sessions": incident[2],
                },
                "ok": edges >= waiters and len(roots or []) == 1,
            }
        )

    stop.set()
    for t in threads:
        t.join(timeout=20)
    cleanup_locks(dsn)
    return results


def scenario_table_lock(dsn: str) -> dict:
    cleanup_locks(dsn)
    ready = threading.Event()
    stop = threading.Event()
    out = {"ok": False}

    def blocker():
        with session(dsn) as conn:
            q(conn, "DROP TABLE IF EXISTS pg_slow_contention_t")
            q(conn, "CREATE TABLE pg_slow_contention_t (id int PRIMARY KEY)")
            q(conn, "INSERT INTO pg_slow_contention_t VALUES (1)")
            conn.autocommit = False
            with conn.cursor() as cur:
                cur.execute("LOCK TABLE pg_slow_contention_t IN ACCESS EXCLUSIVE MODE")
            ready.set()
            stop.wait(timeout=30)
            conn.rollback()
            conn.autocommit = True

    def waiter():
        with session(dsn) as conn:
            ready.wait(timeout=30)
            q(conn, "SET statement_timeout = '10s'")
            try:
                q(conn, "SELECT * FROM pg_slow_contention_t")
            except Exception:
                pass

    threads = [
        threading.Thread(target=blocker, daemon=True),
        threading.Thread(target=waiter, daemon=True),
    ]
    for t in threads:
        t.start()
    time.sleep(0.3)
    with session(dsn) as diag:
        edges = q1(diag, "SELECT count(*) FROM pg_slow_blocking()")[0]
        out["edges"] = edges
        out["ok"] = edges >= 1
    stop.set()
    for t in threads:
        t.join(timeout=15)
    cleanup_locks(dsn)
    return out


def scenario_idle_in_xact(dsn: str) -> dict:
    cleanup_locks(dsn)
    ready = threading.Event()
    stop = threading.Event()
    out = {"ok": False}

    def blocker():
        with session(dsn) as conn:
            q(conn, "DROP TABLE IF EXISTS pg_slow_contention_t")
            q(conn, "CREATE TABLE pg_slow_contention_t (id int PRIMARY KEY, v int)")
            q(conn, "INSERT INTO pg_slow_contention_t VALUES (1, 0)")
            conn.autocommit = False
            with conn.cursor() as cur:
                cur.execute("UPDATE pg_slow_contention_t SET v = 1 WHERE id = 1")
            # Go idle in transaction
            ready.set()
            stop.wait(timeout=30)
            conn.rollback()
            conn.autocommit = True

    def waiter():
        with session(dsn) as conn:
            ready.wait(timeout=30)
            q(conn, "SET statement_timeout = '10s'")
            try:
                q(conn, "UPDATE pg_slow_contention_t SET v = 2 WHERE id = 1")
            except Exception:
                pass

    threads = [
        threading.Thread(target=blocker, daemon=True),
        threading.Thread(target=waiter, daemon=True),
    ]
    for t in threads:
        t.start()
    deadline = time.time() + 15
    with session(dsn) as diag:
        while time.time() < deadline:
            n = q1(diag, "SELECT count(*) FROM pg_slow_blocking()")[0]
            if n >= 1:
                break
            time.sleep(0.05)
        roots = q(diag, "SELECT signals FROM pg_slow_root_blockers()")
        out["roots"] = roots
        out["ok"] = bool(roots) and any(
            "IDLE_TRANSACTION_BLOCKER" in (r[0] or []) for r in roots
        )
    stop.set()
    for t in threads:
        t.join(timeout=15)
    cleanup_locks(dsn)
    return out


def scenario_prepared(dsn: str) -> dict:
    cleanup_locks(dsn)
    out = {"ok": False}
    with session(dsn) as conn:
        q(conn, "DROP TABLE IF EXISTS pg_slow_contention_t")
        q(conn, "CREATE TABLE pg_slow_contention_t (id int PRIMARY KEY, v int)")
        q(conn, "INSERT INTO pg_slow_contention_t VALUES (1, 0)")
        # PREPARE TRANSACTION ends the transaction; close this connection afterwards.
        conn.autocommit = False
        with conn.cursor() as cur:
            cur.execute("UPDATE pg_slow_contention_t SET v = 1 WHERE id = 1")
            cur.execute("PREPARE TRANSACTION 'pg_slow_test_prep'")

    waiter_done = threading.Event()

    def waiter():
        with session(dsn) as w:
            q(w, "SET statement_timeout = '8s'")
            try:
                q(w, "UPDATE pg_slow_contention_t SET v = 2 WHERE id = 1")
            except Exception:
                pass
            waiter_done.set()

    t = threading.Thread(target=waiter, daemon=True)
    t.start()
    time.sleep(0.4)
    with session(dsn) as diag:
        rows = q(
            diag,
            """
            SELECT blocking_pid, observation_status
            FROM pg_slow_blocking()
            """,
        )
        out["rows"] = rows
        out["ok"] = any(r[0] == 0 for r in (rows or []))
    waiter_done.wait(timeout=12)
    t.join(timeout=5)
    with session(dsn) as conn:
        try:
            q(conn, "ROLLBACK PREPARED 'pg_slow_test_prep'")
        except Exception as exc:  # noqa: BLE001
            print(f"warn: rollback prepared: {exc}", file=sys.stderr)
    cleanup_locks(dsn)
    return out


def scenario_empty(dsn: str) -> dict:
    with session(dsn) as conn:
        edges = q1(conn, "SELECT count(*) FROM pg_slow_blocking()")[0]
        tree = q1(conn, "SELECT count(*) FROM pg_slow_blocking_tree()")[0]
        return {"ok": edges == 0 and tree == 0, "edges": edges, "tree": tree}


def benchmark_apis(dsn: str, iterations: int, sessions_hint: int) -> List[Latency]:
    apis = [
        ("pg_slow_blocking()", "SELECT * FROM pg_slow_blocking()"),
        ("pg_slow_blocking_tree()", "SELECT * FROM pg_slow_blocking_tree()"),
        ("pg_slow_root_blockers()", "SELECT * FROM pg_slow_root_blockers()"),
        ("pg_slow_transactions()", "SELECT * FROM pg_slow_transactions(interval '0 seconds')"),
        ("pg_slow_waits()", "SELECT * FROM pg_slow_waits()"),
        ("pg_slow_connections()", "SELECT * FROM pg_slow_connections()"),
        ("pg_slow_vacuum_horizon()", "SELECT * FROM pg_slow_vacuum_horizon(0)"),
        ("pg_slow_incident()", "SELECT * FROM pg_slow_incident()"),
    ]
    out: List[Latency] = []
    with session(dsn) as conn:
        sess = q1(conn, "SELECT count(*) FROM pg_stat_activity")[0]
        edges = q1(conn, "SELECT count(*) FROM pg_slow_blocking()")[0]
        depth = q1(conn, "SELECT COALESCE(max(chain_depth),0) FROM pg_slow_blocking_tree()")[0]
        for name, sql in apis:
            samples = time_sql(conn, sql, iterations)
            out.append(
                Latency(
                    name=name,
                    samples_ms=samples,
                    sessions=sess,
                    blocking_edges=edges,
                    chain_depth=depth,
                )
            )
    _ = sessions_hint
    return out


def throughput_impact(dsn: str, workers: int, seconds: float) -> dict:
    """Compare simple UPDATE throughput with/without periodic incident calls.

    Throughput is measured from server-side row deltas (sum(v)), not a
    client-side counter, to avoid Python lock/GIL artifacts.
    """
    cleanup_locks(dsn)
    with session(dsn) as conn:
        q(conn, "DROP TABLE IF EXISTS pg_slow_bench_t")
        q(conn, "CREATE TABLE pg_slow_bench_t (id int PRIMARY KEY, v bigint)")
        q(conn, "INSERT INTO pg_slow_bench_t SELECT i, 0 FROM generate_series(1, 200) i")

    stop = threading.Event()

    def worker():
        with session(dsn) as conn:
            while not stop.is_set():
                q(
                    conn,
                    "UPDATE pg_slow_bench_t SET v = v + 1 "
                    "WHERE id = (random()*199)::int + 1",
                )

    def sum_v() -> int:
        with session(dsn) as conn:
            return int(q1(conn, "SELECT COALESCE(sum(v),0) FROM pg_slow_bench_t")[0])

    def run(with_diag: bool) -> tuple:
        stop.clear()
        threads = [threading.Thread(target=worker, daemon=True) for _ in range(workers)]
        for t in threads:
            t.start()
        # Warm briefly then sample
        time.sleep(0.2)
        start_v = sum_v()
        t0 = time.perf_counter()
        end = t0 + seconds
        diag_calls = 0
        with session(dsn) as diag:
            while time.perf_counter() < end:
                if with_diag:
                    q(diag, "SELECT * FROM pg_slow_incident()")
                    diag_calls += 1
                else:
                    time.sleep(0.05)
        elapsed = time.perf_counter() - t0
        end_v = sum_v()
        stop.set()
        for t in threads:
            t.join(timeout=10)
        tps = (end_v - start_v) / elapsed if elapsed > 0 else 0.0
        return tps, diag_calls

    base1, _ = run(False)
    with1, calls1 = run(True)
    with2, calls2 = run(True)
    base2, _ = run(False)
    base = (base1 + base2) / 2.0
    with_d = (with1 + with2) / 2.0
    with session(dsn) as conn:
        q(conn, "DROP TABLE IF EXISTS pg_slow_bench_t")
    return {
        "workers": workers,
        "seconds": seconds,
        "metric": "server_side_sum(v)_delta_per_sec",
        "ordering": ["without", "with", "with", "without"],
        "tps_without_diag": round(base, 2),
        "tps_with_incident_polling": round(with_d, 2),
        "delta_pct": round(((with_d - base) / base) * 100.0, 2) if base else None,
        "incident_calls": {"with_1": calls1, "with_2": calls2},
        "raw": {
            "without_1": round(base1, 2),
            "with_1": round(with1, 2),
            "with_2": round(with2, 2),
            "without_2": round(base2, 2),
        },
    }


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--dsn", default=os.environ.get("PG_SLOW_DSN", "dbname=contrib_regression"))
    ap.add_argument("--iterations", type=int, default=30)
    ap.add_argument("--skip-stress", action="store_true")
    ap.add_argument("--json-out", default="")
    args = ap.parse_args()

    ensure_extension(args.dsn)
    cleanup_locks(args.dsn)

    report = {
        "dsn": args.dsn,
        "scenarios": {},
        "benchmarks_uncontended": [],
        "benchmarks_contended": [],
        "throughput": {},
    }

    report["scenarios"]["empty"] = scenario_empty(args.dsn)
    report["scenarios"]["row_block_3"] = scenario_row_block(args.dsn, waiters=3)
    report["scenarios"]["table_lock"] = scenario_table_lock(args.dsn)
    report["scenarios"]["idle_in_xact"] = scenario_idle_in_xact(args.dsn)
    report["scenarios"]["prepared"] = scenario_prepared(args.dsn)

    if not args.skip_stress:
        report["scenarios"]["row_block_10"] = scenario_row_block(args.dsn, waiters=10)

    # Uncontended latency
    for lat in benchmark_apis(args.dsn, args.iterations, 0):
        report["benchmarks_uncontended"].append(
            {
                "api": lat.name,
                "sessions": lat.sessions,
                "blocking_edges": lat.blocking_edges,
                "chain_depth": lat.chain_depth,
                "n": len(lat.samples_ms),
                "median_ms": round(lat.median, 3),
                "p95_ms": round(lat.p95, 3),
                "p99_ms": round(lat.p99, 3),
            }
        )

    # Contended latency: hold a small lock storm during measurement
    stop = threading.Event()
    ready = threading.Event()

    def hold_contention():
        scenario = scenario_row_block  # reuse setup pieces inline
        with session(args.dsn) as conn:
            q(conn, "DROP TABLE IF EXISTS pg_slow_contention_t")
            q(conn, "CREATE TABLE pg_slow_contention_t (id int PRIMARY KEY, v int)")
            q(conn, "INSERT INTO pg_slow_contention_t VALUES (1,0)")
            conn.autocommit = False
            with conn.cursor() as cur:
                cur.execute("UPDATE pg_slow_contention_t SET v=1 WHERE id=1")
            ready.set()
            stop.wait(timeout=120)
            conn.rollback()
            conn.autocommit = True

    def spam_waiters():
        ready.wait(timeout=30)
        with session(args.dsn) as conn:
            q(conn, "SET statement_timeout='30s'")
            try:
                q(conn, "UPDATE pg_slow_contention_t SET v=2 WHERE id=1")
            except Exception:
                pass

    holder = threading.Thread(target=hold_contention, daemon=True)
    holder.start()
    waiters = [threading.Thread(target=spam_waiters, daemon=True) for _ in range(5)]
    for t in waiters:
        t.start()
    time.sleep(0.5)
    for lat in benchmark_apis(args.dsn, max(10, args.iterations // 2), 0):
        report["benchmarks_contended"].append(
            {
                "api": lat.name,
                "sessions": lat.sessions,
                "blocking_edges": lat.blocking_edges,
                "chain_depth": lat.chain_depth,
                "n": len(lat.samples_ms),
                "median_ms": round(lat.median, 3),
                "p95_ms": round(lat.p95, 3),
                "p99_ms": round(lat.p99, 3),
            }
        )
    stop.set()
    holder.join(timeout=10)
    for t in waiters:
        t.join(timeout=10)
    cleanup_locks(args.dsn)

    report["throughput"] = throughput_impact(args.dsn, workers=4, seconds=3.0)

    # Summarize pass/fail
    fails = [k for k, v in report["scenarios"].items() if not v.get("ok")]
    report["all_scenarios_ok"] = len(fails) == 0
    report["failed_scenarios"] = fails

    print(json.dumps(report, indent=2, default=str))
    if args.json_out:
        with open(args.json_out, "w", encoding="utf-8") as f:
            json.dump(report, f, indent=2, default=str)
    return 0 if report["all_scenarios_ok"] else 1


if __name__ == "__main__":
    raise SystemExit(main())
