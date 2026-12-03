"""Backfill legacy income rows to one verified local PF user.

Required environment:

- ``DATABASE_URL``: PostgreSQL asyncpg connection URL.
- ``LEGACY_OWNER_UID``: canonical Identity Platform UID resolved after Google Sign-In.

This operation is additive and idempotent. It only updates rows whose USER_ID is
NULL and aborts before mutation when the UID is missing or not uniquely resolvable.
"""

from __future__ import annotations

import asyncio
import os
from collections.abc import Iterable
from urllib.parse import parse_qsl, urlencode, urlsplit, urlunsplit

import asyncpg

_OWNED_TABLES: tuple[str, ...] = (
    "INC_EMPLOYER",
    "INC_EMP_CONT",
    "INC_PENS_PLAN",
    "INC_HLTH_PLAN",
    "INC_COMP_PLAN",
    "INC_PAY_CONCEPT",
    "INC_PAYROLL",
    "INC_PAY_PRD_HLTH",
    "INC_PAY_PRD_COMP",
    "INC_PAY_ITEM",
    "INC_PAY_PDF_TEMPLATE",
)


def _required_environment() -> tuple[str, str, bool]:
    """Read required settings and normalize the Neon URL for asyncpg."""
    database_url = os.getenv("DATABASE_URL")
    owner_uid = os.getenv("LEGACY_OWNER_UID")
    if not database_url:
        raise RuntimeError("DATABASE_URL is required")
    if not owner_uid:
        raise RuntimeError("LEGACY_OWNER_UID is required; never invent an identity UID")
    database_url = database_url.replace("postgresql+asyncpg://", "postgresql://", 1)
    parsed_url = urlsplit(database_url)
    query = dict(parse_qsl(parsed_url.query, keep_blank_values=True))
    sslmode = query.pop("sslmode", None)
    query.pop("channel_binding", None)
    database_url = urlunsplit(
        parsed_url._replace(query=urlencode(query))
    )
    return database_url, owner_uid, sslmode != "disable"


def _validate_table_names(table_names: Iterable[str]) -> None:
    """Keep generated SQL constrained to the reviewed table inventory."""
    if tuple(table_names) != _OWNED_TABLES:
        raise RuntimeError("Income ownership table inventory changed; review before running")


async def backfill() -> dict[str, int]:
    """Assign NULL income ownership to the one verified legacy owner."""
    database_url, owner_uid, ssl_required = _required_environment()
    _validate_table_names(_OWNED_TABLES)
    connection = await asyncpg.connect(database_url, ssl=ssl_required)
    try:
        async with connection.transaction():
            user_rows = await connection.fetch(
                'SELECT id, status FROM "USR_USER" WHERE identity_uid = $1 FOR UPDATE',
                owner_uid,
            )
            if len(user_rows) != 1:
                raise RuntimeError("LEGACY_OWNER_UID did not resolve to exactly one local user")
            owner = user_rows[0]
            if owner["status"] != "ACTIVE":
                raise RuntimeError("Legacy owner local user is not ACTIVE")

            counts: dict[str, int] = {}
            for table_name in _OWNED_TABLES:
                result = await connection.execute(
                    f'UPDATE "{table_name}" SET "USER_ID" = $1 '
                    'WHERE "USER_ID" IS NULL',
                    owner["id"],
                )
                counts[table_name] = int(result.rsplit(" ", 1)[-1])
            return counts
    finally:
        await connection.close()


async def main() -> None:
    """Run the guarded backfill and print deterministic row counts."""
    counts = await backfill()
    for table_name in _OWNED_TABLES:
        print(f"{table_name}: {counts[table_name]}")


if __name__ == "__main__":
    asyncio.run(main())
