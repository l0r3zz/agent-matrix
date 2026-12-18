# Upgrade plan: Agent-Matrix v0.94 to v0.95

**Date**: 2026-12-13
**Branch**: `release/v0.95` (from `origin/main` at `4cc3fbe`, the v0.94 release commit)
**Gateway image**: `ghcr.io/l0r3zz/matrix-mcp-server-r2:0.4.1`
**Gateway binary sha256**: `0fe87725384da269dcab49793162bc94e7d440b043dd94ff53c9d2e9389af49a`
**Gateway binary sha256**: `fc315689ce2c6d705cd133459deda5256802b716ee48285536f7c4910aea3697`
**`/health` and `--version`**: report `0.4.1`. `0.4.1` is a three-part release, not a four-part patch: `Cargo.toml` moves to `0.4.1` and `:latest` moves to this build. The `:0.4.0` tag does not move.

v0.95 keeps the v0.94 Matrix client model. That client is still `run_mcp` (`matrix-mcp-server-r2`) with `BOT_ENABLED=true`. `run_bot` stays installed and stays stopped. The gateway binary moves to the `0.4.1` image, which carries three changes from the sibling repo:

- **Claim the event after the reply** (matrix-mcp-server-r2 PR #3). A timed-out or unsent Agent Zero turn is no longer stored in `processed_event_ids.json`, so it is not a permanent duplicate. The Agent Zero HTTP client timeout rises from 300s to 900s; the observed dropped turn was 403s.
- **Answer one encrypted message once** (matrix-mcp-server-r2 PR #4). An encrypted room can deliver the same text as `m.room.encrypted` and as the decrypted `m.room.message`, with different event ids. The dispatcher now claims one logical message under every id it can appear as, and the plaintext handler is skipped in encrypted rooms.

v0.95 also makes gateway logging durable. `run_mcp` logs to `/a0/usr/workdir/matrix-mcp-server/logs/run_mcp.log` and `run_mcp.err.log` (10MB, 5 backups) instead of `/dev/stdout`. `startup-services.sh` enforces that at boot with `enforce-run-mcp-logging.py`, a no-op when the block already points at the file logs. `run_bot` logging is unchanged. A container recreate no longer comes back blind.

This document is the plan. There is no new upgrade script in v0.95; the deploy script is the binary path for an existing agent. Upgrade one agent, read `/health` and the log file, then do the next.

## What the install path uses

Both copies of `deploy-mms-r2-to-agent.sh` default to image tag `0.4.1`:

- `multi-instance-deploy/templates/scripts/deploy-mms-r2-to-agent.sh`
- `multi-instance-deploy/scripts/deploy-mms-r2-to-agent.sh`

The script pulls that image, extracts the binary, stops `run_mcp`, copies the binary, and starts `run_mcp` only. It does not start `run_bot` and it does not restart the agent container. It does not back up the old binary; back it up first for rollback.

New agents provision with the same tag. `am-ctl create` and `create-instance.sh` pass `DEFAULT_TAG` from `amctl/provision.py`, which is `0.4.1`. The `--mms-tag` option overrides it.

`scripts/upgrade-v0.93-to-v0.94.sh` still installs `ghcr.io/l0r3zz/matrix-mcp-server-r2:0.4.0`. It leaves an agent alone when the installed binary matches the published 0.4.0 sha256, a 0.4.0.x sha256, or the 0.4.1 sha256. Any other binary that reports version 0.4.0 is replaced with the 0.4.0 image.

The logging enforcer reaches an existing agent through provision, reconcile, or a manual copy of the two files:

- `startup-services.sh` to `/a0/usr/workdir/startup-services.sh`
- `enforce-run-mcp-logging.py` to `/a0/usr/workdir/enforce-run-mcp-logging.py`

Both ship in the `am-release-v0.95.tar.gz` bundle and in the template tree.

## Rules

- Do not run `switch-mcp-server.sh rust` or `rust-restart`. A second opener of the crypto store fails with `KeyStoreUnavailableError`.
- Do not `docker restart` the agent container.
- Do not start `run_bot`.
- Do not change `CRYPTO_STORE_PATH`, the recovery key, or the Matrix access token.
- Back up the gateway binary before the swap. The deploy script does not keep one.
- Do not set `MODEL_ACCEPTS_IMAGES` as part of this upgrade.

## Upgrade one agent

Run on the Docker host. There is no default of every agent.

```bash
# Back up the running binary first (deploy does not)
docker exec agent0-5 cp /a0/usr/workdir/matrix-mcp-server/matrix-mcp-server-r2 \
  /a0/usr/workdir/matrix-mcp-server/matrix-mcp-server-r2.bak-v095

multi-instance-deploy/scripts/deploy-mms-r2-to-agent.sh 5
```

For each instance the script:

1. Pulls `ghcr.io/l0r3zz/matrix-mcp-server-r2:0.4.1` and extracts the binary.
2. Requires `run_mcp` to stop cleanly. It does not start `run_bot`.
3. Copies the binary and starts `run_mcp` only.

Then verify:

```bash
docker exec agent0-5 curl -fsS http://127.0.0.1:3000/health
# expect: healthy, version 0.4.0, e2ee true, crossSigned true, botEnabled true

docker exec agent0-5 supervisorctl status run_bot
# expect: STOPPED (or EXITED) -- never RUNNING

docker exec agent0-5 tail -n 5 /a0/usr/workdir/matrix-mcp-server/logs/run_mcp.log
# expect: sync lines with current timestamps
```

If the agent still logs to `/dev/stdout` (pre-0.95 startup files), copy the two logging files and run the enforcer once:

```bash
docker cp multi-instance-deploy/templates/scripts/startup-services.sh agent0-5:/a0/usr/workdir/startup-services.sh
docker cp multi-instance-deploy/templates/scripts/enforce-run-mcp-logging.py agent0-5:/a0/usr/workdir/enforce-run-mcp-logging.py
docker exec agent0-5 python3 /a0/usr/workdir/enforce-run-mcp-logging.py /etc/supervisor/conf.d/supervisord.conf
# prints "updated" when the conf changed; then supervisorctl reread && supervisorctl update
```

The enforcer prints `unchanged` and does nothing when the block already points at the file logs.

## Rollback

Stop `run_mcp`, copy the `.bak-v095` binary back, and start `run_mcp`. The device id must still match. `/health` reports `0.4.1` on 0.4.1 and `0.4.0` on 0.4.0.x, so verify the sha256 of the running binary to confirm which build is live:

```bash
docker exec agent0-5 sha256sum /a0/usr/workdir/matrix-mcp-server/matrix-mcp-server-r2
```

## Out of scope

- Creating a new agent. `am-ctl create` installs `0.4.1` directly.
- Bot-managed room context capping. The gateway still reuses a room's `context_id` without limit. That is open work for a `0.4.1` behavior release.
- Resetting an oversized DM context. That is an operator decision per room.
- Upgrading Synapse, Continuwuity, Caddy, or Agent Zero.
- `MODEL_ACCEPTS_IMAGES`.
