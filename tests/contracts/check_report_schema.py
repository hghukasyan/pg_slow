#!/usr/bin/env python3
"""Validate pg_slow_report() against schemas/pg_slow_report.schema.json (required fields)."""
from __future__ import annotations

import json
import os
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
SCHEMA = ROOT / "schemas" / "pg_slow_report.schema.json"


def psql_json(query: str):
    out = subprocess.check_output(
        ["psql", "-v", "ON_ERROR_STOP=1", "-At", "-c", query],
        text=True,
        env=os.environ.copy(),
    ).strip()
    return json.loads(out)


def main() -> int:
    schema = json.loads(SCHEMA.read_text())
    required = schema.get("required", [])
    modes = ["incident", "workload", "maintenance", "configuration", "full"]
    errors: list[str] = []

    for mode in modes:
        report = psql_json(f"SELECT pg_slow_report(mode => '{mode}', result_limit => 15);")
        for field in required:
            if field not in report:
                errors.append(f"{mode}: missing {field}")
        if report.get("schema_version") != "1.0":
            errors.append(f"{mode}: schema_version={report.get('schema_version')}")
        if report.get("investigation_mode") != mode:
            errors.append(
                f"{mode}: investigation_mode={report.get('investigation_mode')}"
            )
        if not isinstance(report.get("findings"), list):
            errors.append(f"{mode}: findings not array")
        summary = report.get("summary") or {}
        for sf in (
            "overall_status",
            "principal_findings",
            "truncation_status",
        ):
            if sf not in summary:
                errors.append(f"{mode}: summary missing {sf}")
        # Sensitive: default must not embed long query= fragments unless include_query_text
        blob = json.dumps(report)
        if " query=" in blob:
            errors.append(f"{mode}: unexpected query text in default report")

    if errors:
        for e in errors:
            print(f"ERROR: {e}", file=sys.stderr)
        return 1
    print(f"JSON schema check OK ({len(modes)} modes)")
    return 0


if __name__ == "__main__":
    sys.exit(main())
