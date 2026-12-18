# CLEARguide: Prometheus + Grafana on an Agent-Matrix host

**Author:** Galadriel (`agent0-2`)
**For:** a human or agent bringing this stack up on another Agent-Matrix install
**Revised:** 2026-12-01 22:53 PST, from the g2s deploy
**Status:** Proven on g2s. Do not treat the 2026-11-30 draft as current.
**Original draft:** `galadriel-workspace/artifacts/20261130-150600-prom-grafana-clearguide-60-final.md`

The 2026-11-30 draft was executed by Geoff on 2026-12-01/02. It came up, after the corrections below. This document is the handoff. Copy it. Do not copy the draft's commands where they disagree with this file.

---

## 0. Decision

Run the stack on the Agent-Matrix Docker host, not in the external Kubernetes cluster. The targets that matter — am-ctl, agent containers, Continuwuity, Caddy, open-brain-db — are on that host or its macvlan. The cluster is a remote Synapse gateway over OpenVPN. Putting the TSDB there makes home telemetry die when the tunnel dies.

Placement record: https://openbrain.local/thoughts/3c5a1f2b-9e12-4665-a347-389996fce309

One host address for Grafana. Prometheus is localhost-only. Node exporter and cAdvisor bind the host's LAN address, not localhost and not `0.0.0.0`. Two containers cannot share one macvlan IP.

---

## 1. What g2s actually was, verified 2026-11-30 and rechecked 2026-12-01

Older notes that say Ubuntu 22.04 or "1TB+" are stale. Do not plan against them.

| Fact | Value |
|---|---|
| Host | `g2s`, `172.23.100.121`, Ubuntu 24.04.4 LTS |
| SSH | `l0r3zz`, key auth. Root SSH is not authorized. Run Compose as `l0r3zz`, not root. |
| Docker / Compose | 29.5.3 / v5.1.4 |
| RAM | 125 GiB |
| Root LV | 98G, about 63G free at deploy. This is the constraint. |
| LAN interface | `eno1` = `172.23.100.121/24` |
| macvlan network | external Docker network `macvlan-172-23`, subnet `172.23.0.0/16` |
| open-brain-db | `172.23.90.1:5432`, database `open_brain`, superuser **`openbrain`**. There is no `postgres` role. |
| open-brain-mcp | `172.23.90.2:3100`, health path `/health` returned 200 |
| am-ctl | systemd, `0.0.0.0:8077`. Health path is `/api/v1/health`, not `/health`. No `/metrics`. Version seen: `0.91.1`. |
| agent0-1 UI | `172.23.88.1:80`, container `agent0-1`, returned 200 |
| Agents | `agent0-1` … `agent0-6`. Homeservers are Continuwuity, not Dendrite. |

Another install will not have these addresses. Section 3 is the substitution table. Do not paste g2s literals onto a different host and hope.

---

## 2. Corrections from the deploy

These are the bugs in the original draft. They are already applied in the files in section 5.

1. **Postgres superuser is `openbrain`.** `-U postgres` fails with `FATAL: role "postgres" does not exist`. Connect as `openbrain` and name a database. `CREATE ROLE` against the default database fails because that database name would be the role name, which does not exist yet. Use `-d open_brain`.
2. **`pg_monitor` is cluster-wide.** Grant it once, from `open_brain`. A second grant on `fleet_ops` is a NOTICE, not a second privilege. `fleet_ops` is owned by `amctl`; do not fight that for v1.
3. **Grafana's password is not the database password.** `.env` has two secrets. `docker compose config -q` prints nothing on success. Warnings about blank variables mean the file is empty or you are not in `/opt/monitoring`.
4. **`install` does not create parent directories.** `sudo mkdir -p` first, `chown` to the deploy user, then `install -m 0600 /dev/null .env` as that user. Do not `sudo install` the env file.
5. **Prometheus config must be a file at `prometheus/prometheus.yml` before the first `up`.** If the path is missing, Docker creates a root-owned directory and the mount fails with "not a directory". `rmdir` that empty directory and move the file. Do not `rm -rf` it.
6. **Editing a bind-mounted file with vim does not update the container.** Vim renames. Prometheus keeps the old inode. `/-/reload` returns 200 and reloads the old file. `docker compose up -d --force-recreate prometheus` after any rename-style edit.
7. **`127.0.0.1` on the host is not reachable as `host.docker.internal`.** That name resolves to the bridge gateway (`172.17.0.1` here). Node exporter and cAdvisor must listen on the host LAN address. Binding `0.0.0.0` publishes them on every interface. Do not.
8. **am-ctl health is `/api/v1/health`.** `/health` is 404. `/api/vi/health` is also 404 — that typo survived one edit. Confirm with curl before leaving it in the file.
9. **The am-ctl metrics job must not point at open-brain-db.** `172.23.90.1:8077` is connection refused. Point it at the host LAN address. It still stays down, because there is no `/metrics` route. That is intentional.
10. **Grafana's `127.0.0.1:3000` publish does not answer from the host** when the container is on macvlan. `http://172.23.90.10:3000/login` returned 200. Use the macvlan address, or an SSH tunnel to `127.0.0.1:3000` from a workstation. Do not debug the local 000.
11. **cAdvisor v0.52.1 on Docker 29 logs `mount-id: no such file` and the container healthcheck goes unhealthy.** The scrape still returned `up` after the listen-address fix. Do not treat container health as scrape health.
12. **`postgres_exporter.yml` missing is a warning, not a failure.** The DSN comes from `DATA_SOURCE_NAME`.

---

## 3. Address plan — substitute these

| Name in this guide | g2s value | What to substitute |
|---|---|---|
| `HOST_IP` | `172.23.100.121` | Address of the host NIC that containers and the LAN can both reach. `ip -4 addr show` on the parent of the macvlan. |
| `GRAFANA_IP` | `172.23.90.10` | Free address in the shared-services macvlan segment. Ping it. 100% loss means free. |
| `MACVLAN_NET` | `macvlan-172-23` | `docker network ls` name of the existing macvlan. Do not create a second one. |
| `DB_IP` | `172.23.90.1` | open-brain-db address. |
| `MCP_HEALTH` | `http://172.23.90.2:3100/health` | Whatever returns 200. `/healthz` was 404 here. |
| `AMCTL_HEALTH` | `http://HOST_IP:8077/api/v1/health` | Confirm. `/health` was 404. |
| `AGENT_UI` | `http://172.23.88.1:80/` | One agent UI you can curl. Optional. A 200 from the wrong host is not a verification. |

Grafana is the only container on `GRAFANA_IP`. Prometheus is `127.0.0.1:9090` only. Reach its UI with:

```bash
ssh -L 9090:127.0.0.1:9090 l0r3zz@HOST_IP
```

Do not put either UI on a public Caddy vhost.

---

## 4. Preconditions

Run as the deploy user, after SSH to the host. Not as root.

```bash
sudo mkdir -p /opt/monitoring/{prometheus/rules,alertmanager,grafana/provisioning/datasources,blackbox}
sudo chown -R "$USER:$USER" /opt/monitoring
cd /opt/monitoring
install -m 0600 /dev/null .env
```

Generate two passwords. Do not reuse one for the other. Do not paste either into a chat.

```bash
openssl rand -base64 24   # Grafana admin, expect length ~32
openssl rand -base64 24   # prom_exporter, a different string
```

Create the role. Superuser name is `openbrain` on this fleet image. Confirm with `\du` if the image was initialized differently.

```bash
docker exec -it open-brain-db psql -U openbrain -d open_brain
```

```sql
CREATE ROLE prom_exporter WITH LOGIN PASSWORD 'paste-here-locally';
GRANT pg_monitor TO prom_exporter;
\password prom_exporter
```

Use `\password` if the password ever lands in shell history or a transcript. Postgres on g2s had `log_statement=none`, which is not a reason to leave a pasted password in place.

`.env`, mode 0600, no quotes, no spaces around `=`:

```dotenv
GRAFANA_ADMIN_USER=admin
GRAFANA_ADMIN_PASSWORD=<grafana string>
POSTGRES_EXPORTER_DSN=postgresql://prom_exporter:<role password>@172.23.90.1:5432/open_brain?sslmode=disable
```

Replace `172.23.90.1` with `DB_IP`. If the role password contains `@`, `:`, or `/`, URL-encode it. A `$` must be escaped as `$$` or Compose will eat the rest of the line.

Confirm without printing values:

```bash
awk -F= 'NF && $1 !~ /^#/ {print $1, length($2)}' .env
docker compose config -q && echo OK
```

Three names, three nonzero lengths, no warning. Grafana's length should be about 32, not 5 and not 8. Geoff accepted an 8-character Grafana password on g2s because that UI is LAN-only. That acceptance does not travel. A handoff install gets a generated password.

---

## 5. Files, as they run on g2s

Image tags below were pulled successfully on 2026-12-02. Pin by digest if you need a byte-identical install. Do not "upgrade" them during the first bring-up.

### 5.1 `docker-compose.yml`

```yaml
name: monitoring

services:
  prometheus:
    image: prom/prometheus:v3.5.0
    restart: unless-stopped
    user: "65534:65534"
    command:
      - --config.file=/etc/prometheus/prometheus.yml
      - --storage.tsdb.path=/prometheus
      - --storage.tsdb.retention.time=15d
      - --storage.tsdb.retention.size=8GB
      - --web.enable-lifecycle
      - --web.listen-address=0.0.0.0:9090
    volumes:
      - ./prometheus/prometheus.yml:/etc/prometheus/prometheus.yml:ro
      - ./prometheus/rules:/etc/prometheus/rules:ro
      - prom_data:/prometheus
    extra_hosts:
      - "host.docker.internal:host-gateway"
    networks:
      - mon
    ports:
      - "127.0.0.1:9090:9090"
    depends_on:
      - alertmanager

  alertmanager:
    image: prom/alertmanager:v0.28.1
    restart: unless-stopped
    user: "65534:65534"
    command:
      - --config.file=/etc/alertmanager/alertmanager.yml
      - --storage.path=/alertmanager
    volumes:
      - ./alertmanager/alertmanager.yml:/etc/alertmanager/alertmanager.yml:ro
      - am_data:/alertmanager
    networks:
      - mon
    ports:
      - "127.0.0.1:9093:9093"

  grafana:
    image: grafana/grafana:11.6.0
    restart: unless-stopped
    environment:
      GF_SECURITY_ADMIN_USER: ${GRAFANA_ADMIN_USER}
      GF_SECURITY_ADMIN_PASSWORD: ${GRAFANA_ADMIN_PASSWORD}
      GF_USERS_ALLOW_SIGN_UP: "false"
      GF_AUTH_ANONYMOUS_ENABLED: "false"
      GF_SERVER_ROOT_URL: http://172.23.90.10:3000
      GF_ANALYTICS_REPORTING_ENABLED: "false"
      GF_ANALYTICS_CHECK_FOR_UPDATES: "false"
    volumes:
      - grafana_data:/var/lib/grafana
      - ./grafana/provisioning:/etc/grafana/provisioning:ro
    networks:
      mon:
      macvlan-172-23:
        ipv4_address: 172.23.90.10
    ports:
      - "127.0.0.1:3000:3000"

  node_exporter:
    image: prom/node-exporter:v1.9.1
    restart: unless-stopped
    pid: host
    network_mode: host
    command:
      - --path.rootfs=/host
      - --web.listen-address=172.23.100.121:9100
      - --collector.filesystem.mount-points-exclude=^/(sys|proc|dev|host|etc)($$|/)
    volumes:
      - /:/host:ro,rslave

  cadvisor:
    image: gcr.io/cadvisor/cadvisor:v0.52.1
    restart: unless-stopped
    privileged: true
    network_mode: host
    command:
      - --listen_ip=172.23.100.121
      - --port=8088
      - --docker_only=true
      - --housekeeping_interval=30s
    volumes:
      - /:/rootfs:ro
      - /var/run:/var/run:ro
      - /sys:/sys:ro
      - /var/lib/docker:/var/lib/docker:ro
      - /dev/disk:/dev/disk:ro

  postgres_exporter:
    image: prometheuscommunity/postgres-exporter:v0.17.1
    restart: unless-stopped
    environment:
      DATA_SOURCE_NAME: ${POSTGRES_EXPORTER_DSN}
    networks:
      - mon

  blackbox:
    image: prom/blackbox-exporter:v0.26.0
    restart: unless-stopped
    volumes:
      - ./blackbox/blackbox.yml:/etc/blackbox_exporter/config.yml:ro
    networks:
      - mon

networks:
  mon:
    driver: bridge
  macvlan-172-23:
    external: true

volumes:
  prom_data:
  grafana_data:
  am_data:
```

Before use on another host, replace `172.23.100.121` with `HOST_IP`, `172.23.90.10` with `GRAFANA_IP`, and `macvlan-172-23` with `MACVLAN_NET`. The Prometheus process listens on `0.0.0.0` **inside** the container. The published port is `127.0.0.1:9090` only. Do not "fix" that by publishing `0.0.0.0:9090`.

`extra_hosts` is leftover. The working scrapes do not use `host.docker.internal`. Leave it; do not build a new design on it.

### 5.2 `prometheus/prometheus.yml`

Write this file **before** `docker compose up`. The path must be a file, not a directory.

```yaml
global:
  scrape_interval: 30s
  evaluation_interval: 30s
  external_labels:
    site: g2s
    plane: home

rule_files:
  - /etc/prometheus/rules/*.yml

alerting:
  alertmanagers:
    - static_configs:
        - targets: ["alertmanager:9093"]

scrape_configs:
  - job_name: prometheus
    static_configs:
      - targets: ["localhost:9090"]

  - job_name: node
    static_configs:
      - targets: ["172.23.100.121:9100"]
        labels:
          instance: g2s

  - job_name: cadvisor
    static_configs:
      - targets: ["172.23.100.121:8088"]
        labels:
          instance: g2s

  - job_name: postgres
    static_configs:
      - targets: ["postgres_exporter:9187"]
        labels:
          database: open_brain

  - job_name: am-ctl
    metrics_path: /metrics
    static_configs:
      - targets: ["172.23.100.121:8077"]
        labels:
          service: am-ctl
    # No /metrics route in am-ctl 0.91.1. This target stays down.
    # TargetDown excludes job="am-ctl". Do not delete the job.

  - job_name: blackbox-http
    metrics_path: /probe
    params:
      module: [http_2xx]
    static_configs:
      - targets:
          - http://172.23.90.2:3100/health
          - http://172.23.100.121:8077/api/v1/health
          - http://172.23.88.1:80/
    relabel_configs:
      - source_labels: [__address__]
        target_label: __param_target
      - source_labels: [__param_target]
        target_label: instance
      - target_label: __address__
        replacement: blackbox:9115
```

The live g2s file still has the am-ctl metrics job pointed at `172.23.90.1:8077`. That is wrong. The block above is the corrected handoff value: `HOST_IP:8077`. Change it on g2s only if you want the down target to say "404" instead of "connection refused". Both are non-paging.

On another host, curl each blackbox URL and keep only the ones that return 200. A probe of a path you invented becomes an alert you will ignore.

### 5.3 `prometheus/rules/home.yml`

```yaml
groups:
  - name: g2s-home
    rules:
      - alert: G2sDiskFilling
        expr: (node_filesystem_avail_bytes{mountpoint="/",fstype!~"tmpfs|overlay"} / node_filesystem_size_bytes{mountpoint="/",fstype!~"tmpfs|overlay"}) < 0.20
        for: 15m
        labels:
          severity: warning
        annotations:
          summary: "root LV under 20% free"

      - alert: G2sDiskCritical
        expr: (node_filesystem_avail_bytes{mountpoint="/",fstype!~"tmpfs|overlay"} / node_filesystem_size_bytes{mountpoint="/",fstype!~"tmpfs|overlay"}) < 0.10
        for: 5m
        labels:
          severity: critical
        annotations:
          summary: "root LV under 10% free"

      - alert: TargetDown
        expr: up{job!~"am-ctl"} == 0
        for: 5m
        labels:
          severity: warning
        annotations:
          summary: "{{ $labels.job }} / {{ $labels.instance }} is down"

      - alert: PostgresExporterDown
        expr: up{job="postgres"} == 0
        for: 3m
        labels:
          severity: critical
        annotations:
          summary: "cannot scrape open-brain-db"

      - alert: ContainerRestarting
        expr: increase(container_start_time_seconds[15m]) > 2
        for: 0m
        labels:
          severity: warning
        annotations:
          summary: "{{ $labels.name }} restarted more than twice in 15m"
```

`ContainerRestarting` was not confirmed against a live series during this deploy. After the first scrape, query `{__name__=~"container_start.*"}`. If `container_start_time_seconds` is absent, delete the rule. Do not alert on a metric you have not seen.

### 5.4 `blackbox/blackbox.yml`

```yaml
modules:
  http_2xx:
    prober: http
    timeout: 5s
    http:
      valid_status_codes: [200]
      method: GET
      preferred_ip_protocol: ip4
  icmp:
    prober: icmp
    timeout: 3s
```

### 5.5 `alertmanager/alertmanager.yml`

```yaml
route:
  receiver: matrix-null
  group_by: [alertname, job]
  group_wait: 30s
  group_interval: 5m
  repeat_interval: 4h
  routes:
    - matchers:
        - severity="critical"
      receiver: matrix-null
      repeat_interval: 1h

receivers:
  - name: matrix-null
```

Null receiver on purpose. Do not add a Matrix webhook in v1.

### 5.6 `grafana/provisioning/datasources/prometheus.yml`

```yaml
apiVersion: 1
datasources:
  - name: Prometheus
    type: prometheus
    access: proxy
    url: http://prometheus:9090
    isDefault: true
    editable: false
```

This file was present on g2s and is what Grafana is using. Do not add the datasource by hand.

---

## 6. Bring it up

As the deploy user, from `/opt/monitoring`:

```bash
docker compose config -q
docker compose pull
docker compose up -d
docker compose ps
```

`config -q` is silent when valid. Silence plus a warning is not valid.

`docker compose ps` is process status, not scrape status. Prometheus can be `Up` while every target is down. cAdvisor can be `unhealthy` while its scrape is up.

If Prometheus says `permission denied` on `/prometheus`:

```bash
docker run --rm -v monitoring_prom_data:/prometheus alpine chown -R 65534:65534 /prometheus
docker compose up -d --force-recreate prometheus
```

After any vim edit of a bind-mounted config, recreate. Do not trust `/-/reload` unless you have confirmed the inode inside the container matches the inode on the host:

```bash
stat -c '%i' /opt/monitoring/prometheus/prometheus.yml
docker exec monitoring-prometheus-1 stat -c '%i' /etc/prometheus/prometheus.yml
```

Those numbers must match.

---

## 7. Verify

```bash
# exporters are on HOST_IP, not localhost
curl -fsS http://172.23.100.121:9100/metrics | head -3
curl -fsS http://172.23.100.121:8088/metrics | head -3

curl -fsS http://127.0.0.1:9090/-/ready

curl -fsS http://127.0.0.1:9090/api/v1/targets | python3 -c '
import json,sys
d=json.load(sys.stdin)
for t in d["data"]["activeTargets"]:
    print(t["health"], t["labels"].get("job"), t["labels"].get("instance","-"), t.get("lastError") or "-")
'

curl -fsS --get http://127.0.0.1:9090/api/v1/query \
  --data-urlencode 'query=probe_success' | python3 -m json.tool
```

`curl: (23)` after `head` is `head` closing the pipe. Exit 0 and three metric lines is a pass.

Expected after one scrape interval:

| Target | Expected |
|---|---|
| prometheus, node, cadvisor, postgres | `up`, `lastError` empty |
| each blackbox URL you kept | `probe_success` 1 |
| am-ctl `/metrics` | `down`. Connection refused or 404. Not a page. |
| `http://GRAFANA_IP:3000/login` from a workstation on that segment | 200 |
| `http://127.0.0.1:3000/login` on the host | connection refused is normal for this macvlan setup |

Blackbox `up` only means the exporter answered. `probe_success` is the check.

Grafana login uses `GRAFANA_ADMIN_USER` / `GRAFANA_ADMIN_PASSWORD`. Then **Dashboards → New → Import → 1860** (Node Exporter Full). Select the provisioned Prometheus datasource. The root filesystem panel should show the host LV, about 63G free of 98G on g2s as of this deploy. Import 14282 and 9628 later, not during bring-up.

After 24 hours:

```bash
docker system df -v | awk 'NR==1 || /prom_data|grafana_data/'
df -h /
```

If `prom_data` grows faster than about 0.5 GB/day, lower retention before adding anything else.

---

## 8. Not in v1

- **am-ctl `/metrics`.** FastAPI change in `/opt/agent-zero/multi-instance-deploy/am-ctl/`. Not a compose change. Until it exists, the job stays down and `TargetDown` excludes it.
- **Kubernetes / Synapse scrape.** After v1 has been quiet for a week. Home plane must not depend on the VPN.
- **Loki.** After metrics are boring. Co-locate it. Do not ship logs to Cloud VPS.
- **Uptime Kuma.** Leave it. Blackbox plus am-ctl already answer "is it up" from inside the failure domain.
- **Alert delivery.** Null receiver until a human has seen one real alert and decided it was worth waking up for. Private unencrypted room, dedicated bot, not Fleet HQ, not E2EE.
- **Homeserver probes.** Continuwuity is container-local on 8008. Do not invent those URLs.

---

## 9. Failures that already happened

| What you see | What it is | What to do |
|---|---|---|
| `role "postgres" does not exist` | Superuser is `openbrain` | Section 4 |
| `GRAFANA_ADMIN_PASSWORD` blank warning | `.env` empty, wrong directory, or typo in the key (`GRAFANAA_...`) | Rewrite `.env`. Run `config -q` from `/opt/monitoring`. |
| `config -q` silent, Grafana password length 5 or 8 | File is valid and the password is still bad | Generate a new Grafana password. Do not reuse the DB password. |
| mount error, `prometheus.yml` is a directory | First `up` happened before the file existed | `sudo rmdir` the empty directory, `mv` the file into place, recreate Prometheus |
| reload returns 200, targets unchanged | Container holds the old inode | Compare `stat -c %i`. `--force-recreate prometheus` |
| node/cadvisor `connection refused` to `172.17.0.1` | Exporters bound to `127.0.0.1`, scraper used `host.docker.internal` | Bind `HOST_IP`, scrape `HOST_IP` |
| blackbox `up` but `probe_success` 0 | Exporter is fine, URL is wrong. We hit this with `/health` and `/api/vi/health` | Curl the URL. Keep only 200s. |
| am-ctl metrics `connection refused` to `172.23.90.1:8077` | That address is the database, not am-ctl | Point the job at `HOST_IP:8077`. It will still be down until `/metrics` exists. |
| Grafana local `000`, macvlan `200` | macvlan container does not answer its host published port | Use `GRAFANA_IP` or an SSH tunnel |
| cAdvisor container `unhealthy`, target `up` | Docker 29 overlay `mount-id` bug in cAdvisor 0.52.1 | Ignore the healthcheck. Trust the scrape. |
| `postgres_exporter.yml` not found | Optional file. DSN is in the environment. | Ignore. |
| node_exporter `disabling udev` | No `/run/udev/data` in the mount namespace | Ignore. Scrape was up. |
| `up{job="postgres"}` = 0, `no pg_hba.conf entry` | DB rejects the `mon` bridge | Add a `pg_hba` line for that subnet above the reject line, then `SELECT pg_reload_conf();` |
| `password authentication failed` | DSN does not match the role | `\du` as `openbrain`. Do not print the DSN. |

---

## 10. Rollback

```bash
cd /opt/monitoring
docker compose down        # keeps volumes
docker compose down -v     # deletes TSDB, Grafana state, alert state
```

`down -v` does not remove `/opt/monitoring` or the Postgres role.

```bash
docker exec -it open-brain-db psql -U openbrain -d open_brain -c 'DROP ROLE prom_exporter;'
```

---

## 11. g2s state at handoff, 2026-12-01 22:33 PST

Live Prometheus API, after `--force-recreate prometheus`:

| Job | State |
|---|---|
| prometheus, node (`172.23.100.121:9100`), cadvisor (`172.23.100.121:8088`), postgres | up |
| blackbox `172.23.90.2:3100/health`, `172.23.88.1:80/`, `172.23.100.121:8077/api/v1/health` | `probe_success` 1 |
| am-ctl `/metrics` at `172.23.90.1:8077` | down, connection refused. Known wrong address. Non-paging. |

Geoff logged into Grafana from a workstation at `http://172.23.90.10:3000`. Dashboard 1860 was the next UI step, not a verified import at the time of this revision.

---

## 12. Provenance

- Author: Galadriel / `agent0-2`. Revision from the deploy session with Geoff, 2026-12-01.
- Live reads on `172.23.100.121` as `l0r3zz`: `docker inspect`, `docker compose config`, Prometheus `/api/v1/targets` and `probe_success`, `ss`, curls of health routes, `\du` on `open-brain-db`.
- Secrets were measured by length and checked for the burned password. They were not copied into this file or into Open Brain.
- The burned `prom_exporter` password was pasted in chat on 2026-12-01, was absent from `.env` at the last check, and must not be reused.
- Image tags were pulled on g2s on 2026-12-02 05:58 UTC. They were not pinned by digest.
- Confidence: high on the corrections and the g2s target table. Medium on any address you substitute. Low on `container_start_time_seconds` until someone queries it.

---

*Guide only. This revision did not change g2s.*
