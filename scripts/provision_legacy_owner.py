"""Trigger allowlisted legacy-owner JIT provisioning through the public gateway.

Token input:

- ``secrets/user_identity_token.env``: local git-ignored file containing
  ``PF_IDENTITY_TOKEN='...'`` with owner-only permissions; or
- ``PF_IDENTITY_TOKEN``: temporary environment override.

The token is read locally and never printed.

Optional environment:

- ``USER_GATEWAY_URL``: gateway base URL. Defaults to the PF GCP gateway.

The request intentionally lists workspaces. A zero-workspace user is valid, and
this request causes the gateway to introspect/JIT-provision the local PF user
without exposing the private introspection endpoint.
"""

from __future__ import annotations

import json
import os
from pathlib import Path
import stat
import sys
import urllib.error
import urllib.request
from uuid import uuid4

_DEFAULT_GATEWAY = "https://pf-svc-88uq0qjn.uc.gateway.dev"
_TOKEN_FILE = Path(__file__).resolve().parents[1] / "secrets" / "user_identity_token.env"


def _token_from_file() -> str | None:
    """Read only PF_IDENTITY_TOKEN from the ignored local env file."""
    if not _TOKEN_FILE.is_file():
        return None
    mode = stat.S_IMODE(_TOKEN_FILE.stat().st_mode)
    if mode & (stat.S_IRGRP | stat.S_IWGRP | stat.S_IROTH | stat.S_IWOTH):
        raise RuntimeError(f"Token file must be owner-readable only: {_TOKEN_FILE}")
    for line in _TOKEN_FILE.read_text(encoding="utf-8").splitlines():
        stripped = line.strip()
        if not stripped or stripped.startswith("#"):
            continue
        key, separator, value = stripped.partition("=")
        if key.strip() != "PF_IDENTITY_TOKEN" or not separator:
            continue
        value = value.strip()
        if len(value) >= 2 and value[0] == value[-1] and value[0] in {"'", '"'}:
            value = value[1:-1]
        return value
    return None


def main() -> int:
    """Provision the verified legacy owner through the public user contract."""
    try:
        token = os.environ.get("PF_IDENTITY_TOKEN") or _token_from_file()
    except (OSError, RuntimeError) as error:
        print(str(error), file=sys.stderr)
        return 2
    if not token:
        print(
            f"Set PF_IDENTITY_TOKEN or create {_TOKEN_FILE}; do not invent or print a UID/token.",
            file=sys.stderr,
        )
        return 2
    if len(token) < 1000 or token.count(".") != 2:
        print(
            "Identity token must be a JWT with three segments and at least 1000 characters; "
            "refresh the Google ID token and try again.",
            file=sys.stderr,
        )
        return 2

    gateway = os.environ.get("USER_GATEWAY_URL", _DEFAULT_GATEWAY).rstrip("/")
    request = urllib.request.Request(
        f"{gateway}/user/workspaces",
        method="GET",
        headers={
            "Authorization": f"Bearer {token}",
            "X-Forwarded-Authorization": f"Bearer {token}",
            "X-Request-ID": str(uuid4()),
            "Accept": "application/json",
        },
    )
    try:
        with urllib.request.urlopen(request, timeout=60) as response:
            payload = response.read().decode("utf-8")
            if response.status != 200:
                print(f"Unexpected gateway status: {response.status}", file=sys.stderr)
                return 1
    except urllib.error.HTTPError as error:
        detail = ""
        try:
            response_body = error.read().decode("utf-8")
            payload = json.loads(response_body)
            if isinstance(payload, dict) and isinstance(payload.get("detail"), str):
                detail = f" ({payload['detail']})"
        except (OSError, UnicodeDecodeError, json.JSONDecodeError):
            pass
        print(
            f"Gateway rejected the verified identity: HTTP {error.code}{detail}",
            file=sys.stderr,
        )
        return 1
    except urllib.error.URLError as error:
        print(f"Gateway request failed: {error.reason}", file=sys.stderr)
        return 1

    try:
        workspaces = json.loads(payload)
    except json.JSONDecodeError:
        print("Gateway returned a non-JSON response.", file=sys.stderr)
        return 1
    if not isinstance(workspaces, list):
        print("Gateway returned an unexpected workspace response.", file=sys.stderr)
        return 1
    print(f"Legacy owner JIT provisioning succeeded; visible workspaces: {len(workspaces)}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
