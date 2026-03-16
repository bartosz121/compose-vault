#!/usr/bin/env bash

set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

VAULT_IMAGE="${VAULT_IMAGE:-hashicorp/vault:1.19}"
VAULT_PORT="${VAULT_PORT:-18200}"
VAULT_TOKEN="${VAULT_TOKEN:-compose-vault-smoke-token}"
VAULT_CONTAINER_NAME="${VAULT_CONTAINER_NAME:-compose-vault-smoke-${RANDOM}-${RANDOM}}"
VAULT_STARTUP_TIMEOUT_SECONDS="${VAULT_STARTUP_TIMEOUT_SECONDS:-30}"

SMOKE_INPUT="${REPO_ROOT}/smoke_test/compose.yaml"
SMOKE_EXPECTED="${REPO_ROOT}/smoke_test/expected.yaml"
TMP_DIR="$(mktemp -d)"
RENDERED_OUTPUT="${TMP_DIR}/rendered.yaml"
GOCACHE_DIR="${TMP_DIR}/gocache"

cleanup() {
  docker rm -f "${VAULT_CONTAINER_NAME}" >/dev/null 2>&1 || true
  rm -rf "${TMP_DIR}"
}

require_command() {
  if ! command -v "$1" >/dev/null 2>&1; then
    printf 'missing required command: %s\n' "$1" >&2
    exit 1
  fi
}

wait_for_vault() {
  local elapsed=0

  while ! docker exec \
    -e VAULT_ADDR="http://127.0.0.1:8200" \
    -e VAULT_TOKEN="${VAULT_TOKEN}" \
    "${VAULT_CONTAINER_NAME}" \
    vault status >/dev/null 2>&1; do
    if (( elapsed >= VAULT_STARTUP_TIMEOUT_SECONDS )); then
      printf 'vault did not become ready within %ss\n' "${VAULT_STARTUP_TIMEOUT_SECONDS}" >&2
      docker logs "${VAULT_CONTAINER_NAME}" >&2 || true
      exit 1
    fi

    sleep 1
    ((elapsed+=1))
  done
}

seed_secrets() {
  curl --silent --show-error --fail \
    --request POST \
    --header "X-Vault-Token: ${VAULT_TOKEN}" \
    --header "Content-Type: application/json" \
    --data '{"data":{"username":"appuser","password":"apppassword","database":"composevault","port":5432,"ratio":3.14,"enabled":true}}' \
    "http://127.0.0.1:${VAULT_PORT}/v1/secret/data/smoke/app" >/dev/null

  curl --silent --show-error --fail \
    --request POST \
    --header "X-Vault-Token: ${VAULT_TOKEN}" \
    --header "Content-Type: application/json" \
    --data '{"data":{"base_url":"https://example.internal","api_key":"smoke-api-key"}}' \
    "http://127.0.0.1:${VAULT_PORT}/v1/secret/data/smoke/api" >/dev/null
}

trap cleanup EXIT

mkdir -p "${GOCACHE_DIR}"

require_command docker
require_command go
require_command diff
require_command curl

if ! docker info >/dev/null 2>&1; then
  printf 'docker daemon is not available\n' >&2
  exit 1
fi

if ! docker compose version >/dev/null 2>&1; then
  printf 'docker compose is not available\n' >&2
  exit 1
fi

if ! [ -f "${SMOKE_INPUT}" ] || ! [ -f "${SMOKE_EXPECTED}" ]; then
  printf 'smoke test fixtures are missing\n' >&2
  exit 1
fi

if docker ps -a --format '{{.Names}}' | grep -Fx "${VAULT_CONTAINER_NAME}" >/dev/null 2>&1; then
  printf 'vault container name already exists: %s\n' "${VAULT_CONTAINER_NAME}" >&2
  exit 1
fi

printf 'starting vault dev container %s on port %s\n' "${VAULT_CONTAINER_NAME}" "${VAULT_PORT}"
docker run \
  --detach \
  --cap-add=IPC_LOCK \
  --publish "${VAULT_PORT}:8200" \
  --env VAULT_DEV_ROOT_TOKEN_ID="${VAULT_TOKEN}" \
  --env VAULT_DEV_LISTEN_ADDRESS="0.0.0.0:8200" \
  --name "${VAULT_CONTAINER_NAME}" \
  "${VAULT_IMAGE}" \
  server -dev >/dev/null

printf 'waiting for vault readiness\n'
wait_for_vault

printf 'seeding smoke test secrets\n'
seed_secrets

printf 'rendering compose file with compose-vault\n'
(
  cd "${REPO_ROOT}"
  GOCACHE="${GOCACHE:-${GOCACHE_DIR}}" \
  VAULT_ADDR="http://127.0.0.1:${VAULT_PORT}" \
  VAULT_TOKEN="${VAULT_TOKEN}" \
  go run ./cmd/main.go render "${SMOKE_INPUT}" >"${RENDERED_OUTPUT}"
)

printf 'rendered compose output:\n'
cat "${RENDERED_OUTPUT}"
printf '\n'

printf 'comparing rendered output against expected fixture\n'
diff -u "${SMOKE_EXPECTED}" "${RENDERED_OUTPUT}"

printf 'validating rendered compose with docker compose config\n'
docker compose -f "${RENDERED_OUTPUT}" config >/dev/null

printf 'smoke test passed\n'
