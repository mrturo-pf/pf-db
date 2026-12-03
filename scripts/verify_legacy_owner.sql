-- Verify the canonical Identity Platform UID after JIT provisioning.
-- Replace the value with the verified token `sub`; never derive it from email.

SELECT
  id,
  identity_uid,
  email,
  status
FROM "USR_USER"
WHERE identity_uid = '<canonical-identity-uid>';

-- Expected: exactly one row, matching the verified owner, with status ACTIVE.
