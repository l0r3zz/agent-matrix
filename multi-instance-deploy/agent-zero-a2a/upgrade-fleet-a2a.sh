#!/usr/bin/env bash
# Canary-first A2A card/config rollout for existing Agent Matrix instances.
# Run on g2s as a user allowed to run Docker. No credentials are printed.
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
IMAGE="${A2A_IMAGE:-agent-matrix/agent-zero:v2.16-a2a-card.1}"
BASE="${AGENT_BASE:-/opt/agent-zero}"
BACKUP_ROOT="${BACKUP_ROOT:-${BASE}/backups/a2a-card-$(date -u +%Y%m%dT%H%M%SZ)}"

usage() {
    echo "Usage: $0 <instance-number> [instance-number ...]" >&2
    echo "Build first: ${HERE}/build.sh" >&2
    exit 2
}

[[ $# -gt 0 ]] || usage
for n in "$@"; do
    [[ "$n" =~ ^[1-9][0-9]*$ ]] || usage
    [[ -d "${BASE}/agent0-${n}" ]] || { echo "Missing ${BASE}/agent0-${n}" >&2; exit 1; }
done
docker image inspect "${IMAGE}" >/dev/null

configure_python='''
import json, os, pathlib, re, sys
n, image = sys.argv[1], sys.argv[2]
root = pathlib.Path(sys.argv[3])
public = f"http://agent0-{n}.cybertribe.com/a2a"
compose_path = root / "docker-compose.yml"
text = compose_path.read_text()
text, count = re.subn(
    r"(?m)^(\s+image:\s*)(?:agent0ai/agent-zero|agent-matrix/agent-zero)(?::[^\s#]+)?",
    lambda match: match.group(1) + image,
    text,
    count=1,
)
if count != 1:
    raise SystemExit("Could not identify the agent-zero image line")
lines = text.splitlines()
lines = [line for line in lines if "A0_SET_a2a_server_enabled=" not in line and "A2A_PUBLIC_URL=" not in line]
# A previous legacy insertion may have contained only our two A2A keys.
# Remove its now-empty header, while retaining mappings with any other values.
if any("A2A_PUBLIC_URL=" in line for line in text.splitlines()):
    deduplicated = []
    for index, line in enumerate(lines):
        if line.strip() == "environment:":
            next_line = next((candidate for candidate in lines[index + 1:] if candidate.strip()), "")
            indent = len(line) - len(line.lstrip())
            next_indent = len(next_line) - len(next_line.lstrip()) if next_line else -1
            if next_indent <= indent:
                continue
        deduplicated.append(line)
    lines = deduplicated
service = None
inserted = False
for index, line in enumerate(lines):
    if line.startswith("  ") and not line.startswith("   ") and line.rstrip().endswith(":"):
        service = line.strip()[:-1]
    if line.strip() == "environment:":
        indent = line[:len(line) - len(line.lstrip())]
        lines[index + 1:index + 1] = [
            indent + "  - A0_SET_a2a_server_enabled=${A0_SET_a2a_server_enabled:-true}",
            indent + f"  - A2A_PUBLIC_URL=${{A2A_PUBLIC_URL:-{public}}}",
        ]
        inserted = True
        break
    if "- MATRIX_HOMESERVER_URL=" in line:
        indent = line[:len(line) - len(line.lstrip())]
        lines[index + 1:index + 1] = [
            indent + "- A0_SET_a2a_server_enabled=${A0_SET_a2a_server_enabled:-true}",
            indent + f"- A2A_PUBLIC_URL=${{A2A_PUBLIC_URL:-{public}}}",
        ]
        inserted = True
        break
    if line.strip().startswith("env_file:"):
        indent = line[:len(line) - len(line.lstrip())]
        lines[index + 1:index + 1] = [
            indent + "environment:",
            indent + "  - A0_SET_a2a_server_enabled=${A0_SET_a2a_server_enabled:-true}",
            indent + f"  - A2A_PUBLIC_URL=${{A2A_PUBLIC_URL:-{public}}}",
        ]
        inserted = True
        break
if not inserted:
    raise SystemExit("Could not identify the agent-zero environment block")
if service is None:
    raise SystemExit("Could not identify the agent-zero service name")
(root / ".a2a-service-name").write_text(service + "\n")
compose_path.write_text("\n".join(lines) + "\n")

env_rel = ".env" if (root / ".env").is_file() else "usr/.env"
env_path = root / env_rel
if not env_path.is_file():
    raise SystemExit("Could not locate the instance environment file")
values = {"A0_SET_a2a_server_enabled": "true", "A2A_PUBLIC_URL": public}
lines = env_path.read_text().splitlines()
for key, value in values.items():
    prefix = key + "="
    replaced = False
    for index, line in enumerate(lines):
        if line.startswith(prefix):
            lines[index] = prefix + value
            replaced = True
    if not replaced:
        lines.append(prefix + value)
env_path.write_text("\n".join(lines) + "\n")

settings_path = root / "usr" / "settings.json"
if settings_path.is_file():
    settings = json.loads(settings_path.read_text())
    settings["a2a_server_enabled"] = True
    settings_path.write_text(json.dumps(settings, indent=4) + "\n")
print("configuration=prepared public_url=" + public)
'''

verify_python='''
import json, sys
body = json.load(sys.stdin)
n = sys.argv[1]
expected = f"http://agent0-{n}.cybertribe.com/a2a"
interfaces = body.get("additionalInterfaces", [])
assert body.get("url") == expected, (body.get("url"), expected)
assert any(item.get("transport") == "JSONRPC" and item.get("url") == "http://localhost:8000" for item in interfaces), interfaces
assert body.get("capabilities", {}).get("streaming") is True
print("card=valid public_url=" + expected + " legacy_url=http://localhost:8000")
'''

for n in "$@"; do
    name="agent0-${n}"
    instance="${BASE}/${name}"
    backup="${BACKUP_ROOT}/${name}"
    mkdir -p "$backup"
    env_rel=".env"
    [[ -f "${instance}/.env" ]] || env_rel="usr/.env"
    for required in docker-compose.yml "$env_rel" usr/settings.json; do
        [[ -f "${instance}/${required}" ]] || { echo "${name}: required configuration missing: ${required}" >&2; exit 1; }
    done
    cp -a "${instance}/docker-compose.yml" "${instance}/${env_rel}" "${instance}/usr/settings.json" "$backup/"
    echo "=== ${name}: backup=${backup} ==="
    python3 -c "$configure_python" "$n" "$IMAGE" "$instance"
    if [[ "${A2A_CONFIGURE_ONLY:-0}" == 1 ]]; then
        echo "${name}: configuration-only test complete; container unchanged"
        continue
    fi
    service_name="$(cat "${instance}/.a2a-service-name")"
    [[ -n "$service_name" ]] || { echo "${name}: empty service name" >&2; exit 1; }
    (
        cd "$instance"
        docker compose up -d --no-deps --force-recreate "$service_name"
    )

    ready=false
    for _attempt in $(seq 1 60); do
        token="$(docker exec -w /a0 "$name" /opt/venv-a0/bin/python -c 'from helpers import settings; print(settings.get_settings()["mcp_server_token"])' 2>/dev/null || true)"
        if [[ -n "$token" ]]; then
            if curl -fsS --max-time 8 -H "Authorization: Bearer ${token}" \
                "http://172.23.88.${n}/a2a/.well-known/agent.json" \
                | python3 -c "$verify_python" "$n" >/tmp/a2a-card-check-${n}.out 2>/dev/null; then
                ready=true
                break
            fi
        fi
        sleep 3
    done
    if [[ "$ready" != true ]]; then
        echo "${name}: health check failed; restoring backed-up configuration" >&2
        cp -a "${backup}/docker-compose.yml" "${instance}/docker-compose.yml"
        cp -a "${backup}/$(basename "$env_rel")" "${instance}/${env_rel}"
        cp -a "${backup}/settings.json" "${instance}/usr/settings.json"
        rm -f "${instance}/.a2a-service-name"
        (
            cd "$instance"
            docker compose up -d --no-deps --force-recreate "$service_name"
        ) || true
        exit 1
    fi
    cat /tmp/a2a-card-check-${n}.out
    rm -f /tmp/a2a-card-check-${n}.out
    rm -f "${instance}/.a2a-service-name"
    unauthenticated="$(curl -sS --max-time 8 -o /dev/null -w '%{http_code}' "http://172.23.88.${n}/a2a/.well-known/agent.json")"
    [[ "$unauthenticated" == 401 ]] || { echo "${name}: unauthenticated A2A returned ${unauthenticated}, expected 401" >&2; exit 1; }
    echo "${name}: authenticated_card=200 unauthenticated_card=401 image=${IMAGE}"
done

echo "A2A rollout complete for: $*. Backups: ${BACKUP_ROOT}"
