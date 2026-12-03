"""Verify legacy income ownership after the guarded backfill.

Required environment:

- ``DATABASE_URL``: PostgreSQL asyncpg connection URL.
- ``LEGACY_OWNER_UID``: canonical Identity Platform UID.

This script is read-only. It does not update rows or change constraints.
"""

from __future__ import annotations

import asyncio
import os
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


def _connection_settings() -> tuple[str, bool, str]:
    """Normalize the Neon URL and read the canonical owner UID."""
    database_url = os.getenv("DATABASE_URL")
    owner_uid = os.getenv("LEGACY_OWNER_UID")
    if not database_url or not owner_uid:
        raise RuntimeError("DATABASE_URL and LEGACY_OWNER_UID are required")

    parsed_url = urlsplit(database_url.replace("postgresql+asyncpg://", "postgresql://", 1))
    query = dict(parse_qsl(parsed_url.query, keep_blank_values=True))
    sslmode = query.pop("sslmode", None)
    query.pop("channel_binding", None)
    normalized_url = urlunsplit(parsed_url._replace(query=urlencode(query)))
    return normalized_url, sslmode != "disable", owner_uid


async def main() -> None:
    """Print ownership verification counts and fail on any invariant violation."""
    database_url, ssl_required, owner_uid = _connection_settings()
    connection = await asyncpg.connect(database_url, ssl=ssl_required, timeout=120)
    try:
        owners = await connection.fetch(
            'SELECT status FROM "USR_USER" WHERE identity_uid = $1', owner_uid
        )
        null_counts = {
            table: await connection.fetchval(
                f'SELECT count(*) FROM "{table}" WHERE "USER_ID" IS NULL'
            )
            for table in _OWNED_TABLES
        }
    finally:
        await connection.close()

    owner_active = len(owners) == 1 and owners[0]["status"] == "ACTIVE"
    total_nulls = sum(null_counts.values())
    print(f"legacy_owner_matches={len(owners)}")
    print(f"legacy_owner_active={owner_active}")
    for table, count in null_counts.items():
        print(f"{table}_null_user_id={count}")
    print(f"total_null_user_id={total_nulls}")
    if not owner_active or total_nulls:
        raise SystemExit(2)


if __name__ == "__main__":
    asyncio.run(main())
