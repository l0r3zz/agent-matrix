# Monitoring

Prometheus, Grafana, Alertmanager, node_exporter, cAdvisor, postgres_exporter, and blackbox_exporter for an Agent-Matrix host.

This directory is the sanitized config. It is not a running stack. Do not copy `/opt/monitoring/.env` from an existing host into this tree.

## Turn-up

Follow [prometheus-grafana-turnup.md](../docs/prometheus-grafana-turnup.md).

That guide has the address substitutions, the Postgres role, and the failures from the g2s deploy. Read it before `docker compose up`.

## Secrets

`.env` is gitignored. `.env.example` has dummy values only.

```bash
cp .env.example .env
chmod 600 .env
```

Replace both passwords. They are different secrets. Generate each with `openssl rand -base64 24`. Do not commit `.env`.
