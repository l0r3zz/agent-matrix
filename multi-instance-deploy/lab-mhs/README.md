# `lab-mhs.cybertribe.com` — Break-Glass Local Matrix Homeserver & Cinny Web Client

This directory contains the Docker Compose stack and Caddy/Cinny configuration deployed at `/fabric/agent-zero/lab-mhs/` on `g2s` (`172.23.101.1` on `macvlan-172-23`).

## Purpose
Provides a 100% LAN-local, WAN-independent Matrix homeserver (`continuwuity`) and self-hosted web client (`cinny`) so human operators (`@l0r3zz:lab-mhs.cybertribe.com`) can communicate with `agent0-1..N` even if the external internet or `matrix.v-site.net` is unreachable.

## Components
- **`lab-mhs-continuwuity`** (`ghcr.io/continuwuity/continuwuity:latest`): Matrix homeserver for `lab-mhs.cybertribe.com` with CyberTribe CA trust (`mhs/ca-bundle.crt`) and `172.16.0.0/12` LAN federation enabled.
- **`lab-mhs-cinny`** (`ghcr.io/cinnyapp/cinny:latest`): Self-hosted Cinny web client pre-configured (`mhs/cinny-config.json`) with `lab-mhs.cybertribe.com` as default homeserver.
- **`lab-mhs`** (`caddy:2-alpine` at `172.23.101.1`): Reverse proxy serving:
  - `https://lab-mhs.cybertribe.com/` → Self-hosted Cinny web client (`lab-mhs-cinny:80`)
  - `https://lab-mhs.cybertribe.com/_matrix/*` & `:8008` → Matrix Client-Server API (`lab-mhs-continuwuity:6167`)
  - `https://lab-mhs.cybertribe.com/.well-known/matrix/*` → Matrix discovery endpoints
  - `https://lab-mhs.cybertribe.com:8448` → Matrix Server-Server Federation API (`lab-mhs-continuwuity:6167`)
