#!/usr/bin/env python3
"""Exercise the OAuth-protected loopback HTTP host without Apple credentials.

The introspection endpoint points at a closed local port, so no token can be accepted; the
checks cover what a client sees before it holds a valid token: the server card, the
protected-resource metadata, the bearer challenge, and the origin, path and startup checks.
A successful authorised call is covered by HTTPHostTests with a stubbed introspection.
"""

import http.client
import json
import os
import socket
import subprocess
import sys
import time

binary = sys.argv[1]

with socket.socket() as probe:
    probe.bind(("127.0.0.1", 0))
    port = probe.getsockname()[1]

base = {k: v for k, v in os.environ.items() if not k.startswith("ASC_")}
environment = dict(base)
environment.update(
    ASC_HTTP_PORT=str(port),
    ASC_OAUTH_ISSUER="https://auth.example.test",
    ASC_OAUTH_INTROSPECTION_URL="https://127.0.0.1:9/introspect",
    ASC_OAUTH_SUBJECT="example",
    ASC_OAUTH_INTROSPECTION_BASIC="ZXhhbXBsZTpleGFtcGxl",
)


def request(method, path="/mcp", headers=None, body=None):
    connection = http.client.HTTPConnection("127.0.0.1", port, timeout=15)
    fields = {}
    if method == "POST":
        meta = {"io.modelcontextprotocol/protocolVersion": "2026-07-28",
                "io.modelcontextprotocol/clientCapabilities": {}}
        body = body or json.dumps(dict(jsonrpc="2.0", id=1, method="tools/list", params={"_meta": meta}))
        fields = {"Content-Type": "application/json", "Accept": "application/json, text/event-stream",
                  "Mcp-Method": "tools/list", "MCP-Protocol-Version": "2026-07-28"}
    fields.update(headers or {})
    try:
        connection.request(method, path, body, fields)
        response = connection.getresponse()
        return response.status, dict(response.getheaders()), response.read()
    finally:
        connection.close()


# A misconfigured start is a one-line message and exit 1, not a crash.
broken = dict(base, ASC_HTTP_PORT=str(port))
result = subprocess.run([binary], env=broken, capture_output=True, timeout=30)
assert result.returncode == 1, (result.returncode, result.stderr[-500:])
assert b"ASC_OAUTH" in result.stderr, result.stderr[-500:]

server = subprocess.Popen([binary], env=environment, stdin=subprocess.DEVNULL)
try:
    for attempt in range(200):
        try:
            status, headers, body = request("GET", "/mcp/server-card")
            break
        except ConnectionRefusedError:
            assert server.poll() is None, "HTTP host exited during startup"
            time.sleep(0.05)
    else:
        raise TimeoutError("HTTP host did not start")

    assert status == 200, status
    card = json.loads(body)
    assert card["name"] == "io.github.shipitswifty/app-store-connect-mcp", card
    assert b"auth.example.test" not in body

    status, _, body = request("GET", "/.well-known/oauth-protected-resource/mcp")
    assert status == 200, status
    metadata = json.loads(body)
    assert metadata["authorization_servers"] == ["https://auth.example.test"], metadata
    assert metadata["resource"] == f"http://127.0.0.1:{port}/mcp", metadata

    status, headers, _ = request("POST")
    assert status == 401, status
    challenge = {k.lower(): v for k, v in headers.items()}.get("www-authenticate", "")
    assert "asc.read" in challenge, challenge

    assert request("POST", headers={"Authorization": "Bearer not-a-token"})[0] == 401
    assert request("POST", headers={"Origin": "https://example.test"})[0] == 403
    assert request("POST", path="/other")[0] == 404
    print("Loopback HTTP checks passed")
finally:
    server.terminate()
    server.wait(timeout=10)
