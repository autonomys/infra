#!/usr/bin/env bash

# Require bash 4.0+
if ((BASH_VERSINFO[0] < 4)); then
  echo "This script requires Bash 4.0 or higher. Current version: $BASH_VERSION"
  exit 1
fi

# fetch the resources path
RESOURCES_PATH="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SCRIPT_NAME="$(basename "${BASH_SOURCE[0]}")"

# Ensure we have 2 arguments
PROJECT=$1
ACTION=$2

# Hash of each secret file as it was when last fetched from or stored to infisical
SYNC_RECORD="$RESOURCES_PATH/$PROJECT/.synced-secrets"
declare -A SYNCED_HASHES

# Allowed projects as a map with their secrets to fetch and store from infisical (requires bash 4+ with associative arrays)
declare -A VALID_PROJECTS
VALID_PROJECTS=(
  ["chronos"]="config.toml,common.auto.tfvars"
  ["dns"]="proxied.json"
  ["devnet"]="config.toml,common.auto.tfvars"
  ["mainnet-domains"]="config.toml,common.auto.tfvars"
  ["mainnet-foundation"]="config.toml,common.auto.tfvars"
  ["mainnet-consensus"]="config.toml,common.auto.tfvars"
  ["chronos-chain-alerter"]="common.auto.tfvars"
  ["mainnet-chain-alerter"]="common.auto.tfvars"
  ["mainnet-reward-distributor"]="common.auto.tfvars"
  ["chronos-chain-indexer"]="common.auto.tfvars"
  ["mainnet-chain-indexer"]="common.auto.tfvars"
  ["telemetry"]="common.auto.tfvars"
  ["monitoring"]="common.auto.tfvars"
  ["host-agents"]="common.auto.tfvars"
  ["auto-drive-production"]="auth.auto.tfvars"
  ["auto-drive-staging"]="common.auto.tfvars,services.auto.tfvars,gateway.auto.tfvars,backend.auto.tfvars,auth.auto.tfvars,private.auto.tfvars"
  ["0xautonomys"]=""
)

# Allowed actions
VALID_ACTIONS=("init" "upgrade" "plan" "apply" "destroy" "store-secrets" "fetch-secrets" "output")

function show_help() {
  echo "Usage: ${RESOURCES_PATH}/${SCRIPT_NAME} <project> <action>"
  echo "Valid projects:"
  for proj in "${!VALID_PROJECTS[@]}"; do
    echo "  - $proj"
  done | sort
  echo "Valid actions:"
  for act in "${VALID_ACTIONS[@]}"; do
    echo "  - $act"
  done
  echo "Required environment variables:"
  echo "  - INFISICAL_CLIENT_ID"
  echo "  - INFISICAL_CLIENT_SECRET"
  echo "  - INFISICAL_INFRA_PROJECT_ID"
  exit 1
}

# Validate required environment variables
function validate_envs() {
  local missing=0
  if [[ -z "$INFISICAL_CLIENT_ID" ]]; then
    echo "Missing INFISICAL_CLIENT_ID"
    missing=1
  fi
  if [[ -z "$INFISICAL_CLIENT_SECRET" ]]; then
    echo "Missing INFISICAL_CLIENT_SECRET"
    missing=1
  fi
  if [[ -z "$INFISICAL_INFRA_PROJECT_ID" ]]; then
    echo "Missing INFISICAL_INFRA_PROJECT_ID"
    missing=1
  fi

  if [[ $missing -eq 1 ]]; then
    echo
    show_help
  fi
}

function validate_project() {
  local input=$1
  if [[ -n "${VALID_PROJECTS[$input]+set}" ]]; then
    return 0
  fi

  echo "Invalid project: $input"
  show_help
}

function validate_action() {
  local input=$1
  for a in "${VALID_ACTIONS[@]}"; do
    if [[ "$a" == "$input" ]]; then
      return 0
    fi
  done
  echo "Invalid action: $input"
  show_help
}

function load_sync_record() {
  [[ -f "$SYNC_RECORD" ]] || return 1
  local hash file
  while read -r hash file; do
    SYNCED_HASHES["$file"]=$hash
  done < "$SYNC_RECORD"
}

function save_sync_record() {
  local file
  for file in "${!SYNCED_HASHES[@]}"; do
    echo "${SYNCED_HASHES[$file]} $file"
  done > "$SYNC_RECORD"
}

function hash_file() {
  git hash-object --no-filters -- "$1"
}

# store the given files to infisical
function store_files() {
  local file_args=() f hash
  for f in "$@"; do
    hash=$(hash_file "$RESOURCES_PATH/$PROJECT/$f") || return 1
    SYNCED_HASHES["$f"]=$hash
    file_args+=(--file "$f")
  done

  docker run -q --pull always --rm \
    -v "$RESOURCES_PATH/$PROJECT:/data" \
    ghcr.io/autonomys/infra/node-utils:latest \
    infisical-store \
      --client-id "$INFISICAL_CLIENT_ID" \
      --client-secret "$INFISICAL_CLIENT_SECRET" \
      --project-id "$INFISICAL_INFRA_PROJECT_ID" \
      --path "/$PROJECT" \
      "${file_args[@]}" && \
  save_sync_record
}

# store every secret file to infisical, edited or not
function store_secrets() {
  local files="${VALID_PROJECTS[$PROJECT]}"
  if [[ -z "$files" ]]; then
    echo "No secrets to store for project: $PROJECT"
    return 0
  fi
  echo "Storing secrets for project: $PROJECT"
  local file_list
  IFS=',' read -ra file_list <<< "$files"
  load_sync_record
  store_files "${file_list[@]}"
}

# store only the secret files edited since they were last fetched or stored, so
# that a stale checkout cannot overwrite a secret rotated in infisical
function store_edited_secrets() {
  local files="${VALID_PROJECTS[$PROJECT]}"
  if [[ -z "$files" ]]; then
    echo "No secrets to store for project: $PROJECT"
    return 0
  fi
  if ! load_sync_record; then
    cat >&2 <<EOF
WARNING: secrets for project $PROJECT were NOT stored to Infisical.
This checkout has no record of its last fetch, so local edits cannot be told from outdated copies.
  - No local edits: run '$SCRIPT_NAME $PROJECT fetch-secrets', which replaces the local files.
  - Local edits: run '$SCRIPT_NAME $PROJECT store-secrets', which overwrites Infisical with every local file.
EOF
    return 0
  fi

  local file_list edited=() f hash
  IFS=',' read -ra file_list <<< "$files"
  for f in "${file_list[@]}"; do
    if [[ ! -f "$RESOURCES_PATH/$PROJECT/$f" ]]; then
      echo "Not storing $f: no local file"
      continue
    fi
    hash=$(hash_file "$RESOURCES_PATH/$PROJECT/$f") || return 1
    if [[ "$hash" != "${SYNCED_HASHES[$f]}" ]]; then
      edited+=("$f")
    fi
  done

  if [[ ${#edited[@]} -eq 0 ]]; then
    echo "No edited secrets to store for project: $PROJECT"
    return 0
  fi
  echo "Storing edited secrets for project $PROJECT: ${edited[*]}"
  store_files "${edited[@]}"
}

# fetch secrets from infisical
# The fetch goes to a staging directory because only files infisical returned may
# be recorded: a local file it does not have yet must still count as new.
function fetch_secrets() (
  if [[ -z "${VALID_PROJECTS[$PROJECT]}" ]]; then
    echo "No secrets to fetch for project: $PROJECT"
    return 0
  fi
  echo "Fetching secrets for project: $PROJECT"

  staging=$(mktemp -d "$SYNC_RECORD.XXXXXX") || return 1
  trap 'rm -rf "$staging"' EXIT

  docker run -q --pull always --rm \
    -v "$staging:/data" \
    ghcr.io/autonomys/infra/node-utils:latest \
    infisical-fetch \
      --client-id "$INFISICAL_CLIENT_ID" \
      --client-secret "$INFISICAL_CLIENT_SECRET" \
      --project-id "$INFISICAL_INFRA_PROJECT_ID" \
      --path "/$PROJECT" 2>&1 || return 1

  load_sync_record
  shopt -s dotglob nullglob
  for fetched in "$staging"/*; do
    hash=$(hash_file "$fetched") || return 1
    cp -f "$fetched" "$RESOURCES_PATH/$PROJECT/" || return 1
    SYNCED_HASHES["$(basename "$fetched")"]=$hash
  done
  save_sync_record
)

if [ -z "$PROJECT" ] || [ -z "$ACTION" ]; then
  show_help
fi

# Validate required envs
validate_envs

# Validate project
validate_project "$PROJECT"

validate_action "$ACTION"

case "$ACTION" in
  init)
    echo "Initializing terraform for project: $PROJECT"
    fetch_secrets && \
    terraform -chdir="$RESOURCES_PATH/$PROJECT" init
    ;;
  plan)
    echo "Planning terraform deployment for project: $PROJECT"
    terraform -chdir="$RESOURCES_PATH/$PROJECT" plan -out="$RESOURCES_PATH/$PROJECT/$PROJECT.tfplan"
    ;;
  apply)
    echo "Applying terraform deployment for project: $PROJECT"
    terraform -chdir="$RESOURCES_PATH/$PROJECT" apply "$RESOURCES_PATH/$PROJECT/$PROJECT.tfplan" && \
    store_edited_secrets
    ;;
  upgrade)
    echo "Upgrading terraform providers for project: $PROJECT"
    fetch_secrets && \
    terraform -chdir="$RESOURCES_PATH/$PROJECT" init -upgrade
    ;;
  destroy)
    echo "Destroying terraform deployment for project: $PROJECT"
    terraform -chdir="$RESOURCES_PATH/$PROJECT" destroy && \
    store_edited_secrets
    ;;
  output)
    terraform -chdir="$RESOURCES_PATH/$PROJECT" output
    ;;
  store-secrets)
    store_secrets
    ;;
  fetch-secrets)
    fetch_secrets
    ;;
esac
