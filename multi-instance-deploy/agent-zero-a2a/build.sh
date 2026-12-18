#!/usr/bin/env bash
# Build the minimal, reproducible Agent Zero A2A runtime overlay.
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
IMAGE="${A2A_IMAGE:-agent-matrix/agent-zero:v2.16-a2a-card.1}"

# Fail closed if the tested framework contract is not in this build context.
grep -q 'def get_a2a_public_url' "${HERE}/fasta2a_server.py"
grep -q 'additionalInterfaces' "${HERE}/fasta2a_server.py"
docker build --pull=false -t "${IMAGE}" "${HERE}"
docker image inspect "${IMAGE}" --format 'image={{index .RepoTags 0}} id={{.Id}}'
