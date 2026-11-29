#!/usr/bin/env bash
# Open Brain installer for a new Agent-Matrix host.
# See docs/open-brain-installer-plan.md.
# This script does not edit ~/.cursor/mcp.json or Devin's MCP config.
set -euo pipefail

SOURCE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(cd "${SOURCE}/.." && pwd)"
TARGET="/opt/agent-zero/open-brain"
BASE_DIR="/opt/agent-zero"
POSTGRES_MODE=""
DATABASE_URL_ARG=""
LLM=""
LLM_MODEL=""
LLM_BASE=""
EMBEDDING_BASE=""
EMBEDDING_MODEL=""
SKIP_CAPTURE=0
NIC=""
INSTANCE=""
UNINSTALL=0
ASSUME_YES=0
PRINT_LAYOUT=0
DOCKER=(docker)

usage() {
  cat <<'EOF'
Usage: install.sh [options]

Install Open Brain (pgvector or an existing Postgres, plus the MCP server),
create one Agent Zero, and test capture_thought. --uninstall removes the
containers, mac0, routes, and macvlan-172-23 this install created. It does
not drop databases, delete pgdata, or edit Cursor or Devin MCP settings.

Options:
  --target DIR           Install directory (default: /opt/agent-zero/open-brain)
  --postgres MODE        dedicated, reuse, or apt. Skips the question.
  --database-url URL     Postgres URL for reuse or apt
  --llm PROVIDER         openrouter, openai, anthropic, google, groq, or local
  --llm-model NAME       Chat model name
  --llm-base URL         OpenAI-compatible base URL for a local LLM
  --embedding-base URL   Embeddings API base. Empty skips capture_thought.
  --embedding-model NAME Embedding model name
  --skip-capture         Health and tools/list only
  --nic NAME             Parent NIC for macvlan-172-23
  --instance N           Agent instance number
  --print-layout         Print the addresses this host would use, then exit
  --uninstall            Unplug resources recorded in .install-manifest
  --yes                  Do not ask before uninstall
  -h, --help             Show this help
EOF
}

log() {
  printf '%s\n' "$*"
}

die() {
  printf 'error: %s\n' "$*" >&2
  exit 1
}

confirm() {
  local reply
  if [[ "${ASSUME_YES}" -eq 1 ]]; then
    return 0
  fi
  read -r -p "$1 [y/N] " reply
  [[ "${reply}" == "y" || "${reply}" == "Y" ]]
}

prompt() {
  local text="$1"
  local default="${2:-}"
  local reply
  if [[ ! -t 0 ]]; then
    if [[ -n "${default}" ]]; then
      printf '%s' "${default}"
      return
    fi
    die "${text} (no terminal, pass the matching flag)"
  fi
  if [[ -n "${default}" ]]; then
    read -r -p "${text} [${default}]: " reply
    printf '%s' "${reply:-${default}}"
  else
    read -r -p "${text}: " reply
    printf '%s' "${reply}"
  fi
}

prompt_secret() {
  local text="$1"
  local reply
  if [[ ! -t 0 ]]; then
    die "${text} is not set (no terminal)"
  fi
  read -r -s -p "${text}: " reply
  printf '\n' >&2
  printf '%s' "${reply}"
}

answers() {
  ping -c 1 -W 1 "$1" >/dev/null 2>&1
}

as_root() {
  if [[ "$(id -u)" -eq 0 ]]; then
    "$@"
  else
    sudo "$@"
  fi
}

own_dir() {
  local dir="$1"
  if [[ -d "${dir}" && -w "${dir}" ]]; then
    return 0
  fi
  as_root mkdir -p "${dir}"
  as_root chown "$(id -u):$(id -g)" "${dir}"
}

env_get() {
  local key="$1"
  local file="$2"
  local line
  [[ -f "${file}" ]] || return 0
  line="$(grep -E "^${key}=" "${file}" | tail -n 1 || true)"
  printf '%s' "${line#"${key}="}"
}

upsert_env() {
  local key="$1"
  local value="$2"
  local file="$3"
  local tmp
  tmp="$(mktemp)"
  if [[ -f "${file}" ]]; then
    grep -v -E "^${key}=" "${file}" > "${tmp}" || true
  fi
  printf '%s=%s\n' "${key}" "${value}" >> "${tmp}"
  mv "${tmp}" "${file}"
  chmod 600 "${file}"
}

strip_env() {
  local key="$1"
  local file="$2"
  local tmp
  [[ -f "${file}" ]] || return 0
  tmp="$(mktemp)"
  grep -v -E "^${key}=" "${file}" > "${tmp}" || true
  mv "${tmp}" "${file}"
  chmod 600 "${file}"
}

manifest_path() {
  printf '%s/.install-manifest' "${TARGET}"
}

manifest_get() {
  local key="$1"
  local file
  file="$(manifest_path)"
  [[ -f "${file}" ]] || return 0
  env_get "${key}" "${file}"
}

mac_for() {
  local ip="$1"
  local third fourth
  third="${ip#*.*.}"
  third="${third%%.*}"
  fourth="${ip##*.}"
  printf '02:42:AC:17:%02X:%02X' "$((10#${third}))" "$((10#${fourth}))"
}

write_manifest() {
  local file tmp
  own_dir "${BASE_DIR}"
  own_dir "${TARGET}"
  file="$(manifest_path)"
  tmp="$(mktemp)"
  cat > "${tmp}" << EOF
created_network=${CREATED_NETWORK:-no}
created_mac0=${CREATED_MAC0:-no}
created_unit=${CREATED_UNIT:-no}
appended_route=${APPENDED_ROUTE:-no}
parent_nic=${NIC}
mac0_addr=${MAC0_IP}
route_cidr=${ROUTE_CIDR}
extra_routes=${EXTRA_ROUTES_TEXT:-}
brain_db_ip=${DB_IP}
brain_mcp_ip=${MCP_IP}
started_db_container=${STARTED_DB:-no}
postgres_mode=${POSTGRES_MODE}
agent_instance=${INSTANCE_NUM:-}
agent_name=${AGENT_NAME:-}
unit_path=${UNIT_PATH:-/etc/systemd/system/mac0-macvlan.service}
iptables=${IPTABLES_RULES:-}
EOF
  mv "${tmp}" "${file}"
  chmod 600 "${file}"
}

choose_nic() {
  local -a nics=()
  local name
  if [[ -n "${NIC}" ]]; then
    ip link show "${NIC}" >/dev/null 2>&1 || die "NIC ${NIC} does not exist"
    return
  fi
  while read -r name; do
    [[ -z "${name}" ]] && continue
    case "${name}" in
      lo|docker0|tun*|br-*|veth*|mac0) continue ;;
    esac
    nics+=("${name}")
  done < <(ip -o -4 addr show scope global | awk '{print $2}' | sort -u)
  if [[ "${#nics[@]}" -eq 0 ]]; then
    die "no global IPv4 NIC for macvlan"
  fi
  if [[ "${#nics[@]}" -eq 1 ]]; then
    NIC="${nics[0]}"
    return
  fi
  log "More than one NIC:"
  printf '  %s\n' "${nics[@]}"
  NIC="$(prompt "Parent NIC for macvlan-172-23" "${nics[0]}")"
  ip link show "${NIC}" >/dev/null 2>&1 || die "NIC ${NIC} does not exist"
}

choose_layout() {
  local saved_db saved_mcp saved_mac0 saved_route floor n
  saved_db="$(manifest_get brain_db_ip)"
  saved_mcp="$(manifest_get brain_mcp_ip)"
  saved_mac0="$(manifest_get mac0_addr)"
  saved_route="$(manifest_get route_cidr)"
  if [[ -n "${saved_db}" && -n "${saved_mcp}" ]]; then
    DB_IP="${saved_db}"
    MCP_IP="${saved_mcp}"
    MAC0_IP="${saved_mac0}"
    ROUTE_CIDR="${saved_route}"
    EXTRA_ROUTES_TEXT="$(manifest_get extra_routes)"
    INSTANCE_NUM="$(manifest_get agent_instance)"
    ensure_agent_routes
    log "Using addresses from $(manifest_path)"
    return
  fi
  if answers 172.23.90.2; then
    log "172.23.90.2 answers. That is the live brain. This install uses 172.23.91.0/24."
    DB_IP="172.23.91.1"
    MCP_IP="172.23.91.2"
    MAC0_IP="172.23.91.254"
    ROUTE_CIDR="172.23.91.0/24"
    EXTRA_ROUTES_TEXT=""
    floor=7
  else
    DB_IP="172.23.90.1"
    MCP_IP="172.23.90.2"
    MAC0_IP="172.23.88.254"
    ROUTE_CIDR="172.23.90.0/24"
    EXTRA_ROUTES_TEXT="172.23.88.0/24 172.23.89.0/24"
    floor=1
  fi
  if [[ -n "${INSTANCE}" ]]; then
    INSTANCE_NUM="${INSTANCE}"
  else
    n="${floor}"
    while [[ "${n}" -le 250 ]]; do
      if ! answers "172.23.88.${n}" && ! answers "172.23.89.${n}"; then
        INSTANCE_NUM="${n}"
        break
      fi
      n=$((n + 1))
    done
  fi
  [[ -n "${INSTANCE_NUM:-}" ]] || die "no free agent instance address"
  if answers "172.23.88.${INSTANCE_NUM}" || answers "172.23.89.${INSTANCE_NUM}"; then
    die "172.23.88.${INSTANCE_NUM} or 172.23.89.${INSTANCE_NUM} already answers"
  fi
  ensure_agent_routes
}

ensure_agent_routes() {
  local agent_route homeserver_route
  [[ -n "${INSTANCE_NUM:-}" ]] || return 0
  if [[ "${EXTRA_ROUTES_TEXT:-}" == *"172.23.88.0/24"* && "${EXTRA_ROUTES_TEXT}" == *"172.23.89.0/24"* ]]; then
    return 0
  fi
  agent_route="172.23.88.${INSTANCE_NUM}/32"
  homeserver_route="172.23.89.${INSTANCE_NUM}/32"
  case " ${EXTRA_ROUTES_TEXT:-} " in
    *" ${agent_route} "*) ;;
    *) EXTRA_ROUTES_TEXT="${EXTRA_ROUTES_TEXT:-} ${agent_route}" ;;
  esac
  case " ${EXTRA_ROUTES_TEXT} " in
    *" ${homeserver_route} "*) ;;
    *) EXTRA_ROUTES_TEXT="${EXTRA_ROUTES_TEXT} ${homeserver_route}" ;;
  esac
  EXTRA_ROUTES_TEXT="${EXTRA_ROUTES_TEXT# }"
}

print_layout() {
  choose_nic
  choose_layout
  log "nic ${NIC}"
  log "database ${DB_IP}"
  log "mcp ${MCP_IP}"
  log "mac0 ${MAC0_IP}"
  log "route ${ROUTE_CIDR} ${EXTRA_ROUTES_TEXT:-}"
  log "agent agent0-${INSTANCE_NUM} at 172.23.88.${INSTANCE_NUM} and 172.23.89.${INSTANCE_NUM}"
}

ensure_docker() {
  if ! command -v docker >/dev/null 2>&1 || ! docker info >/dev/null 2>&1; then
    if sudo docker info >/dev/null 2>&1; then
      DOCKER=(sudo docker)
    else
      log "Docker is required. Open Brain runs in Docker."
      confirm "Install Docker Engine now?" || die "Docker is required"
      install_docker
      DOCKER=(sudo docker)
    fi
  fi
  if "${DOCKER[@]}" info 2>/dev/null | grep -qi rootless; then
    die "Docker is rootless. macvlan needs rootful Docker."
  fi
}

install_docker() {
  local codename
  [[ -r /etc/os-release ]] || die "cannot read /etc/os-release"
  # shellcheck disable=SC1091
  . /etc/os-release
  codename="${VERSION_CODENAME:-}"
  [[ -n "${codename}" ]] || die "cannot find VERSION_CODENAME for the Docker apt repo"
  as_root apt-get update
  as_root apt-get install -y ca-certificates curl
  as_root install -m 0755 -d /etc/apt/keyrings
  as_root curl -fsSL "https://download.docker.com/linux/ubuntu/gpg" -o /etc/apt/keyrings/docker.asc
  as_root chmod a+r /etc/apt/keyrings/docker.asc
  echo "deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/docker.asc] https://download.docker.com/linux/ubuntu ${codename} stable" \
    | as_root tee /etc/apt/sources.list.d/docker.list >/dev/null
  as_root apt-get update
  as_root apt-get install -y docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin
  as_root systemctl enable --now docker.service
}

probe_postgres() {
  local lan name image
  FOUND_POSTGRES=()
  if command -v pg_isready >/dev/null 2>&1 && pg_isready -h 127.0.0.1 -p 5432 >/dev/null 2>&1; then
    FOUND_POSTGRES+=("host 127.0.0.1:5432")
  fi
  lan="$(ip -4 -o addr show "${NIC}" | awk '{print $4}' | cut -d/ -f1 | head -n 1)"
  if [[ -n "${lan}" ]] && command -v pg_isready >/dev/null 2>&1 && pg_isready -h "${lan}" -p 5432 >/dev/null 2>&1; then
    FOUND_POSTGRES+=("host ${lan}:5432")
  fi
  while read -r name image; do
    [[ -z "${name}" ]] && continue
    [[ "${name}" == "open-brain-db" ]] && continue
    case "${name}${image}" in
      *postgres*|*pgvector*) FOUND_POSTGRES+=("container ${name} ${image}") ;;
    esac
  done < <("${DOCKER[@]}" ps --format '{{.Names}} {{.Image}}')
}

choose_postgres() {
  local choice
  local saved
  saved="$(manifest_get postgres_mode)"
  if [[ -n "${POSTGRES_MODE}" ]]; then
    choice="${POSTGRES_MODE}"
  elif [[ -n "${saved}" ]]; then
    choice="${saved}"
    log "Postgres mode from the manifest: ${choice}"
  elif [[ "${#FOUND_POSTGRES[@]}" -eq 0 ]]; then
    choice="dedicated"
    log "No other Postgres is listening. Starting pgvector."
  else
    log "Postgres already on this host:"
    printf '  %s\n' "${FOUND_POSTGRES[@]}"
    log "  dedicated  start a new pgvector container and leave the existing server alone"
    log "  reuse      use that server when CREATE EXTENSION vector works"
    log "  apt        apt-install pgvector on a host Postgres 14 or newer"
    choice="$(prompt "Postgres mode" "dedicated")"
  fi
  case "${choice}" in
    dedicated|reuse|apt) POSTGRES_MODE="${choice}" ;;
    *) die "postgres mode must be dedicated, reuse, or apt" ;;
  esac
  if [[ "${POSTGRES_MODE}" == "apt" ]]; then
    local item
    for item in "${FOUND_POSTGRES[@]}"; do
      [[ "${item}" == container* ]] && die "apt is for a host Postgres, and a container was found"
    done
    [[ "${#FOUND_POSTGRES[@]}" -gt 0 ]] || die "apt needs a host Postgres that is already listening"
  fi
}

apply_pgvector_package() {
  local version major
  command -v psql >/dev/null 2>&1 || die "psql is required for --postgres ${POSTGRES_MODE}"
  [[ -n "${DATABASE_URL_ARG}" ]] || DATABASE_URL_ARG="$(prompt "Postgres URL")"
  [[ -n "${DATABASE_URL_ARG}" ]] || die "a Postgres URL is required"
  case "${DATABASE_URL_ARG}" in
    *127.0.0.1*|*localhost*|*172.17.*|*172.18.*|*172.19.*)
      die "the MCP container on macvlan cannot open ${DATABASE_URL_ARG}"
      ;;
  esac
  version="$(psql "${DATABASE_URL_ARG}" -tAc "SHOW server_version_num" 2>/dev/null || true)"
  [[ -n "${version}" ]] || die "could not connect with that URL"
  major="$((version / 10000))"
  if [[ "${major}" -lt 14 ]]; then
    die "Postgres ${major} is older than 14"
  fi
  if ! psql "${DATABASE_URL_ARG}" -tAc "SELECT 1 FROM pg_available_extensions WHERE name = 'vector'" | grep -q 1; then
    if [[ "${POSTGRES_MODE}" == "apt" ]]; then
      as_root apt-get update
      as_root apt-get install -y "postgresql-${major}-pgvector"
    else
      die "CREATE EXTENSION vector is not available on that server"
    fi
  fi
  psql "${DATABASE_URL_ARG}" -v ON_ERROR_STOP=1 -c "CREATE EXTENSION IF NOT EXISTS vector" >/dev/null
  psql "${DATABASE_URL_ARG}" -v ON_ERROR_STOP=1 -c "SELECT 1 FROM pg_database WHERE datname = 'open_brain'" | grep -q 1 \
    || psql "${DATABASE_URL_ARG}" -v ON_ERROR_STOP=1 -c "CREATE DATABASE open_brain"
  local brain_url
  brain_url="${DATABASE_URL_ARG%/*}/open_brain"
  if ! psql "${brain_url}" -tAc "SELECT to_regclass('public.thoughts')" | grep -q thoughts; then
    psql "${brain_url}" -v ON_ERROR_STOP=1 -f "${SOURCE}/init-db/01-schema.sql"
  fi
  DATABASE_URL_ARG="${brain_url}"
}

ensure_network() {
  CREATED_NETWORK="$(manifest_get created_network)"
  CREATED_MAC0="$(manifest_get created_mac0)"
  CREATED_UNIT="$(manifest_get created_unit)"
  APPENDED_ROUTE="$(manifest_get appended_route)"
  UNIT_PATH="/etc/systemd/system/mac0-macvlan.service"
  IPTABLES_RULES="$(manifest_get iptables)"
  if ! "${DOCKER[@]}" network inspect macvlan-172-23 >/dev/null 2>&1; then
    log "Creating macvlan-172-23 on ${NIC}"
    "${DOCKER[@]}" network create --driver macvlan \
      --subnet=172.23.0.0/16 \
      --gateway=172.23.1.1 \
      -o parent="${NIC}" \
      macvlan-172-23
    CREATED_NETWORK=yes
  else
    CREATED_NETWORK="${CREATED_NETWORK:-no}"
    log "macvlan-172-23 is already present"
  fi
  if ! ip link show mac0 >/dev/null 2>&1; then
    log "Creating mac0 at ${MAC0_IP}"
    as_root ip link add mac0 link "${NIC}" type macvlan mode bridge
    as_root ip addr add "${MAC0_IP}/32" dev mac0
    as_root ip link set mac0 up
    as_root ip link set "${NIC}" promisc on
    CREATED_MAC0=yes
  else
    CREATED_MAC0="${CREATED_MAC0:-no}"
  fi
  as_root ip route replace "${ROUTE_CIDR}" dev mac0
  local cidr
  if [[ -n "${EXTRA_ROUTES_TEXT}" ]]; then
    for cidr in ${EXTRA_ROUTES_TEXT}; do
      as_root ip route replace "${cidr}" dev mac0
    done
  fi
  write_mac0_unit
  add_forward_rules
  write_manifest
}

write_mac0_unit() {
  local routes="ip route replace ${ROUTE_CIDR} dev mac0"
  local cidr
  if [[ -n "${EXTRA_ROUTES_TEXT}" ]]; then
    for cidr in ${EXTRA_ROUTES_TEXT}; do
      routes="${routes}; ip route replace ${cidr} dev mac0"
    done
  fi
  if [[ ! -f "${UNIT_PATH}" ]]; then
    as_root tee "${UNIT_PATH}" >/dev/null << EOF
[Unit]
Description=macvlan bridge mac0 for container access
After=network-online.target
Wants=network-online.target

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/bin/bash -c 'ip link add mac0 link ${NIC} type macvlan mode bridge || true; ip addr add ${MAC0_IP}/32 dev mac0 || true; ip link set mac0 up; ip link set ${NIC} promisc on; ${routes}'
ExecStop=/bin/bash -c 'ip link del mac0'

[Install]
WantedBy=multi-user.target
EOF
    as_root systemctl daemon-reload
    as_root systemctl enable mac0-macvlan.service
    CREATED_UNIT=yes
    return
  fi
  local cidr changed=no
  for cidr in ${ROUTE_CIDR} ${EXTRA_ROUTES_TEXT:-}; do
    [[ -z "${cidr}" ]] && continue
    if grep -q "ip route replace ${cidr} dev mac0" "${UNIT_PATH}"; then
      continue
    fi
    as_root sed -i "s|dev mac0'|dev mac0; ip route replace ${cidr} dev mac0'|" "${UNIT_PATH}"
    changed=yes
  done
  if [[ "${changed}" == "yes" ]]; then
    as_root systemctl daemon-reload
    APPENDED_ROUTE=yes
  fi
}

add_forward_rules() {
  local cidr spec
  local -a cidrs=("${ROUTE_CIDR}")
  if [[ -n "${EXTRA_ROUTES_TEXT}" ]]; then
    for cidr in ${EXTRA_ROUTES_TEXT}; do
      cidrs+=("${cidr}")
    done
  fi
  for cidr in "${cidrs[@]}"; do
    for spec in "-s 172.23.0.0/16 -d ${cidr} -j ACCEPT" "-s ${cidr} -d 172.23.0.0/16 -j ACCEPT"; do
      # shellcheck disable=SC2086
      if as_root iptables -C FORWARD ${spec} >/dev/null 2>&1; then
        continue
      fi
      # shellcheck disable=SC2086
      as_root iptables -I FORWARD ${spec}
      IPTABLES_RULES="${IPTABLES_RULES}|${spec}"
    done
  done
}

copy_tree() {
  local src dest
  src="$(readlink -f "${SOURCE}")"
  own_dir "${BASE_DIR}"
  own_dir "${TARGET}"
  dest="$(readlink -f "${TARGET}")"
  if [[ "${src}" == "${dest}" ]]; then
    return
  fi
  mkdir -p "${dest}"
  tar -C "${src}" \
    --exclude pgdata \
    --exclude .env \
    --exclude .install-manifest \
    --exclude clients/rendered \
    --exclude server/node_modules \
    --exclude server/dist \
    -cf - . | tar -C "${dest}" -xf -
}

prepare_env() {
  local env_file password access
  env_file="${TARGET}/.env"
  copy_tree
  chmod +x "${TARGET}/init-db/00-pg-hba.sh" || true
  if [[ ! -d "${TARGET}/pgdata" ]]; then
    mkdir -p "${TARGET}/pgdata"
    chown 1000:1000 "${TARGET}/pgdata" || as_root chown 1000:1000 "${TARGET}/pgdata"
  fi
  if [[ ! -f "${env_file}" ]]; then
    password="$(openssl rand -hex 24)"
    access="$(openssl rand -hex 32)"
    umask 077
    printf 'POSTGRES_PASSWORD=%s\nMCP_ACCESS_KEY=%s\n' "${password}" "${access}" > "${env_file}"
    chmod 600 "${env_file}"
  fi
  MCP_ACCESS_KEY="$(env_get MCP_ACCESS_KEY "${env_file}")"
  [[ -n "${MCP_ACCESS_KEY}" ]] || die "MCP_ACCESS_KEY is missing from ${env_file}"
  upsert_env BRAIN_DB_IP "${DB_IP}" "${env_file}"
  upsert_env BRAIN_MCP_IP "${MCP_IP}" "${env_file}"
  upsert_env BRAIN_DB_MAC "$(mac_for "${DB_IP}")" "${env_file}"
  upsert_env BRAIN_MCP_MAC "$(mac_for "${MCP_IP}")" "${env_file}"
  if [[ "${POSTGRES_MODE}" == "dedicated" ]]; then
    strip_env DATABASE_URL "${env_file}"
    STARTED_DB=yes
  else
    upsert_env DATABASE_URL "${DATABASE_URL_ARG}" "${env_file}"
    STARTED_DB=no
  fi
  upsert_env EMBEDDING_BASE_URL "${EMBEDDING_BASE}" "${env_file}"
  upsert_env EMBEDDING_MODEL "${EMBEDDING_MODEL:-openai/text-embedding-3-small}" "${env_file}"
  upsert_env METADATA_MODEL "${METADATA_MODEL:-openai/gpt-4o-mini}" "${env_file}"
  if [[ -n "${EMBEDDING_KEY:-}" ]]; then
    upsert_env EMBEDDING_API_KEY "${EMBEDDING_KEY}" "${env_file}"
    upsert_env OPENROUTER_API_KEY "${EMBEDDING_KEY}" "${env_file}"
  fi
  render_clients
}

render_clients() {
  local brain_url="${1:-http://${MCP_IP}:3100/mcp}"
  local rendered="${TARGET}/clients/rendered"
  local template name
  mkdir -p "${rendered}"
  chmod 700 "${rendered}"
  for template in "${TARGET}/clients/"*.json "${TARGET}/clients/"*.toml; do
    [[ -f "${template}" ]] || continue
    name="$(basename "${template}")"
    sed \
      -e "s|__BRAIN_URL__|${brain_url}|g" \
      -e "s|__MCP_ACCESS_KEY__|${MCP_ACCESS_KEY}|g" \
      "${template}" > "${rendered}/${name}"
    chmod 600 "${rendered}/${name}"
  done
  if [[ -f "${TARGET}/clients/README.md" ]]; then
    sed \
      -e "s|__BRAIN_URL__|${brain_url}|g" \
      -e "s|__MCP_ACCESS_KEY__|${MCP_ACCESS_KEY}|g" \
      "${TARGET}/clients/README.md" > "${rendered}/README.md"
    chmod 600 "${rendered}/README.md"
  fi
  log "Client prototypes are in ${rendered}"
}

ob_compose() {
  if [[ "${POSTGRES_MODE}" == "dedicated" ]]; then
    "${DOCKER[@]}" compose --project-directory "${TARGET}" --profile bundled-db \
      -f "${TARGET}/docker-compose.yml" -f "${TARGET}/docker-compose.bundled.yml" "$@"
  else
    "${DOCKER[@]}" compose --project-directory "${TARGET}" \
      -f "${TARGET}/docker-compose.yml" "$@"
  fi
}

wait_ready() {
  local i
  if [[ "${POSTGRES_MODE}" == "dedicated" ]]; then
    for i in $(seq 1 30); do
      if "${DOCKER[@]}" exec open-brain-db pg_isready -U openbrain -d open_brain >/dev/null 2>&1; then
        break
      fi
      sleep 2
    done
    "${DOCKER[@]}" exec open-brain-db psql -U openbrain -d open_brain -c '\df match_thoughts' >/dev/null
  fi
  for i in $(seq 1 30); do
    if curl -sf "http://${MCP_IP}:3100/health" >/dev/null; then
      return 0
    fi
    sleep 2
  done
  "${DOCKER[@]}" compose --project-directory "${TARGET}" ps || true
  die "Open Brain health check failed at http://${MCP_IP}:3100/health"
}

tools_list() {
  local where="$1"
  local body
  if [[ "${where}" == "host" ]]; then
    body="$(curl -sf -X POST "http://${MCP_IP}:3100/mcp" \
      -H "Content-Type: application/json" \
      -H "Accept: application/json, text/event-stream" \
      -H "x-brain-key: ${MCP_ACCESS_KEY}" \
      -d '{"jsonrpc":"2.0","id":1,"method":"tools/list","params":{}}')"
  else
    body="$("${DOCKER[@]}" exec "${AGENT_NAME}" curl -sf -X POST "http://${MCP_IP}:3100/mcp" \
      -H "Content-Type: application/json" \
      -H "Accept: application/json, text/event-stream" \
      -H "x-brain-key: ${MCP_ACCESS_KEY}" \
      -d '{"jsonrpc":"2.0","id":1,"method":"tools/list","params":{}}')"
  fi
  local tool
  for tool in search_thoughts list_thoughts thought_stats capture_thought; do
    grep -q "${tool}" <<< "${body}" || die "tools/list is missing ${tool}"
  done
}

default_model() {
  case "$1" in
    openrouter) printf '%s' "anthropic/claude-sonnet-4" ;;
    openai) printf '%s' "gpt-4o" ;;
    anthropic) printf '%s' "claude-sonnet-4-5" ;;
    google) printf '%s' "gemini-2.0-flash" ;;
    groq) printf '%s' "llama-3.3-70b-versatile" ;;
    local) printf '%s' "local-model" ;;
    *) die "unknown LLM provider $1" ;;
  esac
}

llm_env_name() {
  case "$1" in
    openrouter) printf '%s' "API_KEY_OPENROUTER" ;;
    openai) printf '%s' "API_KEY_OPENAI" ;;
    anthropic) printf '%s' "API_KEY_ANTHROPIC" ;;
    google) printf '%s' "API_KEY_GOOGLE" ;;
    groq) printf '%s' "API_KEY_GROQ" ;;
    local) printf '%s' "" ;;
    *) die "unknown LLM provider $1" ;;
  esac
}

choose_llm() {
  local env_name
  if [[ -d "${BASE_DIR}/agent0-${INSTANCE_NUM}" ]]; then
    log "agent0-${INSTANCE_NUM} already exists. Skipping model prompt and create."
    EMBEDDING_KEY="$(env_get EMBEDDING_API_KEY "${TARGET}/.env")"
    if [[ -z "${EMBEDDING_KEY}" ]]; then
      EMBEDDING_KEY="$(env_get OPENROUTER_API_KEY "${TARGET}/.env")"
    fi
    EMBEDDING_BASE="$(env_get EMBEDDING_BASE_URL "${TARGET}/.env")"
    EMBEDDING_MODEL="$(env_get EMBEDDING_MODEL "${TARGET}/.env")"
    return
  fi
  log "agent0-${INSTANCE_NUM} needs one LLM key. OpenRouter, OpenAI, Anthropic, Google, Groq, or a local server."
  if [[ -z "${LLM}" ]]; then
    LLM="$(prompt "LLM provider" "openrouter")"
  fi
  if [[ -z "${LLM_MODEL}" ]]; then
    LLM_MODEL="$(prompt "Chat model" "$(default_model "${LLM}")")"
  fi
  env_name="$(llm_env_name "${LLM}")"
  LLM_KEY=""
  if [[ "${LLM}" == "local" ]]; then
    if [[ -z "${LLM_BASE}" ]]; then
      LLM_BASE="$(prompt "Local OpenAI-compatible base URL")"
    fi
    [[ -n "${LLM_BASE}" ]] || die "a local base URL is required"
  else
    LLM_KEY="${!env_name:-}"
    if [[ -z "${LLM_KEY}" ]]; then
      LLM_KEY="$(prompt_secret "${env_name}")"
    fi
    [[ -n "${LLM_KEY}" ]] || die "a blank ${env_name} stops before the agent is created"
    export "${env_name}=${LLM_KEY}"
  fi
  export A0_SET_chat_model_provider="${LLM}"
  export A0_SET_chat_model_name="${LLM_MODEL}"
  export A0_SET_utility_model_provider="${LLM}"
  export A0_SET_utility_model_name="${LLM_MODEL}"
  if [[ -n "${LLM_BASE}" ]]; then
    export A0_SET_chat_model_api_base="${LLM_BASE}"
  fi
  choose_embedding
}

choose_embedding() {
  local skip
  if [[ "${SKIP_CAPTURE}" -eq 1 ]]; then
    EMBEDDING_BASE=""
    EMBEDDING_KEY=""
    return
  fi
  case "${LLM}" in
    openrouter)
      EMBEDDING_BASE="${EMBEDDING_BASE:-https://openrouter.ai/api/v1}"
      EMBEDDING_KEY="${LLM_KEY}"
      EMBEDDING_MODEL="${EMBEDDING_MODEL:-openai/text-embedding-3-small}"
      ;;
    openai)
      EMBEDDING_BASE="${EMBEDDING_BASE:-https://api.openai.com/v1}"
      EMBEDDING_KEY="${LLM_KEY}"
      EMBEDDING_MODEL="${EMBEDDING_MODEL:-text-embedding-3-small}"
      ;;
    local)
      EMBEDDING_BASE="${EMBEDDING_BASE:-${LLM_BASE}}"
      EMBEDDING_MODEL="${EMBEDDING_MODEL:-$(prompt "Embedding model (must return 1536 dimensions)" "text-embedding-3-small")}"
      EMBEDDING_KEY="${EMBEDDING_KEY:-local}"
      ;;
    *)
      log "${LLM} can run the agent. It cannot store 1536-dimension thought vectors."
      log "Enter an OpenAI, OpenRouter, or local embeddings URL, or press enter to skip capture_thought."
      if [[ -z "${EMBEDDING_BASE}" ]]; then
        skip="$(prompt "Embeddings base URL" "")"
        EMBEDDING_BASE="${skip}"
      fi
      if [[ -z "${EMBEDDING_BASE}" ]]; then
        SKIP_CAPTURE=1
        log "capture_thought will not be tested."
        return
      fi
      EMBEDDING_MODEL="${EMBEDDING_MODEL:-$(prompt "Embedding model" "text-embedding-3-small")}"
      EMBEDDING_KEY="$(prompt_secret "Embeddings API key")"
      ;;
  esac
  if [[ -n "${EMBEDDING_BASE}" ]]; then
    log "capture_thought calls ${EMBEDDING_BASE} and spends whatever that endpoint charges."
  fi
}

start_stack() {
  if [[ "${POSTGRES_MODE}" == "dedicated" ]]; then
    ob_compose up -d --build
  else
    ob_compose up -d --build open-brain-mcp
  fi
  wait_ready
  tools_list host
}

homeserver_answers() {
  curl -sf --max-time 3 "http://172.23.89.${INSTANCE_NUM}:8008/_matrix/client/versions" >/dev/null
}

run_provision() {
  local err rc
  err="$(mktemp)"
  set +e
  "${create}" "$@" --profile agent0 --base-dir "${BASE_DIR}" "${INSTANCE_NUM}" 2> >(tee "${err}" >&2)
  rc=$?
  set -e
  if [[ "${rc}" -eq 0 ]]; then
    rm -f "${err}"
    return 0
  fi
  if "${DOCKER[@]}" ps --format '{{.Names}}' | grep -qx "${AGENT_NAME}"; then
    if grep -q "fleet_ops" "${err}"; then
      log "${AGENT_NAME} is running. The fleet registry insert failed because fleet_ops is not on this Postgres. The brain test continues."
    else
      log "${AGENT_NAME} is running. Provisioning stopped before the fleet registry. The brain test continues."
    fi
    rm -f "${err}"
    return 0
  fi
  rm -f "${err}"
  die "create-instance.sh failed for ${AGENT_NAME}"
}

create_agent() {
  local create
  AGENT_NAME="agent0-${INSTANCE_NUM}"
  create="${REPO}/multi-instance-deploy/create-instance.sh"
  [[ -x "${create}" ]] || die "missing ${create}"
  own_dir "${BASE_DIR}"
  export MCP_ACCESS_KEY
  export BRAIN_MCP_IP="${MCP_IP}"
  if [[ -d "${BASE_DIR}/${AGENT_NAME}" ]]; then
    if homeserver_answers; then
      log "${AGENT_NAME} already exists at 172.23.88.${INSTANCE_NUM}."
      return
    fi
    log "Finishing ${AGENT_NAME}. Its homeserver is 172.23.89.${INSTANCE_NUM}."
    run_provision --plug-only
    return
  fi
  log "Creating ${AGENT_NAME} at 172.23.88.${INSTANCE_NUM}"
  run_provision
}

brain_test() {
  AGENT_NAME="agent0-${INSTANCE_NUM}"
  "${DOCKER[@]}" exec "${AGENT_NAME}" curl -sf "http://${MCP_IP}:3100/health" >/dev/null \
    || die "health check from ${AGENT_NAME} failed"
  tools_list agent
  if [[ "${SKIP_CAPTURE}" -eq 1 || -z "${EMBEDDING_BASE:-}" ]]; then
    log "Skipped capture_thought."
    return
  fi
  local sentence payload search
  sentence="Open Brain install test on $(hostname) for ${AGENT_NAME}."
  payload="$(printf '{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"capture_thought","arguments":{"content":"%s"}}}' "${sentence}")"
  "${DOCKER[@]}" exec "${AGENT_NAME}" curl -sf -X POST "http://${MCP_IP}:3100/mcp" \
    -H "Content-Type: application/json" \
    -H "Accept: application/json, text/event-stream" \
    -H "x-brain-key: ${MCP_ACCESS_KEY}" \
    -d "${payload}" >/dev/null
  search="$(printf '{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"search_thoughts","arguments":{"query":"%s","limit":5}}}' "${sentence}")"
  local body
  body="$("${DOCKER[@]}" exec "${AGENT_NAME}" curl -sf -X POST "http://${MCP_IP}:3100/mcp" \
    -H "Content-Type: application/json" \
    -H "Accept: application/json, text/event-stream" \
    -H "x-brain-key: ${MCP_ACCESS_KEY}" \
    -d "${search}")"
  grep -q "Open Brain install test" <<< "${body}" || die "search_thoughts did not return the test thought"
  log "capture_thought and search_thoughts succeeded."
}

uninstall() {
  local file
  file="$(manifest_path)"
  [[ -f "${file}" ]] || die "no manifest at ${file}"
  confirm "Unplug Open Brain resources recorded in ${file}?" || die "uninstall cancelled"
  CREATED_NETWORK="$(manifest_get created_network)"
  CREATED_MAC0="$(manifest_get created_mac0)"
  CREATED_UNIT="$(manifest_get created_unit)"
  APPENDED_ROUTE="$(manifest_get appended_route)"
  ROUTE_CIDR="$(manifest_get route_cidr)"
  EXTRA_ROUTES_TEXT="$(manifest_get extra_routes)"
  STARTED_DB="$(manifest_get started_db_container)"
  AGENT_NAME="$(manifest_get agent_name)"
  UNIT_PATH="$(manifest_get unit_path)"
  IPTABLES_RULES="$(manifest_get iptables)"
  POSTGRES_MODE="$(manifest_get postgres_mode)"
  ensure_docker
  if [[ -n "${AGENT_NAME}" && -d "${BASE_DIR}/${AGENT_NAME}" ]]; then
    log "Stopping ${AGENT_NAME} containers"
    "${DOCKER[@]}" compose --project-directory "${BASE_DIR}/${AGENT_NAME}" down || true
  fi
  if [[ -f "${TARGET}/docker-compose.yml" ]]; then
    log "Stopping Open Brain containers"
    "${DOCKER[@]}" compose --project-directory "${TARGET}" --profile bundled-db \
      -f "${TARGET}/docker-compose.yml" -f "${TARGET}/docker-compose.bundled.yml" stop || true
    "${DOCKER[@]}" compose --project-directory "${TARGET}" --profile bundled-db \
      -f "${TARGET}/docker-compose.yml" -f "${TARGET}/docker-compose.bundled.yml" rm -f || true
  fi
  if [[ "${CREATED_MAC0}" == "yes" ]]; then
    as_root ip link del mac0 || true
  elif [[ -n "${ROUTE_CIDR}" ]]; then
    as_root ip route del "${ROUTE_CIDR}" dev mac0 || true
    for cidr in ${EXTRA_ROUTES_TEXT:-}; do
      [[ -z "${cidr}" ]] && continue
      as_root ip route del "${cidr}" dev mac0 || true
    done
  fi
  if [[ "${CREATED_UNIT}" == "yes" && -n "${UNIT_PATH}" && -f "${UNIT_PATH}" ]]; then
    as_root systemctl disable --now mac0-macvlan.service || true
    as_root rm -f "${UNIT_PATH}"
    as_root systemctl daemon-reload
  elif [[ "${APPENDED_ROUTE}" == "yes" && -f "${UNIT_PATH}" ]]; then
    as_root sed -i "s|; ip route replace ${ROUTE_CIDR} dev mac0||" "${UNIT_PATH}"
    for cidr in ${EXTRA_ROUTES_TEXT:-}; do
      [[ -z "${cidr}" ]] && continue
      as_root sed -i "s|; ip route replace ${cidr} dev mac0||" "${UNIT_PATH}"
    done
    as_root systemctl daemon-reload
  fi
  local spec
  IFS='|' read -r -a specs <<< "${IPTABLES_RULES}"
  for spec in "${specs[@]}"; do
    [[ -z "${spec}" ]] && continue
    # shellcheck disable=SC2086
    as_root iptables -D FORWARD ${spec} || true
  done
  if [[ "${CREATED_NETWORK}" == "yes" ]]; then
    log "Removing macvlan-172-23"
    "${DOCKER[@]}" network rm macvlan-172-23
  else
    log "Leaving macvlan-172-23 in place. This install did not create it."
  fi
  log "Databases, pgdata, and pgvector extensions were left in place."
  log "Cursor and Devin MCP settings were not changed."
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --target) TARGET="$2"; shift 2 ;;
    --postgres) POSTGRES_MODE="$2"; shift 2 ;;
    --database-url) DATABASE_URL_ARG="$2"; shift 2 ;;
    --llm) LLM="$2"; shift 2 ;;
    --llm-model) LLM_MODEL="$2"; shift 2 ;;
    --llm-base) LLM_BASE="$2"; shift 2 ;;
    --embedding-base) EMBEDDING_BASE="$2"; shift 2 ;;
    --embedding-model) EMBEDDING_MODEL="$2"; shift 2 ;;
    --skip-capture) SKIP_CAPTURE=1; shift ;;
    --nic) NIC="$2"; shift 2 ;;
    --instance) INSTANCE="$2"; shift 2 ;;
    --print-layout) PRINT_LAYOUT=1; shift ;;
    --uninstall) UNINSTALL=1; shift ;;
    --yes) ASSUME_YES=1; shift ;;
    -h|--help) usage; exit 0 ;;
    *) die "unknown argument: $1" ;;
  esac
done

if [[ "${UNINSTALL}" -eq 1 ]]; then
  uninstall
  exit 0
fi

if [[ "${PRINT_LAYOUT}" -eq 1 ]]; then
  print_layout
  exit 0
fi

ensure_docker
choose_nic
choose_layout
probe_postgres
choose_postgres
if [[ "${POSTGRES_MODE}" != "dedicated" ]]; then
  apply_pgvector_package
fi
ensure_network
choose_llm
prepare_env
start_stack
create_agent
brain_test
AGENT_NAME="agent0-${INSTANCE_NUM}"
write_manifest
lan_ip="$(ip -4 -o addr show "${NIC}" | awk '{print $4}' | cut -d/ -f1 | head -n 1)"
web_port="$((50000 + INSTANCE_NUM))"
log "Open Brain install succeeded."
log "agent0-${INSTANCE_NUM} is at 172.23.88.${INSTANCE_NUM}. Its homeserver is at 172.23.89.${INSTANCE_NUM}."
log "Open the Agent Zero console in a browser: http://127.0.0.1:${web_port}/ or http://${lan_ip}:${web_port}/"
log "Open Brain is at http://${MCP_IP}:3100/mcp"
log "On kama: ip route add ${ROUTE_CIDR} via ${lan_ip}"
