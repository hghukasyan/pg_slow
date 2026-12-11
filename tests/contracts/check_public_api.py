#!/usr/bin/env python3
"""Compare installed pg_slow public API against tests/contracts/public-api.json.

Exit 0 on match. Exit 1 on incompatible changes to stable/advanced public APIs.
Internal helpers are reported as warnings only when missing/extra.
"""
from __future__ import annotations

import json
import os
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
MANIFEST = ROOT / "tests" / "contracts" / "public-api.json"


def psql_json(query: str) -> object:
    env = os.environ.copy()
    cmd = [
        "psql",
        "-v",
        "ON_ERROR_STOP=1",
        "-At",
        "-c",
        query,
    ]
    # Honor PGHOST/PGPORT/PGDATABASE from environment
    out = subprocess.check_output(cmd, env=env, text=True).strip()
    return json.loads(out) if out else []


def main() -> int:
    if not MANIFEST.exists():
        print(f"ERROR: missing manifest {MANIFEST}", file=sys.stderr)
        return 1

    manifest = json.loads(MANIFEST.read_text())
    expected = {
        (f["function_name"], f.get("identity_args") or ""): f
        for f in manifest["functions"]
        if f.get("api_class") in ("stable_public", "advanced_public")
    }
    internal = {
        (f["function_name"], f.get("identity_args") or "")
        for f in manifest["functions"]
        if f.get("api_class") == "internal"
    }

    installed = psql_json(
        """
        SELECT COALESCE(json_agg(row_to_json(t) ORDER BY t.function_name, t.identity_args), '[]'::json)
        FROM (
          SELECT
            p.proname AS function_name,
            pg_get_function_identity_arguments(p.oid) AS identity_args,
            pg_get_function_result(p.oid) AS result,
            CASE p.provolatile WHEN 'i' THEN 'IMMUTABLE' WHEN 's' THEN 'STABLE' ELSE 'VOLATILE' END AS volatility,
            CASE p.proparallel WHEN 's' THEN 'PARALLEL SAFE' WHEN 'r' THEN 'PARALLEL RESTRICTED' ELSE 'PARALLEL UNSAFE' END AS parallel_safety,
            p.prosecdef AS security_definer
          FROM pg_proc p
          JOIN pg_namespace n ON n.oid = p.pronamespace
          JOIN pg_extension e ON e.extname = 'pg_slow' AND e.extnamespace = n.oid
          WHERE p.proname LIKE 'pg_slow%'
        ) t;
        """
    )

    actual = {(r["function_name"], r.get("identity_args") or ""): r for r in installed}

    errors: list[str] = []
    warnings: list[str] = []

    for key, exp in expected.items():
        if key not in actual:
            errors.append(f"REMOVED public function: {key[0]}({key[1]})")
            continue
        act = actual[key]
        if act["result"] != exp["result"]:
            errors.append(
                f"RETURN TYPE CHANGE: {key[0]}({key[1]})\n  expected: {exp['result']}\n  actual:   {act['result']}"
            )
        if act["volatility"] != exp["volatility"]:
            errors.append(
                f"VOLATILITY CHANGE: {key[0]}({key[1]}): {exp['volatility']} -> {act['volatility']}"
            )
        if act["parallel_safety"] != exp["parallel_safety"]:
            errors.append(
                f"PARALLEL CHANGE: {key[0]}({key[1]}): {exp['parallel_safety']} -> {act['parallel_safety']}"
            )
        if act["security_definer"] and not exp.get("security_definer"):
            errors.append(f"SECURITY DEFINER introduced: {key[0]}({key[1]})")
        if (not act["security_definer"]) and exp.get("security_definer"):
            errors.append(f"SECURITY DEFINER removed: {key[0]}({key[1]})")

    # Ambiguous overloads / unexpected public signatures with same name as stable
    public_names = {k[0] for k in expected}
    for key, act in actual.items():
        if key in expected or key in internal:
            continue
        if key[0] in public_names:
            errors.append(f"UNEXPECTED OVERLOAD of public API: {key[0]}({key[1]})")
        elif key[0].startswith("pg_slow_"):
            warnings.append(f"UNDOCUMENTED function: {key[0]}({key[1]})")

    for key in internal:
        if key not in actual:
            warnings.append(f"missing internal helper: {key[0]}({key[1]})")

    # Report schema version sanity
    try:
        report = psql_json("SELECT pg_slow_report(result_limit => 5);")
        if isinstance(report, dict) and report.get("schema_version") != manifest.get(
            "json_report_schema_version"
        ):
            errors.append(
                f"JSON schema_version mismatch: {report.get('schema_version')} != {manifest.get('json_report_schema_version')}"
            )
        for field in (
            "schema_version",
            "extension_version",
            "postgres_version",
            "generated_at",
            "investigation_mode",
            "scope",
            "observation_window",
            "completeness",
            "summary",
            "findings",
            "limitations",
        ):
            if isinstance(report, dict) and field not in report:
                errors.append(f"JSON report missing required field: {field}")
    except subprocess.CalledProcessError as exc:
        errors.append(f"pg_slow_report() failed during contract check: {exc}")

    for w in warnings:
        print(f"WARN: {w}")
    if errors:
        for e in errors:
            print(f"ERROR: {e}", file=sys.stderr)
        print(f"Contract check FAILED ({len(errors)} errors, {len(warnings)} warnings)")
        return 1

    print(
        f"Contract check OK ({len(expected)} public signatures, {len(warnings)} warnings)"
    )
    return 0


if __name__ == "__main__":
    sys.exit(main())
