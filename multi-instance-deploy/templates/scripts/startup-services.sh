#!/usr/bin/env bash
# =============================================================================
# startup-services.sh — Golden Template (v3.20 — Phase 8 Inside-Container Hardening)
# =============================================================================
# Persistent auto-start script for Matrix services on Agent Zero containers.
# Launched via docker-compose command: runs in background alongside supervisord.
# Lives on bind mount: /a0/usr/workdir/startup-services.sh
#
# Boot sequence:
#   Phase 0.1: Restore SSH keys from skill backup (~/.ssh is ephemeral)
#   Phase 0.5: Apply Time Travel plugin patches
#   Phase 5: Ensure supervisord-managed MCP + bot (with preflight gate)
#   Phase 5.5: Launch Watchdog v3.0 (platform-integrated health reporter)
#   Phase 6: Start wiki HTTP server (port 8080)
# =============================================================================

set -euo pipefail

LOG="/a0/usr/workdir/startup-services.log"
log() { echo "$(date '+%F %T') $*" >> "$LOG"; }

log "========== startup-services.sh v3.20 starting =========="

# -------------------------------------------------------
# PHASE 0.1: Restore SSH keys from skill backup (~/.ssh is ephemeral)
# -------------------------------------------------------
SSH_KEY_BACKUP="/a0/usr/skills/ssh2g2s/keys/id_ed25519"
if [ -f "$SSH_KEY_BACKUP" ] && [ ! -f "$HOME/.ssh/id_ed25519" ]; then
    mkdir -p "$HOME/.ssh"
    chmod 700 "$HOME/.ssh"
    cp "$SSH_KEY_BACKUP" "$HOME/.ssh/id_ed25519"
    cp "${SSH_KEY_BACKUP}.pub" "$HOME/.ssh/id_ed25519.pub" 2>/dev/null || true
    chmod 600 "$HOME/.ssh/id_ed25519"
    chmod 644 "$HOME/.ssh/id_ed25519.pub" 2>/dev/null || true
    log "Phase 0.1: SSH key restored from skill backup"
else
    log "Phase 0.1: SSH key already present (or backup missing), skipping"
fi

# -------------------------------------------------------
# PHASE 0.5: Apply Time Travel plugin patches
# -------------------------------------------------------
TT_PLUGIN="/a0/plugins/_time_travel/helpers/time_travel.py"
if [ -f "$TT_PLUGIN" ]; then
    sed -i 's/GIT_TIMEOUT_SECONDS = 20/GIT_TIMEOUT_SECONDS = 60/' "$TT_PLUGIN" 2>/dev/null || true
    grep -q '"target"' "$TT_PLUGIN" 2>/dev/null || sed -i 's/".parcel-cache",/".parcel-cache",\n    "target",/' "$TT_PLUGIN" 2>/dev/null || true
    log "Phase 0.5: Time Travel plugin patched (timeout=60, target excluded)"
else
    log "Phase 0.5: WARNING — Time Travel plugin not found at $TT_PLUGIN"
fi

# -------------------------------------------------------
# PHASE 5: Ensure supervisord-managed MCP + bot services.
# Only write wrapper scripts if missing so deployed Phase 3/8
# wrappers are never overwritten on container restart.
# -------------------------------------------------------
MCP_WRAPPER="/a0/usr/workdir/matrix-mcp-server/run-mcp-wrapper.sh"
if [ -d /a0/usr/workdir/matrix-mcp-server ] && [ ! -f "$MCP_WRAPPER" ]; then
    cat > "$MCP_WRAPPER" << 'MCPW'
#!/bin/bash
cd /a0/usr/workdir/matrix-mcp-server
source .env
exec ./matrix-mcp-server-r2
MCPW
    chmod +x "$MCP_WRAPPER"
    log "Phase 5: Default MCP wrapper script installed"
fi

BOT_WRAPPER="/a0/usr/workdir/matrix-bot/run-bot-wrapper.sh"
if [ -d /a0/usr/workdir/matrix-bot ] && [ ! -f "$BOT_WRAPPER" ]; then
    cat > "$BOT_WRAPPER" << 'BOTW'
#!/usr/bin/env bash
set -euo pipefail

cd /a0/usr/workdir/matrix-bot

if [[ -x /a0/usr/workdir/derive-a0-token.sh ]]; then
    FP="$(/a0/usr/workdir/derive-a0-token.sh --output /a0/usr/workdir/matrix-bot/.a0-api-key)"
    echo "[run-bot-wrapper] Derived canonical A0 credential (fingerprint=${FP})"
elif [[ ! -s /a0/usr/workdir/matrix-bot/.a0-api-key ]]; then
    echo "[run-bot-wrapper] ERROR: derive-a0-token.sh missing and no .a0-api-key present; failing closed" >&2
    exit 1
fi

if [[ -x /a0/usr/workdir/preflight-check.sh ]]; then
    if [[ "${SKIP_PREFLIGHT:-0}" == "1" ]]; then
        /a0/usr/workdir/preflight-check.sh --skip-preflight
    else
        /a0/usr/workdir/preflight-check.sh
    fi
fi

set -a
source .env
set +a
unset A0_API_KEY

exec ./matrix-bot-rust
BOTW
    chmod +x "$BOT_WRAPPER"
    log "Phase 5: Default Phase 8 bot wrapper script installed"
fi

# Append supervisord config for MCP and bot (if not already present)
SUPERVISORD_CONF="/etc/supervisor/conf.d/supervisord.conf"
if [ -f "$SUPERVISORD_CONF" ] && ! grep -q "\[program:run_mcp\]" "$SUPERVISORD_CONF"; then
    cat >> "$SUPERVISORD_CONF" << 'SUPEREOF'

# Matrix MCP server — managed by supervisord
[program:run_mcp]
command=/a0/usr/workdir/matrix-mcp-server/run-mcp-wrapper.sh
environment=
user=root
stopwaitsecs=10
stdout_logfile=/a0/usr/workdir/matrix-mcp-server/logs/run_mcp.log
stdout_logfile_maxbytes=10MB
stdout_logfile_backups=5
stderr_logfile=/a0/usr/workdir/matrix-mcp-server/logs/run_mcp.err.log
stderr_logfile_maxbytes=10MB
stderr_logfile_backups=5
autorestart=true
startretries=10
exitcodes=0,2,241

# Matrix bot stays installed. v0.93 does not start it.
[program:run_bot]
command=/a0/usr/workdir/matrix-bot/run-bot-wrapper.sh
environment=
user=root
stopwaitsecs=10
stdout_logfile=/dev/stdout
stdout_logfile_maxbytes=0
stderr_logfile=/dev/stderr
stderr_logfile_maxbytes=0
autostart=false
autorestart=false
startretries=10
exitcodes=0,2,241
SUPEREOF
    log "Phase 5: Supervisord config updated for run_mcp; run_bot stays stopped"
    supervisorctl reread 2>/dev/null || true
    supervisorctl update 2>/dev/null || true
else
    log "Phase 5: Supervisord config already has run_mcp"
fi

# File logs for run_mcp. External Python, not a heredoc: a previous inline
# block lost its backslash-n literals and would have aborted boot under set -e.
# No-op when the block already points at the file logs. Do not start run_bot.
RUN_MCP_LOG_ENFORCER="/a0/usr/workdir/enforce-run-mcp-logging.py"
if [ -f "$SUPERVISORD_CONF" ] && [ -f "$RUN_MCP_LOG_ENFORCER" ]; then
    RUN_MCP_LOG_STATUS="$(python3 "$RUN_MCP_LOG_ENFORCER" "$SUPERVISORD_CONF")"
    log "Phase 5: run_mcp logging enforcer: $RUN_MCP_LOG_STATUS"
    if [ "$RUN_MCP_LOG_STATUS" = "updated" ]; then
        supervisorctl reread 2>/dev/null || true
        supervisorctl update 2>/dev/null || true
    fi
else
    log "Phase 5: WARNING — run_mcp logging enforcer or supervisord conf missing"
fi

# Correct an existing run_bot block. A container restart must not start it.
if [ -f "$SUPERVISORD_CONF" ] && grep -q '\[program:run_bot\]' "$SUPERVISORD_CONF"; then
    python3 - "$SUPERVISORD_CONF" << 'PY'
import sys
from pathlib import Path

path = Path(sys.argv[1])
lines = path.read_text().splitlines(keepends=True)
out = []
in_bot = False
seen_auto = False
seen_restart = False

def close_bot():
    if not seen_auto:
        out.append("autostart=false\n")
    if not seen_restart:
        out.append("autorestart=false\n")

for line in lines:
    if line.startswith("["):
        if in_bot:
            close_bot()
        in_bot = line.strip() == "[program:run_bot]"
        seen_auto = False
        seen_restart = False
        out.append(line if line.endswith("\n") else line + "\n")
        continue
    if in_bot and line.startswith("autostart="):
        out.append("autostart=false\n")
        seen_auto = True
        continue
    if in_bot and line.startswith("autorestart="):
        out.append("autorestart=false\n")
        seen_restart = True
        continue
    out.append(line if line.endswith("\n") else line + "\n")
if in_bot:
    close_bot()
path.write_text("".join(out))
PY
    supervisorctl reread 2>/dev/null || true
    supervisorctl update 2>/dev/null || true
    supervisorctl stop run_bot 2>/dev/null || true
    log "Phase 5: run_bot autostart disabled"
fi

rm -f /a0/usr/workdir/matrix-mcp-server/mcp.pid 2>/dev/null || true
rm -f /a0/usr/workdir/matrix-bot/bot.pid 2>/dev/null || true
rm -f /a0/usr/workdir/watchdog.lock 2>/dev/null || true

# -------------------------------------------------------
# PHASE 5.5: Launch Watchdog v3.0 (Platform Health Reporter)
# -------------------------------------------------------
if [ -x /a0/usr/workdir/watchdog.sh ]; then
    if ! pgrep -f "/a0/usr/workdir/watchdog.sh" > /dev/null 2>&1; then
        nohup /a0/usr/workdir/watchdog.sh >> "$LOG" 2>&1 &
        log "Phase 5.5: Watchdog v3.0 launched (pid $!)"
    else
        log "Phase 5.5: Watchdog v3.0 already running"
    fi
fi

log "Phase 5: MCP + bot services under supervisord management"

# -------------------------------------------------------
# PHASE 6: Start the wiki HTTP server (port 8080)
# -------------------------------------------------------
if [ -d /a0/usr/workdir/galadriel-workspace/wiki-site ]; then
    if ! pgrep -f "http.server 8080" > /dev/null 2>&1; then
        nohup python3 -m http.server 8080 --directory /a0/usr/workdir/galadriel-workspace/wiki-site >> "$LOG" 2>&1 &
        log "Phase 6: Wiki server launched (pid $!)"
    else
        log "Phase 6: Wiki server already running"
    fi
else
    log "Phase 6: WARNING — wiki-site directory not found"
fi

log "========== startup-services.sh complete =========="
