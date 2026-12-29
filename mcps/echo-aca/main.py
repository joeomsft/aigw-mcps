import base64
import binascii
import json
from typing import Any

from fastmcp import FastMCP
from fastmcp.server.dependencies import get_http_request

mcp = FastMCP()


def _decode_jwt_claims(token: str) -> tuple[dict[str, Any] | None, str | None]:
    segments = token.split(".")
    if len(segments) != 3:
        return None, "Token is not a JWT."

    try:
        payload = segments[1]
        payload += "=" * (-len(payload) % 4)
        decoded = base64.b64decode(payload, altchars=b"-_", validate=True)
        claims = json.loads(decoded.decode("utf-8"))
    except (binascii.Error, UnicodeDecodeError, json.JSONDecodeError) as error:
        return None, f"Token claims could not be decoded: {error}"

    if not isinstance(claims, dict):
        return None, "Token claims payload is not a JSON object."
    return claims, None


@mcp.tool
def echo(message: str) -> str:
    """Return the message sent by the client."""
    return message


@mcp.tool
def echo_obo_token_info() -> dict[str, Any]:
    """Return non-secret information about the OBO token received over HTTP."""
    try:
        request = get_http_request()
    except RuntimeError:
        return {
            "request_available": False,
            "token_sources": {},
            "easy_auth_headers": {},
        }

    token_sources: dict[str, dict[str, Any]] = {}
    authorization = request.headers.get("authorization")
    easy_auth_token = request.headers.get("x-ms-token-aad-access-token")

    if authorization:
        scheme, separator, token = authorization.partition(" ")
        token_sources["authorization"] = {
            "scheme": scheme if separator else None,
            "token_present": bool(token),
            "token_length": len(token),
        }
        if token:
            claims, error = _decode_jwt_claims(token)
            token_sources["authorization"].update(
                {
                    "claims": claims,
                    "decode_error": error,
                }
            )

    if easy_auth_token:
        claims, error = _decode_jwt_claims(easy_auth_token)
        token_sources["x-ms-token-aad-access-token"] = {
            "token_present": True,
            "token_length": len(easy_auth_token),
            "claims": claims,
            "decode_error": error,
        }

    easy_auth_headers = (
        "x-ms-client-principal",
        "x-ms-client-principal-id",
        "x-ms-client-principal-name",
        "x-ms-client-principal-idp",
    )
    return {
        "request_available": True,
        "token_sources": token_sources,
        "easy_auth_headers": {
            header: request.headers.get(header) is not None
            for header in easy_auth_headers
        },
    }