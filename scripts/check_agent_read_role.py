#!/usr/bin/env python3
"""Drift check for the read-only agent role grants (IMP-053): no payroll or user table, only schema tables."""
from __future__ import annotations

import re
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
SCRIPT = ROOT / "scripts" / "create_pf_agent_read_role.sh"
SCHEMA = ROOT / "db" / "01_schema.sql"
ALLOWED = {"REF_RATE_UNIT", "REF_RATE_VALUE", "REF_ECON_INDEX", "REF_TAX_BRCKT", "alembic_version"}
WRITE_GRANT = re.compile(r"GRANT\s+[^;]*\b(INSERT|UPDATE|DELETE|TRUNCATE|ALL|REFERENCES|TRIGGER|USAGE\s+ON\s+SEQUENCE)\b", re.I)


def granted_tables(text: str) -> list[str]:
    tables = []
    for block in re.findall(r"GRANT\s+SELECT\s+ON\s+TABLE(.*?)\bTO\b", text, re.S | re.I):
        tables += [t.strip().strip('\\"') for t in block.split(",") if t.strip()]
    return tables


def main() -> int:
    text = SCRIPT.read_text()
    problems = []
    tables = granted_tables(text)
    if not tables:
        problems.append("no GRANT SELECT ON TABLE block found")
    for table in tables:
        if table not in ALLOWED:
            problems.append(f"table not allowed for the agent role: {table}")
        if table.startswith(("INC_", "USR_")):
            problems.append(f"payroll or user table granted: {table}")
    schema = SCHEMA.read_text()
    for table in set(tables) - {"alembic_version"}:
        if f'"{table}"' not in schema and table not in schema:
            problems.append(f"granted table missing from db/01_schema.sql: {table}")
    if WRITE_GRANT.search(text):
        problems.append("a write, sequence or ALL grant appears in the role script")
    for needle in ("NOSUPERUSER", "NOCREATEDB", "NOCREATEROLE", "NOREPLICATION", "NOBYPASSRLS", "CONNECTION LIMIT 1",
                   "default_transaction_read_only = on"):
        if needle not in text:
            problems.append(f"missing role attribute: {needle}")
    for problem in problems:
        print(f"check_agent_read_role: {problem}", file=sys.stderr)
    return 1 if problems else 0


if __name__ == "__main__":
    sys.exit(main())
