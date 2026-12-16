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

PLAN_FILE="$RESOURCES_PATH/$PROJECT/$PROJECT.tfplan"
# Hashes of the plan file and of the secret files it was made with
PLAN_RECORD="$RESOURCES_PATH/$PROJECT/.planned-secrets"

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
  ["telemetry"]=""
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
  echo "       ${RESOURCES_PATH}/${SCRIPT_NAME} <project> plan [terraform plan options]"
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

# A file missing from the record counts as new and gets stored, so a failed write
# must leave the old record in place rather than a partial one.
function save_sync_record() {
  local file lines=""
  for file in "${!SYNCED_HASHES[@]}"; do
    lines+="${SYNCED_HASHES[$file]} $file"$'\n'
  done
  printf '%s' "$lines" > "$SYNC_RECORD.new" && mv -f "$SYNC_RECORD.new" "$SYNC_RECORD"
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

# download infisical's secret files to the given directory
function download_secrets() {
  docker run -q --pull always --rm \
    -v "$1:/data" \
    ghcr.io/autonomys/infra/node-utils:latest \
    infisical-fetch \
      --client-id "$INFISICAL_CLIENT_ID" \
      --client-secret "$INFISICAL_CLIENT_SECRET" \
      --project-id "$INFISICAL_INFRA_PROJECT_ID" \
      --path "/$PROJECT" 2>&1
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

  download_secrets "$staging" || return 1

  load_sync_record
  shopt -s dotglob nullglob
  for fetched in "$staging"/*; do
    hash=$(hash_file "$fetched") || return 1
    cp -f "$fetched" "$RESOURCES_PATH/$PROJECT/" || return 1
    SYNCED_HASHES["$(basename "$fetched")"]=$hash
  done
  save_sync_record
)

# compare the local secret files with infisical's, without changing either
# Fails if terraform would use a secret that has since changed in infisical.
# Otherwise prints what to know about the secrets it uses.
function check_secrets() (
  files="${VALID_PROJECTS[$PROJECT]}"
  if [[ -z "$files" ]]; then
    return 0
  fi

  staging=$(mktemp -d "$SYNC_RECORD.XXXXXX") || return 1
  trap 'rm -rf "$staging"' EXIT

  if ! output=$(download_secrets "$staging"); then
    echo "$output" >&2
    echo "WARNING: secrets for project $PROJECT could not be compared with Infisical, so this $ACTION may use outdated ones."
    return 0
  fi

  next_step=$ACTION
  if [[ "$ACTION" == apply ]]; then
    next_step=plan
  fi
  has_record=true
  SYNCED_HASHES=()
  load_sync_record || has_record=false
  outdated=() conflicting=() edited=() unknown=() removed=() not_in_infisical=()
  IFS=',' read -ra file_list <<< "$files"
  for f in "${file_list[@]}"; do
    local_file="$RESOURCES_PATH/$PROJECT/$f"
    recorded_hash=${SYNCED_HASHES[$f]}
    if [[ ! -f "$staging/$f" ]]; then
      if [[ ! -f "$local_file" ]]; then
        unset "SYNCED_HASHES[$f]"
      elif [[ -n "$recorded_hash" ]]; then
        removed+=("$f")
      else
        not_in_infisical+=("$f")
      fi
      continue
    fi
    if [[ ! -f "$local_file" ]]; then
      outdated+=("$f")
      continue
    fi
    local_hash=$(hash_file "$local_file") || return 1
    remote_hash=$(hash_file "$staging/$f") || return 1
    if [[ "$local_hash" == "$remote_hash" ]]; then
      SYNCED_HASHES["$f"]=$local_hash
    elif [[ "$has_record" == false ]]; then
      unknown+=("$f")
    elif [[ "$local_hash" == "$recorded_hash" ]]; then
      outdated+=("$f")
    elif [[ "$remote_hash" == "$recorded_hash" ]]; then
      edited+=("$f")
    else
      conflicting+=("$f")
    fi
  done

  if [[ ${#outdated[@]} -gt 0 || ${#conflicting[@]} -gt 0 || ${#removed[@]} -gt 0 ]]; then
    possible_edits=("${edited[@]}" "${conflicting[@]}" "${unknown[@]}")
    {
      echo "ERROR: cannot $ACTION, because secrets for project $PROJECT are out of date."
      [[ ${#outdated[@]} -gt 0 ]] && echo "Changed in Infisical since the last fetch, or missing here: ${outdated[*]}"
      [[ ${#conflicting[@]} -gt 0 ]] && echo "Changed both here and in Infisical: ${conflicting[*]}"
      if [[ ${#outdated[@]} -gt 0 || ${#conflicting[@]} -gt 0 ]]; then
        echo "Run '$SCRIPT_NAME $PROJECT fetch-secrets', which replaces the local files, then $next_step again."
        [[ ${#possible_edits[@]} -gt 0 ]] && echo "The fetch discards any local edits to these, so save them first: ${possible_edits[*]}"
      fi
      if [[ ${#removed[@]} -gt 0 ]]; then
        echo "Removed from Infisical, but still here: ${removed[*]}"
        echo "Delete the local copy, or put it back with '$SCRIPT_NAME $PROJECT store-secrets', which overwrites Infisical with every local file."
      fi
    } >&2
    return 1
  fi

  # With no record yet, a partial one would make apply store the unknown files as new
  if [[ ${#unknown[@]} -eq 0 ]]; then
    save_sync_record || return 1
  else
    echo "WARNING: using secrets that differ from Infisical's: ${unknown[*]}"
    echo "This checkout has no record of its last fetch, so they may be local edits or outdated copies."
    echo "To use Infisical's, run '$SCRIPT_NAME $PROJECT fetch-secrets', which replaces the local files, then $next_step again."
  fi
  if [[ ${#edited[@]} -gt 0 ]]; then
    echo "Using local edits to: ${edited[*]}"
  fi
  if [[ ${#not_in_infisical[@]} -gt 0 ]]; then
    echo "Using files that are not in Infisical: ${not_in_infisical[*]}"
  fi
)

function hash_local_secrets() {
  local file_list f hash
  IFS=',' read -ra file_list <<< "${VALID_PROJECTS[$PROJECT]}"
  for f in "${file_list[@]}"; do
    hash=missing
    if [[ -f "$RESOURCES_PATH/$PROJECT/$f" ]]; then
      hash=$(hash_file "$RESOURCES_PATH/$PROJECT/$f") || return 1
    fi
    echo "$hash $f"
  done
}

# print the secret files that differ from those the plan was made with
function secrets_changed_since_plan() {
  local current line changed=()
  current=$(hash_local_secrets) || return 1
  while read -r line; do
    if [[ -n "$line" ]] && ! grep -qxF -- "$line" "$PLAN_RECORD"; then
      changed+=("${line#* }")
    fi
  done <<< "$current"
  echo "${changed[*]}"
}

function check_plan() {
  local plan_hash changed
  if [[ ! -f "$PLAN_FILE" ]]; then
    echo "ERROR: project $PROJECT has no plan to apply. Run '$SCRIPT_NAME $PROJECT plan' first." >&2
    return 1
  fi
  plan_hash=$(hash_file "$PLAN_FILE") || return 1
  if ! grep -qxF -- "$plan_hash $PROJECT.tfplan" "$PLAN_RECORD" 2>/dev/null; then
    echo "ERROR: not applying, because this plan was made by terraform directly or by an older $SCRIPT_NAME, so its secrets were not checked." >&2
    echo "Run '$SCRIPT_NAME $PROJECT plan' again. It takes terraform plan options such as -target." >&2
    return 1
  fi
  changed=$(secrets_changed_since_plan) || return 1
  if [[ -n "$changed" ]]; then
    echo "ERROR: not applying, because these secrets changed after the plan was made: $changed" >&2
    echo "Run '$SCRIPT_NAME $PROJECT plan' again." >&2
    return 1
  fi
}

if [ -z "$PROJECT" ] || [ -z "$ACTION" ]; then
  show_help
fi

# Validate required envs
validate_envs

# Validate project
validate_project "$PROJECT"

validate_action "$ACTION"

if [[ $# -gt 2 && "$ACTION" != "plan" ]]; then
  echo "Only plan takes terraform options, not $ACTION: ${*:3}"
  show_help
fi

case "$ACTION" in
  init)
    echo "Initializing terraform for project: $PROJECT"
    fetch_secrets && \
    terraform -chdir="$RESOURCES_PATH/$PROJECT" init
    ;;
  plan)
    echo "Planning terraform deployment for project: $PROJECT"
    rm -f "$PLAN_FILE" "$PLAN_RECORD" || exit 1
    secret_notes=$(check_secrets) || exit 1
    planned_secrets=$(hash_local_secrets) || exit 1
    terraform -chdir="$RESOURCES_PATH/$PROJECT" plan "${@:3}" -out="$PLAN_FILE"
    plan_status=$?
    # With -detailed-exitcode, 2 is a successful plan that has changes
    if [[ "$plan_status" -eq 0 || "$plan_status" -eq 2 ]]; then
      plan_hash=$(hash_file "$PLAN_FILE") || exit 1
      printf '%s\n' "$plan_hash $PROJECT.tfplan" "$planned_secrets" > "$PLAN_RECORD" || exit 1
    fi
    if [[ -n "$secret_notes" ]]; then
      echo "$secret_notes" >&2
    fi
    exit "$plan_status"
    ;;
  apply)
    echo "Applying terraform deployment for project: $PROJECT"
    check_plan || exit 1
    secret_notes=$(check_secrets) || exit 1
    terraform -chdir="$RESOURCES_PATH/$PROJECT" apply "$PLAN_FILE"
    apply_status=$?
    if [[ -n "$secret_notes" ]]; then
      echo "$secret_notes" >&2
    fi
    if [[ "$apply_status" -ne 0 ]]; then
      exit "$apply_status"
    fi
    changed=$(secrets_changed_since_plan) || exit 1
    if [[ -n "$changed" ]]; then
      echo "ERROR: applied, but secrets were NOT stored to Infisical, because these changed during the apply: $changed" >&2
      echo "Plan and apply again to deploy and store them." >&2
      exit 1
    fi
    store_edited_secrets
    ;;
  upgrade)
    echo "Upgrading terraform providers for project: $PROJECT"
    fetch_secrets && \
    terraform -chdir="$RESOURCES_PATH/$PROJECT" init -upgrade
    ;;
  destroy)
    echo "Destroying terraform deployment for project: $PROJECT"
    check_secrets >&2 || exit 1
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
