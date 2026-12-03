-- Approve the verified legacy owner's email for closed JIT registration.
-- Run only after confirming the email belongs to the approved PF legacy owner.
-- This does not create a USR_USER row; first Google Sign-In and the service JIT
-- path must establish the canonical Identity Platform UID.

INSERT INTO "USR_REGISTRATION_ALLOWLIST" (
  normalized_email,
  is_active,
  revoked_at
)
VALUES (
  '<normalized-verified-owner-email>',
  TRUE,
  NULL
)
ON CONFLICT (normalized_email)
DO UPDATE SET
  is_active = TRUE,
  revoked_at = NULL
RETURNING id, normalized_email, is_active, revoked_at;
