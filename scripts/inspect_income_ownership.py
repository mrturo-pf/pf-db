"""Read-only, sanitized inventory for the IMP-022 income ownership cutover.

Required environment:

- ``DATABASE_URL`` or ``NEON_DATABASE_URL``: PostgreSQL URL. A migration/operator
  identity with read access to both ``USR_`` and ``INC_`` tables is recommended.

The script never prints the connection URL, email addresses, identity UIDs, financial
values, or row payloads. It performs only SELECT statements and does not mutate schema
or data.
"""

from __future__ import annotations

import asyncio
import hashlib
import os
import re
from urllib.parse import parse_qsl, urlencode, urlsplit, urlunsplit

import asyncpg

_EXPECTED_INCOME_TABLES: tuple[str, ...] = (
    "INC_EMPLOYER",
    "INC_EMP_CONT",
    "INC_PENS_PLAN",
    "INC_HLTH_PLAN",
    "INC_COMP_PLAN",
    "INC_PAYROLL",
    "INC_PAY_PRD_HLTH",
    "INC_PAY_PRD_COMP",
    "INC_PAY_ITEM",
    "INC_PAY_PDF_TEMPLATE",
)
_SAFE_IDENTIFIER = re.compile(r"^[A-Z][A-Z0-9_]*$")


def _quote_identifier(identifier: str) -> str:
    """Quote a discovered uppercase PostgreSQL identifier safely."""
    if not _SAFE_IDENTIFIER.fullmatch(identifier):
        raise RuntimeError(f"Unexpected identifier from catalog: {identifier!r}")
    return f'"{identifier}"'


def _connection_settings() -> tuple[str, bool]:
    """Normalize a SQLAlchemy URL for asyncpg without exposing its value."""
    database_url = os.getenv("DATABASE_URL") or os.getenv("NEON_DATABASE_URL")
    if not database_url:
        raise RuntimeError("DATABASE_URL or NEON_DATABASE_URL is required")
    parsed_url = urlsplit(database_url.replace("postgresql+asyncpg://", "postgresql://", 1))
    query = dict(parse_qsl(parsed_url.query, keep_blank_values=True))
    sslmode = query.pop("sslmode", None)
    query.pop("channel_binding", None)
    normalized_url = urlunsplit(parsed_url._replace(query=urlencode(query)))
    return normalized_url, sslmode != "disable"


async def _user_inventory(connection: asyncpg.Connection) -> None:
    """Print counts and one-way identifiers for local PF users."""
    user_count = await connection.fetchval('SELECT count(*) FROM "USR_USER"')
    active_count = await connection.fetchval(
        'SELECT count(*) FROM "USR_USER" WHERE status = $1', "ACTIVE"
    )
    disabled_count = await connection.fetchval(
        'SELECT count(*) FROM "USR_USER" WHERE status = $1', "DISABLED"
    )
    allowlist_count = await connection.fetchval(
        'SELECT count(*) FROM "USR_REGISTRATION_ALLOWLIST" WHERE is_active = TRUE'
    )
    print(f"users_total={user_count}")
    print(f"users_active={active_count}")
    print(f"users_disabled={disabled_count}")
    print(f"registration_allowlist_active={allowlist_count}")
    rows = await connection.fetch(
        'SELECT id, status, email, identity_uid FROM "USR_USER" ORDER BY id'
    )
    for row in rows:
        email_hash = hashlib.sha256(row["email"].encode()).hexdigest()[:16]
        uid_hash = hashlib.sha256(row["identity_uid"].encode()).hexdigest()[:16]
        print(
            f"user_id={row['id']},status={row['status']},"
            f"email_sha256_16={email_hash},uid_sha256_16={uid_hash}"
        )


async def _income_inventory(connection: asyncpg.Connection) -> None:
    """Print row and null-ownership counts for every discovered income table."""
    discovered = await connection.fetch(
        """
        SELECT table_name
        FROM information_schema.columns
        WHERE table_schema = 'public'
          AND table_name LIKE 'INC_%'
          AND column_name = 'USER_ID'
        ORDER BY table_name
        """
    )
    tables = tuple(row["table_name"] for row in discovered)
    print(f"income_tables_with_user_id={len(tables)}")
    for table in tables:
        quoted = _quote_identifier(table)
        total = await connection.fetchval(f"SELECT count(*) FROM {quoted}")
        nulls = await connection.fetchval(
            f'SELECT count(*) FROM {quoted} WHERE "USER_ID" IS NULL'
        )
        owners = await connection.fetchval(
            f'SELECT count(DISTINCT "USER_ID") FROM {quoted} '
            'WHERE "USER_ID" IS NOT NULL'
        )
        print(f"{table}_rows={total}")
        print(f"{table}_null_user_id={nulls}")
        print(f"{table}_distinct_nonnull_users={owners}")

    missing = sorted(set(_EXPECTED_INCOME_TABLES) - set(tables))
    unexpected = sorted(set(tables) - set(_EXPECTED_INCOME_TABLES))
    print(f"expected_income_tables_missing={','.join(missing) or 'none'}")
    print(f"income_tables_unexpected={','.join(unexpected) or 'none'}")

    constraints = await connection.fetchval(
        """
        SELECT count(*)
        FROM information_schema.table_constraints
        WHERE table_schema = 'public'
          AND table_name LIKE 'INC_%'
          AND constraint_type = 'FOREIGN KEY'
          AND constraint_name ILIKE '%USER%'
        """
    )
    print(f"income_user_foreign_keys={constraints}")


async def main() -> None:
    """Run the read-only inventory and fail closed on connection/query errors."""
    database_url, ssl_required = _connection_settings()
    connection = await asyncpg.connect(database_url, ssl=ssl_required, timeout=20)
    try:
        print("inventory_mode=read_only")
        print(f"database={await connection.fetchval('SELECT current_database()')}")
        print(f"database_role={await connection.fetchval('SELECT current_user')}")
        try:
            await _user_inventory(connection)
        except asyncpg.InsufficientPrivilegeError:
            print("user_inventory=unavailable_insufficient_privilege")
        await _income_inventory(connection)
    finally:
        await connection.close()


if __name__ == "__main__":
    asyncio.run(main())
