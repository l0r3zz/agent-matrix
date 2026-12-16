#!/usr/bin/env python3
"""Hot-reload Agent Zero's in-memory MCPConfig after run_mcp upgrade/restart.

Runs inside an agent0-N container (via /opt/venv-a0/bin/python or python3).
Logs into local WebUI (http://127.0.0.1:80/login) if AUTH_LOGIN is set,
obtains a CSRF token, calls /api/mcp_servers_apply with the current
settings.json mcp_servers payload, and verifies /api/mcp_servers_status.
"""
import http.cookiejar
import json
import os
import sys
import time
import urllib.parse
import urllib.request
from pathlib import Path


def load_env() -> dict[str, str]:
    env_vars = dict(os.environ)
    for env_path in (Path("/a0/usr/.env"), Path("/a0/.env")):
        if env_path.is_file():
            for line in env_path.read_text().splitlines():
                line = line.strip()
                if line and not line.startswith("#") and "=" in line:
                    k, _, v = line.partition("=")
                    env_vars.setdefault(k.strip(), v.strip().strip('"').strip("'"))
    return env_vars


def wait_for_mcp_health(timeout_sec: int = 20) -> None:
    deadline = time.time() + timeout_sec
    while time.time() < deadline:
        try:
            with urllib.request.urlopen("http://127.0.0.1:3000/health", timeout=2) as r:
                data = json.loads(r.read().decode())
                if data.get("status") == "healthy":
                    return
        except Exception:
            pass
        time.sleep(0.5)


def main() -> int:
    wait_for_mcp_health()
    settings_path = Path("/a0/usr/settings.json")
    if not settings_path.is_file():
        print("[reload-a0-mcp] /a0/usr/settings.json not found", file=sys.stderr)
        return 1

    settings = json.loads(settings_path.read_text())
    mcp_servers = settings.get("mcp_servers", "")
    if not mcp_servers:
        print("[reload-a0-mcp] settings.json has empty mcp_servers", file=sys.stderr)
        return 1

    env_vars = load_env()
    user = env_vars.get("AUTH_LOGIN", "")
    pw = env_vars.get("AUTH_PASSWORD", "")

    cj = http.cookiejar.CookieJar()
    opener = urllib.request.build_opener(urllib.request.HTTPCookieProcessor(cj))

    if user:
        form = urllib.parse.urlencode({"username": user, "password": pw}).encode()
        req_login = urllib.request.Request("http://127.0.0.1:80/login", data=form, method="POST")
        opener.open(req_login, timeout=10)

    req_csrf = urllib.request.Request(
        "http://127.0.0.1:80/api/csrf_token",
        headers={"Origin": "http://127.0.0.1"},
    )
    with opener.open(req_csrf, timeout=10) as resp:
        csrf_data = json.loads(resp.read().decode())
    token = csrf_data.get("token", "")
    if not token:
        print(f"[reload-a0-mcp] Failed to acquire CSRF token: {csrf_data}", file=sys.stderr)
        return 1

    body = json.dumps({"mcp_servers": mcp_servers}).encode()
    req_apply = urllib.request.Request(
        "http://127.0.0.1:80/api/mcp_servers_apply",
        data=body,
        headers={
            "Content-Type": "application/json",
            "X-CSRF-Token": token,
            "Origin": "http://127.0.0.1",
        },
        method="POST",
    )
    with opener.open(req_apply, timeout=30) as resp:
        apply_res = json.loads(resp.read().decode())
    if not apply_res.get("success"):
        print(f"[reload-a0-mcp] /api/mcp_servers_apply failed: {apply_res}", file=sys.stderr)
        return 1

    for _ in range(10):
        req_status = urllib.request.Request(
            "http://127.0.0.1:80/api/mcp_servers_status",
            data=b"{}",
            headers={
                "Content-Type": "application/json",
                "X-CSRF-Token": token,
                "Origin": "http://127.0.0.1",
            },
            method="POST",
        )
        with opener.open(req_status, timeout=10) as resp:
            st = json.loads(resp.read().decode())
        servers = {s["name"]: s for s in st.get("status", [])}
        matrix_st = servers.get("matrix", {})
        if matrix_st.get("connected") and matrix_st.get("tool_count", 0) > 0:
            print(
                f"[reload-a0-mcp] MCPConfig reloaded: matrix connected={matrix_st['connected']} "
                f"tool_count={matrix_st['tool_count']}"
            )
            return 0
        time.sleep(0.5)

    print("[reload-a0-mcp] MCPConfig apply succeeded (status still settling)")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
