# Agent Zero A2A card runtime

This directory builds a minimal runtime overlay on the fleet's existing
`agent0ai/agent-zero:v2.16` image. It adds the upstream-candidate
`A2A_PUBLIC_URL` behavior without replacing the rest of the framework.

Every agent card advertises:

- primary `url`: `http://agent0-N.cybertribe.com/a2a`
- additional JSON-RPC interface: FastA2A's default `http://localhost:8000`

The second URL is retained for compatibility with local/default clients; it is
not a fleet-reachable address. The A2A standard has one primary `url`, so the
localhost endpoint is represented by the standard `additionalInterfaces` field.
The token is never embedded in either URL.

## Build and verify

Run on the Docker host with the v2.16 base image already present:

```bash
cd /opt/agent-zero/multi-instance-deploy/agent-zero-a2a
./build.sh
```

The Dockerfile compiles the helper with the framework Python. The matching
framework branch contains the A2A schema and generated-card regression tests.

## Existing agents: canary first, then fleet

```bash
./upgrade-fleet-a2a.sh 6
# Verify agent0-6 card, gateway and a real A2A exchange first.
./upgrade-fleet-a2a.sh 2 3 4 5
# Upgrade the operator's current agent last if working through its WebUI.
./upgrade-fleet-a2a.sh 1
```

The script backs up each instance's Compose file, environment and settings under
`/opt/agent-zero/backups/a2a-card-<timestamp>/`. It preserves credentials,
enables A2A, sets the instance-specific public URL and recreates only the
`agent-zero` service. Homeserver, Caddy and Matrix gateway services are not
recreated. It waits for both required card URLs and checks that unauthenticated
discovery still returns 401; a failed card check restores the backed-up
configuration.

A configuration-only, no-container-restart rehearsal is available:

```bash
A2A_CONFIGURE_ONLY=1 AGENT_BASE=/path/to/rehearsal-root ./upgrade-fleet-a2a.sh 6
```

## New instances

The release templates pin this image and its build context, set
`A0_SET_a2a_server_enabled=true` and derive `A2A_PUBLIC_URL` from the instance
number. The provisioner's render tests cover these values. Until this overlay
is replaced by an upstream Agent Zero release containing the same behavior,
new agents must be created from the release's `multi-instance-deploy` tree.

When upstream ships the A2A card configuration change, replace this minimal
image with the corresponding upstream image and remove this compatibility
overlay and its pin.
