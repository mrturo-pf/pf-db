# Income ownership backfill gate

This checklist is required before the production income backfill in Neon.

## Gate 1: canonical identity

1. The legacy owner completes Google Sign-In through Identity Platform.
2. Capture the verified token `sub` claim locally as the canonical UID.
3. Never derive or invent a UID from email, local database IDs, or test fixtures.

No canonical UID or email is stored in this repository. The authorized operator must
resolve both locally during the rollout and keep them out of Git, logs, and shared evidence.

## Gate 2: Neon `USR_USER` verification

Using the dedicated Neon/runtime identity and `pf-svc-user` JIT path:

1. Query `USR_USER` by the canonical `identity_uid`.
2. If exactly one active row exists, record its local `USR_USER.id` and continue.
3. If no row exists, provision it through `pf-svc-user`; do not insert a guessed UID manually.
4. Abort on duplicates or a disabled row.
5. Record only sanitized verification status, timestamp, and local user ID in the rollout
   evidence. Do not record the canonical UID, email, tokens, or client secrets.

Verification query for an authorized operator:

```sql
SELECT id, identity_uid, email, status
FROM "USR_USER"
WHERE identity_uid = '<canonical-uid>';
```

## Gate 3: backfill

Only after the Neon user gate passes:

```bash
DATABASE_URL='postgresql+asyncpg://...' \
LEGACY_OWNER_UID='<canonical-uid>' \
uv run python scripts/backfill_income_owner.py
```

The script updates only `USER_ID IS NULL`, runs transactionally, and reports counts for every
user-owned income table. Verify zero remaining NULL ownership before enabling `USER_ONLY` or
applying later `NOT NULL`/FK validation constraints.
