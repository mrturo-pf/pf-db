#!/usr/bin/env python3
"""Drift check for the payroll runtime role script: only the 16 INC_ tables, no wider privilege, no password.

Fails closed: every GRANT, REVOKE or ALTER DEFAULT PRIVILEGES statement must match one exact approved shape,
exactly once, and the constants and SQL definitions that decide what is granted are pinned verbatim.
"""
from __future__ import annotations

import re
import sys
from collections import Counter
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
SCRIPT = ROOT / "scripts" / "create_pf_payroll_runtime_role.sh"
SCHEMA = ROOT / "db" / "01_schema.sql"
VIEW = "INC_MV_PAY_SUMMARY"
EXPECTED = {
    "INC_CNTRB_CAP", "INC_COMP_PLAN", "INC_COMP_PROV", "INC_EMPLOYER", "INC_EMP_CONT", "INC_HLTH_INST",
    "INC_HLTH_PLAN", "INC_PAYROLL", "INC_PAY_CONCEPT", "INC_PAY_ITEM", "INC_PAY_PDF_TEMPLATE",
    "INC_PAY_PDF_TEMPLATE_FIELD", "INC_PAY_PRD_COMP", "INC_PAY_PRD_HLTH", "INC_PENS_INST", "INC_PENS_PLAN",
}
ATTRIBUTES = ("NOLOGIN", "NOSUPERUSER", "NOCREATEDB", "NOCREATEROLE", "NOREPLICATION", "NOBYPASSRLS")
Q = r'\\?"'  # a double quote, escaped or not (the statements sit inside a shell string)
# The only statements that may start with GRANT: name -> exact shape (whitespace normalized, case-insensitive).
SHAPES = {
    "schema usage": rf"GRANT USAGE ON SCHEMA public TO {Q}\$GROUP_ROLE{Q}",
    "write tables": rf"GRANT SELECT, INSERT, UPDATE, DELETE ON TABLE \$write_tables TO {Q}\$GROUP_ROLE{Q}",
    "view read": rf"GRANT SELECT ON TABLE {Q}{VIEW}{Q} TO {Q}\$GROUP_ROLE{Q}",
    "refresh function": rf"GRANT EXECUTE ON FUNCTION public\.{Q}\$REFRESH_FUNCTION{Q}\(\) TO {Q}\$GROUP_ROLE{Q}",
    "sequences": r"GRANT USAGE, SELECT ON SEQUENCE %s TO %I",
    "membership": rf"GRANT {Q}\$GROUP_ROLE{Q} TO {Q}\$LOGIN_ROLE{Q}",
    # The only REVOKE: converges older environments that granted ALL on the sequences (the grantee is pinned below).
    "sequence revoke": r"REVOKE UPDATE ON SEQUENCE %s FROM %I",
}
# Lines that must each appear exactly once, verbatim.
PINNED_LINES = (
    'GROUP_ROLE="pf_payroll_runtime"',
    'LOGIN_ROLE="pf_payroll_app"',
    'SUMMARY_VIEW="INC_MV_PAY_SUMMARY"',
    'REFRESH_FUNCTION="INC_FN_REFRESH_PAY_SUMMARY"',
    "  FOR seq_oid IN $SEQUENCES_SQL LOOP",
    "    EXECUTE format('GRANT USAGE, SELECT ON SEQUENCE %s TO %I', seq_oid::regclass, '$GROUP_ROLE');",
    "    EXECUTE format('REVOKE UPDATE ON SEQUENCE %s FROM %I', seq_oid::regclass, '$GROUP_ROLE');",
)
# Blocks that must each appear exactly once, verbatim.
NEXTVAL_DEF = r"""NEXTVAL_SQL="SELECT c.relname || '.' || a.attname AS col,
       (regexp_match(pg_get_expr(d.adbin, d.adrelid), 'nextval\\(''(.+)''::regclass\\)'))[1] AS seqname
  FROM pg_attrdef d JOIN pg_class c ON c.oid = d.adrelid
  JOIN pg_attribute a ON a.attrelid = d.adrelid AND a.attnum = d.adnum
  WHERE c.relnamespace = 'public'::regnamespace AND c.relname IN ($table_names)
    AND pg_get_expr(d.adbin, d.adrelid) ILIKE '%nextval%'""" + '"'
SEQUENCES_DEF = r"""SEQUENCES_SQL="SELECT seq FROM (
  SELECT pg_get_serial_sequence(c.oid::regclass::text, a.attname)::regclass::oid AS seq
  FROM pg_class c JOIN pg_attribute a ON a.attrelid = c.oid AND a.attnum > 0 AND NOT a.attisdropped
  WHERE c.relnamespace = 'public'::regnamespace AND c.relname IN ($table_names)
  UNION
  SELECT nv.seqname::regclass::oid FROM ($NEXTVAL_SQL) nv) u WHERE seq IS NOT NULL""" + '"'
VERIFY_DEF = r"""VERIFY_SEQUENCES_SQL="SELECT seq FROM (
  SELECT d.objid::oid AS seq
  FROM pg_depend d JOIN pg_class c ON c.oid = d.refobjid JOIN pg_class s ON s.oid = d.objid
  WHERE d.classid = 'pg_class'::regclass AND d.refclassid = 'pg_class'::regclass AND d.refobjsubid > 0
    AND d.deptype IN ('a', 'i') AND s.relkind = 'S'
    AND c.relnamespace = 'public'::regnamespace AND c.relname IN ($table_names)
  UNION
  SELECT nv.seqname::regclass::oid FROM ($NEXTVAL_SQL) nv) u WHERE seq IS NOT NULL""" + '"'
LOOPS_DEF = """write_tables="" table_names=""
for table in "${INC_TABLES[@]}"; do
  write_tables+="${write_tables:+, }\\"$table\\""
  table_names+="${table_names:+, }'$table'"
done"""
PINNED_BLOCKS = (NEXTVAL_DEF, SEQUENCES_DEF, VERIFY_DEF, LOOPS_DEF)
# Names that are assigned exactly once (a second assignment could change what is granted).
SINGLE_ASSIGNMENTS = (
    "GROUP_ROLE", "LOGIN_ROLE", "SUMMARY_VIEW", "REFRESH_FUNCTION", "SEQUENCES_SQL", "NEXTVAL_SQL",
    "VERIFY_SEQUENCES_SQL",
)
# A privilege statement runs to the next semicolon or single quote (the sequence grant sits in a SQL literal).
PRIVILEGE_STATEMENT = re.compile(r"\b(?:GRANT|REVOKE|ALTER\s+DEFAULT\s+PRIVILEGES)\b[^;']*", re.I)
TABLES_ASSIGNMENT = re.compile(r"\bINC_TABLES\s*(?:\[[^\]]*\])?\s*\+?=")
TABLES_OTHER_WRITE = re.compile(r"\b(?:mapfile|readarray|unset)\b[^\n]*\bINC_TABLES\b|\bread\s+-\w+\s+INC_TABLES\b")
CREATE_ROLE = re.compile(r"\bCREATE\s+(?:ROLE|USER|GROUP)\b", re.I)
GROUP_CREATE = re.compile(rf"\bCREATE\s+ROLE\s+{Q}\$GROUP_ROLE{Q}([^;]*);", re.I)
GROUP_ATTRIBUTES = " ".join(ATTRIBUTES)
# No other way to change a role or to act as another one.
FORBIDDEN = re.compile(
    r"\bALTER\s+(?:ROLE|USER|GROUP)\b|\bSET\s+(?:(?:SESSION|LOCAL)\s+)?(?:ROLE|AUTHORIZATION)\b",
    re.I,
)
# A password operand is never allowed in the script (NULL is the only SQL operand that would be harmless).
# A psql meta-command such as \password is not an operand: it is preceded by a backslash.
PASSWORD = re.compile(
    r"(?<!\\)\bPASSWORD\s*(?:E?['\"]|\$|:)|\bPGPASSWORD\s*=|openssl\s+rand|ROLE_PASSWORD"
    r"|postgres(?:ql)?(?:\+\w+)?://[^\s/@]*:[^\s/@]*@|postgres(?:ql)?://",
    re.I,
)


def code(text: str) -> str:
    """Return the script without comment lines."""
    return "\n".join(line for line in text.splitlines() if not line.lstrip().startswith("#"))


def declared_tables(text: str) -> list[str]:
    match = re.search(r"\bINC_TABLES=\((.*?)\)", text, re.S)
    return match.group(1).split() if match else []


def problems_in(text: str, schema: str) -> list[str]:
    text = code(text)
    problems = []
    if len(TABLES_ASSIGNMENT.findall(text)) != 1 or TABLES_OTHER_WRITE.search(text):
        problems.append("INC_TABLES must be assigned exactly once, with INC_TABLES=( ... )")
    tables = declared_tables(text)
    if set(tables) != EXPECTED or len(tables) != len(EXPECTED):
        problems.append("INC_TABLES differs from the approved 16 tables (a change needs an approved matrix change)")
    lines = text.splitlines()
    for line in PINNED_LINES:
        if lines.count(line) != 1:
            problems.append(f"pinned line must appear exactly once: {line.strip()}")
    for block in PINNED_BLOCKS:
        if text.count(block) != 1:
            problems.append(f"pinned definition must appear exactly once: {block.splitlines()[0]}")
    for name in SINGLE_ASSIGNMENTS:
        if len(re.findall(rf"\b{name}\+?=", text)) != 1:
            problems.append(f"{name} must be assigned exactly once")
    if len(re.findall(r"\b(?:write_tables|table_names)\+?=", text)) != 4:
        problems.append("write_tables and table_names must be assigned only by the approved loop")
    for table in tables:
        if not table.startswith("INC_") or table == VIEW:
            problems.append(f"table not allowed for write access: {table}")
        if f'CREATE TABLE IF NOT EXISTS "{table}"' not in schema:
            problems.append(f"granted table missing from db/01_schema.sql: {table}")
    if f'"{VIEW}"' not in schema:
        problems.append(f"view missing from db/01_schema.sql: {VIEW}")
    counts: Counter[str] = Counter()
    for match in PRIVILEGE_STATEMENT.finditer(text):
        statement = " ".join(match.group().split())
        name = next((n for n, shape in SHAPES.items() if re.fullmatch(shape, statement, re.I)), None)
        if name is None:
            problems.append(f"privilege statement is not an approved shape: {statement}")
        else:
            counts[name] += 1
    for name in SHAPES:
        if counts[name] == 0:
            problems.append(f"approved statement missing: {name}")
        elif counts[name] > 1:
            problems.append(f"approved statement repeated {counts[name]} times: {name}")
    creates = CREATE_ROLE.findall(text)
    group = GROUP_CREATE.search(text)
    if len(creates) != 1 or group is None:
        problems.append("the script must contain exactly one CREATE ROLE statement, for the group role")
    elif not re.fullmatch(GROUP_ATTRIBUTES, " ".join(group.group(1).split())):
        problems.append(f"the CREATE ROLE statement of the group role must be exactly: {GROUP_ATTRIBUTES}")
    if FORBIDDEN.search(text):
        problems.append("ALTER ROLE/USER/GROUP, SET ROLE and SET SESSION AUTHORIZATION are not allowed")
    if PASSWORD.search(text):
        problems.append("a password or connection string appears in the role script")
    if re.search(r"\b(REF_|USR_)|alembic_version", text):
        problems.append("a REF_, USR_ table or alembic_version is named in the role script")
    return problems


def self_test() -> None:
    schema = "".join(f'CREATE TABLE IF NOT EXISTS "{t}" (id int);\n' for t in EXPECTED) + f'"{VIEW}"'
    tables = " ".join(sorted(EXPECTED))
    schema_usage = 'GRANT USAGE ON SCHEMA public TO \\"$GROUP_ROLE\\";\n'
    good = (
        f"INC_TABLES=({tables})\n"
        + "\n".join(PINNED_LINES[:4])
        + "\n"
        + LOOPS_DEF
        + "\n"
        + "\n".join((NEXTVAL_DEF, SEQUENCES_DEF, VERIFY_DEF))
        + "\n"
        + 'CREATE ROLE \\"$GROUP_ROLE\\" NOLOGIN NOSUPERUSER NOCREATEDB NOCREATEROLE NOREPLICATION NOBYPASSRLS;\n'
        + schema_usage
        + 'GRANT SELECT, INSERT, UPDATE, DELETE ON TABLE $write_tables TO \\"$GROUP_ROLE\\";\n'
        + f'GRANT SELECT ON TABLE \\"{VIEW}\\" TO \\"$GROUP_ROLE\\";\n'
        + 'GRANT EXECUTE ON FUNCTION public.\\"$REFRESH_FUNCTION\\"() TO \\"$GROUP_ROLE\\";\n'
        + "\n".join(PINNED_LINES[4:])
        + "\n"
        + 'GRANT \\"$GROUP_ROLE\\" TO \\"$LOGIN_ROLE\\";\n'
        + 'echo "then set it with the psql command \\\\password $LOGIN_ROLE"\n'  # the meta-command is not an operand
    )
    assert problems_in(good, schema) == [], problems_in(good, schema)
    wrapped = good.replace("GRANT USAGE ON SCHEMA", "GRANT USAGE\n    ON SCHEMA")
    assert problems_in(wrapped, schema) == [], problems_in(wrapped, schema)
    bad_cases = (
        good + "GRANT ALL ON TABLE $write_tables TO x;",
        good + 'GRANT SELECT ON TABLE "REF_RATE_UNIT" TO x;',
        good + 'GRANT SELECT ON "INC_PAYROLL" TO x;',  # no TABLE keyword
        good + "GRANT SELECT ON ALL TABLES IN SCHEMA public TO x;",
        good + "GRANT USAGE ON ALL SEQUENCES IN SCHEMA public TO x;",
        good + 'GRANT SELECT (id) ON TABLE "INC_PAYROLL" TO x;',  # column-level
        good + 'GRANT USAGE ON SCHEMA public TO \\"$GROUP_ROLE\\" WITH GRANT OPTION;',
        good + "ALTER DEFAULT PRIVILEGES IN SCHEMA public GRANT SELECT ON TABLES TO x;",
        good + "REVOKE ALL ON SCHEMA public FROM x;",
        good + "GRANT other_role TO x;",
        good + "INC_TABLES+=(INC_EXTRA)\n",
        good + "declare -a INC_TABLES=(INC_PAYROLL)\n",
        good.replace(" NOBYPASSRLS;", ";") + '\necho "create with NOBYPASSRLS"\n',  # keyword only in an echo
        good.replace("NOLOGIN ", ""),
        good + "ALTER ROLE x PASSWORD E'p';",
        good + "ALTER ROLE x PASSWORD :'pw';",
        good + "PGPASSWORD=abc psql",
        good + "u=postgresql://user:secret@host/db",
        good.replace("INC_PAYROLL ", ""),
        good + schema_usage,  # a duplicated approved grant is a failure, not an idempotent repeat
        good + PINNED_LINES[5] + "\n",  # a duplicated sequence grant
        good + PINNED_LINES[6] + "\n",  # a duplicated sequence revoke
        good.replace(PINNED_LINES[6] + "\n", ""),  # the sequence revoke missing
        good.replace(PINNED_LINES[6], PINNED_LINES[6].replace("'$GROUP_ROLE'", "'x'")),  # revoke addressed to another role
        good + "REVOKE USAGE ON SEQUENCE %s FROM %I;",  # another privilege on sequences
        good + "REVOKE UPDATE ON SEQUENCE %s FROM x;",  # another grantee
        good + 'REVOKE UPDATE ON TABLE $write_tables FROM \\"$GROUP_ROLE\\";',  # a table, not a sequence
        good + "REVOKE ALL ON SEQUENCE %s FROM %I;",
        good.replace('REFRESH_FUNCTION="INC_FN_REFRESH_PAY_SUMMARY"', 'REFRESH_FUNCTION="INC_FN_OTHER"'),
        good + 'GROUP_ROLE="pf_payroll_runtime"\n',  # a pinned line twice
        good + 'LOGIN_ROLE="other"\n',  # a second assignment
        good.replace(SEQUENCES_DEF, SEQUENCES_DEF.replace("c.relname IN ($table_names)", "c.relname LIKE 'INC_%'")),
        good.replace(NEXTVAL_DEF, NEXTVAL_DEF.replace("ILIKE '%nextval%'", "ILIKE '%'")),
        good.replace(LOOPS_DEF, LOOPS_DEF.replace("${INC_TABLES[@]}", "${INC_TABLES[@]} x")),
        good.replace("NOBYPASSRLS;", "NOBYPASSRLS IN ROLE x;"),
        good + "ALTER ROLE x SUPERUSER;",
        good + "ALTER USER x SUPERUSER;",
        good + "ALTER GROUP x ADD USER y;",
        good + "SET ROLE x;",
        good + "SET SESSION AUTHORIZATION x;",
        good + "x PASSWORD $$x$$;",
        good + "x PASSWORD $secret;",
        good + 'x PASSWORD "p";',
    )
    for bad in bad_cases:
        assert problems_in(bad, schema), bad


def main() -> int:
    self_test()
    problems = problems_in(SCRIPT.read_text(), SCHEMA.read_text())
    for problem in problems:
        print(f"check_payroll_runtime_role: {problem}", file=sys.stderr)
    return 1 if problems else 0


if __name__ == "__main__":
    sys.exit(main())
