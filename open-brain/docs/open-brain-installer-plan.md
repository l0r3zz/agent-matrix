# Open Brain on a Greenfield Agent-Matrix Host

One script prepares a host, starts Open Brain, and creates one Agent Zero so the brain can be tested. The MCP server always runs in Docker. A new database container uses the `pgvector/pgvector:pg16` image in [open-brain/docker-compose.yml](open-brain/docker-compose.yml). When the script finds a Postgres that is already running, it asks which path to use. The same choices are flags, so a second run can skip the prompt.

## Test bed: tarnover

The first run is on this machine, `tarnover`, at `172.23.0.103/16` on `enp36s0`. Docker is already installed. `macvlan-172-23` is not. `172.23.90.1`, `172.23.90.2`, and `172.23.88.254` answer, and so do `172.23.88.1` through `.6` and `172.23.89.1` through `.6`. Those are the live g2s brain, the g2s mac0 shim, and `agent0-1` through `agent0-6`.

Cursor (`~/.cursor/mcp.json`) and Devin (`~/.config/devin/mcp_config.json`) already call `http://172.23.90.2:3100/mcp`. The installer does not read or write those files. Prototypes stay under `open-brain/clients/rendered/`.

Before choosing addresses, probe the LAN:

- If `172.23.90.2` does not answer, use the empty-host layout: database `172.23.90.1`, MCP `172.23.90.2`, mac0 `172.23.88.254`, agent instance `1`.
- If `172.23.90.2` answers, this host is on the live fleet LAN. Use `172.23.91.1`, `172.23.91.2`, and mac0 `172.23.91.254`. That `/24` did not answer. The agent instance is the lowest number at or above `7` whose `172.23.88.N` and `172.23.89.N` do not answer. On tarnover today that is `7`. Add `172.23.88.N/32` and `172.23.89.N/32` on `mac0` for that instance only. Do not add `172.23.88.0/24` or `172.23.89.0/24` here. Those would steal `agent0-1` through `agent0-6` from g2s. The provisioner checks `http://172.23.89.N:8008/_matrix/client/versions` from the host. Without the `/32`, that check follows `172.23.0.0/16 dev enp36s0` and never reaches the local container. A longer timeout does not fix that.

A `/24` route on `mac0` is required so tarnover reaches its own containers. The host already has `172.23.0.0/16 dev enp36s0`. Without the more specific route, packets for `172.23.91.2` leave on the LAN toward g2s and miss the local container. Uninstall deletes that `/24` route and leaves the `/16` alone.

Write every resource this run created to `<target>/.install-manifest` (mode `0600`): network created or pre-existing, mac0, routes, iptables rules, container names, agent instance number, and whether the bundled database container was started. Uninstall reads that file.

## Installer checks, in order

Add [open-brain/install.sh](open-brain/install.sh) with `set -euo pipefail`. Source is the script directory. Default `--target` is `/opt/agent-zero/open-brain`. Copy the compose tree into the target. Leave an existing target `.env` and `pgdata` in place.

### 1. Docker

Open Brain runs in Docker. If `docker` is missing or the daemon is not running, ask once: install Docker Engine now? A no exits. Docker is required. A yes installs rootful Docker Engine from Docker's apt repository, enables `docker.service`, and continues with `sudo docker` for the rest of the run. Refuse a rootless daemon. The operations manual requires Engine 24+ in rootful mode because macvlan fails under rootless.

### 2. Existing Postgres

Probe before creating a database container:

- Host server: `pg_isready` on `127.0.0.1:5432` and on the host LAN address.
- Already-running containers whose image or name contains `postgres` or `pgvector`.

If nothing is listening, start `open-brain-db` from `pgvector/pgvector:pg16`. There is no choice to make.

If a server is listening, print what was found (host or container, address, version if `SELECT version()` works) and ask which option to use. `--postgres` accepts the same three values and skips the question:

- `reuse` -- use that server when `CREATE EXTENSION IF NOT EXISTS vector` succeeds and the MCP container can open the address. Prompt once for a connection URL if none was given. Create database `open_brain` if it is missing and apply [open-brain/init-db/01-schema.sql](open-brain/init-db/01-schema.sql) when `thoughts` is absent. Point `DATABASE_URL` at that server and skip the compose `postgres` service.
- `apt` -- use a host Postgres 14 or newer and `apt install` the matching `postgresql-NN-pgvector` package when the extension is missing. Then follow the `reuse` steps. This option is refused for a server that is already a container.
- `dedicated` -- leave the existing server alone and start `open-brain-db` from `pgvector/pgvector:pg16`.

A compose profile `bundled-db` is how the dedicated path starts the pgvector service. `reuse` and `apt` bring up only `open-brain-mcp`.

If `reuse` or `apt` was chosen and the extension still cannot be created, or the MCP container cannot reach the address, stop and print the reason. Do not silently switch to a new container. A second run does not drop databases, rotate passwords, or delete `pgdata`.

### 3. macvlan

If `docker network inspect macvlan-172-23` fails, create it the way [docs/operations-manual.md](docs/operations-manual.md) section 1.2 does: macvlan driver, subnet `172.23.0.0/16`, gateway `172.23.1.1`, parent NIC is the first global IPv4 interface. If more than one global NIC exists, print the list and ask which parent to use.

If `mac0` is missing, create the shim from section 1.2 (`172.23.88.254/32`, routes for `172.23.88.0/24` and `172.23.89.0/24`) and add `172.23.90.0/24 dev mac0`. Write or update `/etc/systemd/system/mac0-macvlan.service` so the route survives reboot, including the `172.23.90.0/24` route the current unit omits. Enable iptables forwarding for `172.23.90.0/24` the same way section 1.2 does for `.88` and `.89`.

Print the kama command the script cannot apply: `ip route add 172.23.90.0/24 via <docker-host-lan-ip>`.

### 4. Open Brain process

Create `.env` at mode `0600` only when the target has none. Generate `POSTGRES_PASSWORD` and `MCP_ACCESS_KEY`. Leave the embedding endpoint empty until step 5. Do not print secrets.

`docker compose up -d --build` for the MCP server, and for `postgres` only on the bundled-db path. The compose file's `172.23.90.1` and `172.23.90.2` are replaced with the addresses chosen above before this start. Wait for MCP health on that address, then `tools/list` with `x-brain-key`. On the bundled path also wait for `pg_isready` and `\df match_thoughts`.

### 5. One Agent Zero, then a brain test

Before creating the agent, ask which LLM `agent0-1` should use. One provider is enough. The compose file already forwards `API_KEY_OPENROUTER`, `API_KEY_OPENAI`, `API_KEY_ANTHROPIC`, `API_KEY_GOOGLE`, and `API_KEY_GROQ`. The installer writes the matching key into the environment it passes to `create-instance.sh`, and sets `A0_SET_chat_model_provider` and `A0_SET_chat_model_name` from [env.template](multi-instance-deploy/templates/env.template).

- OpenRouter, OpenAI, Anthropic, Google, or Groq: prompt for that provider's key unless the matching `API_KEY_*` is already exported. Tell the operator a blank answer stops before the agent is created.
- Local LLM: prompt for an OpenAI-compatible base URL and model name (Ollama, LM Studio, or another local server). No cloud key is required for the agent. Confirm the exact `A0_SET_` names for the base URL against the Agent Zero image while implementing.

The capture test is separate from the agent's chat model. [open-brain/server/src/openrouter.ts](open-brain/server/src/openrouter.ts) currently calls OpenRouter for both the embedding and the metadata extraction. Anthropic, Google, and Groq do not provide the 1536-dimension vectors this schema stores. Change that module so the base URL, the API key, the embedding model, and the metadata model come from the environment. The default stays `https://openrouter.ai/api/v1` with `openai/text-embedding-3-small` and `openai/gpt-4o-mini`.

Then ask for the embedding endpoint, and reuse the agent choice when it can serve both:

- OpenRouter or OpenAI: reuse that key and base URL.
- Local: reuse the local base URL when it exposes `/v1/embeddings`. Ask for the embedding model name. The vector column stays `vector(1536)`, so the local model must return 1536 dimensions or the schema change is out of scope.
- Anthropic, Google, or Groq: say that this key runs the agent and cannot embed thoughts. Ask for an OpenAI, OpenRouter, or local embeddings URL. If the operator skips it, run health and `tools/list` only, and print that `capture_thought` was not tested.

When an embedding endpoint is set, the test calls OpenRouter or that endpoint and spends whatever that endpoint charges. Say that before the first capture.

Run the provisioner for the instance number chosen above, profile `agent0` (`create-instance.sh` / `amctl.provision`). On tarnover that is `agent0-7`, at `172.23.88.7` and `172.23.89.7`. That starts the triplet, registers the Matrix user, and writes settings that include this install's brain URL, not `172.23.90.2`.

`register_in_fleet()` runs after the containers are up and inserts into `fleet_ops.agents`. A greenfield host has no `fleet_ops` database. That insert may fail. The installer reports it and still runs the brain test when `agent0-1` is running. This script does not create the `fleet_ops` schema.

The test runs from inside the new agent container. The health URL is this install's MCP address (`http://172.23.91.2:3100/health` on tarnover):

1. `curl` that health URL.
2. `tools/list`, and require `search_thoughts`, `list_thoughts`, `thought_stats`, and `capture_thought`.
3. `capture_thought` with a fixed sentence that names this install.
4. `search_thoughts` for that sentence, and require the new thought in the result.

If that instance directory already exists and the homeserver answers, skip create and run the same test. If the directory exists and the homeserver does not answer, run `create-instance.sh --plug-only` after the `/32` routes are in place. A failed search exits non-zero. When the search succeeds, print `Open Brain install succeeded`, the agent address `172.23.88.N`, and tell the operator to open the Agent Zero console in a browser at `http://127.0.0.1:50000+N/` or `http://<this-host-lan-ip>:50000+N/`. Do not create `agent0-1` on tarnover. Its addresses are the live fleet. A homeserver timeout is not a `fleet_ops` failure. Say `fleet_ops` only when the provisioner output names that database.

## First agent settings

[multi-instance-deploy/templates/settings.json.template](multi-instance-deploy/templates/settings.json.template) has an `open-brain` stdio block (`npx supergateway --streamableHttp` to `http://172.23.90.2:3100/mcp?key=...`) with a committed access key.

- Replace that key with `__MCP_ACCESS_KEY__`.
- In [provision.py](multi-instance-deploy/am-ctl/amctl/provision.py), substitute the token before `plugged_settings()` writes `usr/settings.json`. Read `MCP_ACCESS_KEY` from the environment, otherwise from `<base_dir>/open-brain/.env`. If neither exists, fail with "run open-brain/install.sh first".
- `plugged_settings()` still replaces only the `matrix` server.
- Update [test_provision.py](multi-instance-deploy/am-ctl/tests/test_provision.py) so the rendered URL contains the test key.

## Workstation prototypes

Templates in `open-brain/clients/` use `__BRAIN_URL__` and `__MCP_ACCESS_KEY__`. The installer writes substituted copies under `open-brain/clients/rendered/` (gitignored). `open-brain/clients/README.md` says where each file is pasted. These are for the operator workstation after the kama route exists.

- Agent Zero: `agent-zero.mcp.json` matches the provisioner block. `agent-zero.http.json` is the URL plus `x-brain-key` header form.
- Codex: `codex.mcp.toml` with `[mcp_servers.open-brain]` `url` and `http_headers` `x-brain-key`, plus an `npx -y mcp-remote` fallback. Confirm the header table name against the installed `codex` while implementing.
- Claude Code and Claude Desktop: `claude.mcp.json` with `"type": "http"` and an `x-brain-key` header, plus the `claude mcp add --transport http` line in the README.

## Uninstall

`open-brain/install.sh --uninstall` reads `<target>/.install-manifest` and unplugs only what that file lists.

- `docker compose stop` and `docker compose rm -f` for `open-brain-mcp`, and for `open-brain-db` when this install started that container. No `-v`. `pgdata` stays on disk.
- `docker compose down` for the agent instance this install created, without `-v`. The instance directory stays. Continuwuity data stays.
- Delete the `mac0` shim, the `172.23.91.0/24` (or whichever `/24` this run added) route, and the systemd unit only when this run created that unit. If the unit already existed, remove only the route line this run appended.
- Delete the iptables FORWARD rules this run added.
- `docker network rm macvlan-172-23` when the manifest says this install created the network. On tarnover it does not exist today, so a test install creates it and uninstall removes it. If the manifest says the network was already present, leave it and print that. That is what keeps a later run on g2s from deleting the fleet network.

Uninstall does not drop databases, does not run `DROP EXTENSION vector`, does not delete `pgdata`, does not remove PostgreSQL packages, does not uninstall Docker, and does not edit `~/.cursor/mcp.json` or `~/.config/devin/mcp_config.json`.

## Docs

- Operations manual: "Install Open Brain" points at `install.sh` as the greenfield entry. It covers Docker, Postgres, macvlan, and `agent0-1`.
- [open-brain/docs/open-brain-self-hosted-guide.md](open-brain/docs/open-brain-self-hosted-guide.md): a short "Greenfield install" section at the top. Leave the manual steps in place.
