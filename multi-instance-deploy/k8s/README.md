# Kubernetes Manifests — `matrix.v-site.net` Synapse Federation Gateway

This directory contains the version-controlled, non-secret Kubernetes manifests for the public Matrix Synapse federation gateway (`server_name: v-site.net`, `public_baseurl: https://matrix.v-site.net/`) running in the **`matrix`** namespace on the Cloud VPS 3-node Kubernetes cluster (`v-site-cluster`).

---

## Contents

| File | K8s Resource | Purpose |
|---|---|---|
| [`matrix-synapse-configmap.yaml`](matrix-synapse-configmap.yaml) | `ConfigMap/matrix-synapse` | Core `homeserver.yaml` template merged with PostgreSQL credentials at container startup into `/tmp/synapse.yaml`. Controls `federation_domain_whitelist` (`agent0-1..15-mhs.cybertribe.com`, `lab-mhs.cybertribe.com`), `ip_range_whitelist` (`172.23.0.0/16`), and `federation_custom_ca_list` (`/etc/synapse/certs/home-lab-ca.pem`). |
| [`matrix-synapse-deployment.yaml`](matrix-synapse-deployment.yaml) | `Deployment/matrix-synapse` | Runs `ghcr.io/element-hq/synapse:v1.164.2` alongside the **`openvpn` sidecar container** (`alpine:3.19`, `NET_ADMIN`) that routes `172.23.0.0/16` traffic over the tunnel to the home lab (`kama`), mounts the `CyberTribe CA` bundle (`secret/home-lab-ca`), and defines `hostAliases` mapping private homeserver FQDNs to their `172.23.x.x` LAN IPs. |
| [`hostaliases-patch.yaml`](hostaliases-patch.yaml) | Strategic Merge Patch (`Deployment/matrix-synapse`) | Standalone `spec.template.spec.hostAliases` patch snippet for quickly updating `/etc/hosts` entries inside the Synapse pod without re-applying the full Deployment manifest. |
| [`matrix-synapse-ingress.yaml`](matrix-synapse-ingress.yaml) | `Ingress/matrix-synapse` | Traefik Ingress for `matrix.v-site.net` with `cert-manager.io/cluster-issuer: letsencrypt-prod` (`secret/matrix-synapse-tls`). Exposes `/_matrix/client`, `/_matrix/federation`, `/_matrix/key`, `/_matrix/media`, `/_synapse/client`, `/.well-known/matrix`, and `/health` while keeping `/_synapse/admin/*` unexposed (`404`) on the public internet. |
| [`matrix-synapse-service.yaml`](matrix-synapse-service.yaml) | `Service/matrix-synapse` | Internal `ClusterIP` service mapping port `80` → pod port `8008` (`http`). |

---

## Out-of-Band Kubernetes Secrets (Never Committed to Git)

The manifests above reference the following Kubernetes `Secret` objects in namespace `matrix` by name only:

- **`matrix-synapse`** — `v-site.net.signing.key`, `registration_shared_secret`, and `macaroon_secret_key`
- **`matrix-synapse-postgresql`** — PostgreSQL credentials merged into `/tmp/synapse.yaml` by `/start.py`
- **`openvpn-client-config`** — OpenVPN client configuration and client certificate (`external-synapse.cybertribe.com`) mounted at `/etc/openvpn` in the `openvpn` sidecar
- **`home-lab-ca`** — `home-lab-ca.pem` (`CyberTribe Root CA` + `Intermediate CA` from `step-ca` on `tarnover:9000`) mounted at `/etc/synapse/certs`
- **`matrix-synapse-tls`** — Let's Encrypt TLS certificate managed automatically by `cert-manager`

---

## Common Operations

*(Run from `g2s` or any host with `kubectl` configured for `v-site-cluster`)*

### Apply ConfigMap + HostAliases Changes and Restart Synapse
```bash
kubectl -n matrix apply -f multi-instance-deploy/k8s/matrix-synapse-configmap.yaml
kubectl -n matrix patch deployment matrix-synapse --patch-file multi-instance-deploy/k8s/hostaliases-patch.yaml --type strategic
kubectl -n matrix rollout restart deployment/matrix-synapse
kubectl -n matrix rollout status deployment/matrix-synapse
```

### Verify Generated Config Inside the Running Pod
> **Note:** The container entrypoint (`/start.py`) merges `ConfigMap/matrix-synapse` with PostgreSQL credentials and writes the active config to **`/tmp/synapse.yaml`** (not `/data/homeserver.yaml`).
```bash
kubectl -n matrix exec deploy/matrix-synapse -c matrix -- grep -A20 'federation_domain_whitelist' /tmp/synapse.yaml
```

---

## Related Documentation in `docs/`

For architecture, troubleshooting, and historical turnup context on `matrix.v-site.net`, see:

- **[Theory of Operations](../../docs/theory-of-operations.md)**
  - **§2.4 OpenVPN Tunnel (`kama` ↔ external K8s)** — Split-tunnel `route-nopull` routing for `172.23.0.0/16`
  - **§3.2 Synapse Deployment (`matrix` namespace)** — Pod layout, `.well-known` delegation on `v-site.net`, SRV records, and Ingress paths
  - **§3.6 & §7.3 Synapse Federation Configuration** — `federation_domain_whitelist`, `hostAliases`, and why missing `hostAliases` cause `502 Bad Gateway` on room joins
  - **§4.3 CA Bundle for Synapse (`federation_custom_ca_list`)** — Why Python Twisted requires the full Root + Intermediate CA chain
- **[Operations Manual](../../docs/operations-manual.md)**
  - **§3.2 Synapse Gateway (K8s) — Federation Whitelist** — Adding new homeservers to Synapse
  - **§5.3 Remove Synapse Federation Entry** — Decommissioning an agent from Synapse
  - **§6.6 Reset Synapse Federation Cache** — Resetting destination backoff via `/_synapse/admin/v1/federation/destinations/<fqdn>/reset_connection`
  - **§7.6 Hub Users on `v-site.net`** — Managing human/admin accounts via `am-ctl user`
- **[Multi-Instance Deployment Guide](../../docs/multi-instance-guide.md)**
  - **§5.3 Synapse Gateway Whitelisting & §6.6 Verify Federation from Synapse Gateway**
- **[Agent-Matrix Architecture Design](../../docs/agent-matrix-design.md)**
  - High-level hub-and-spoke + LAN peer-to-peer federation model
- **[Legacy Synapse Operational & Turnup Guide](../../docs/legacy-docs/legacy/synapse-ops-guide.md)**
  - Original Feb 2026 external K8s deployment runbook, Traefik Ingress lockdown (`/_synapse/admin` removal), `.well-known` delegation, and OpenVPN sidecar setup
