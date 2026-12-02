#!/usr/bin/env bash

# Brings the OpenClaw gateway on the 0xautonomys box in line with this repo.
# Terraform re-runs this whenever it changes, so every step must be safe over a
# live host: each looks first, changes only what differs, and never restarts the
# gateway. --check changes nothing, reports what would change, and exits 1 when
# something differs:
#   ssh 0xautonomys 'sudo bash -s -- --check' < deploy.sh
# Run that way the script itself arrives on stdin, so no step may read stdin.

set -euo pipefail

case "${1:-}" in
  "") check=false ;;
  --check) check=true ;;
  *)
    echo "usage: deploy.sh [--check]" >&2
    exit 2
    ;;
esac
if [ "$(id -u)" -ne 0 ]; then
  echo "deploy.sh must run as root" >&2
  exit 2
fi

AGENT=autonomys
AGENT_UID="$(id -u "$AGENT")"
GATEWAY_UNIT="/home/$AGENT/.config/systemd/user/openclaw-gateway.service"

drift=false

# The agent can write anywhere in its home, so root never opens a file there
# itself: a symlink the agent planted would turn a root write into a write to
# any file on the box. Every read and write in that home runs as the agent.
as_agent() { sudo -H -u "$AGENT" XDG_RUNTIME_DIR="/run/user/$AGENT_UID" "$@"; }

fail() {
  echo "deploy.sh: $*" >&2
  exit 1
}

report() { printf '%-8s %s\n' "$1" "$2"; }

# The entries behind OpenClaw doctor's "Gateway service PATH includes version
# managers or package managers", matched as its 2026.5.4 check matches them.
# That check reads only the unit file, so a drop-in can't clear it.
is_version_manager_dir() {
  case "$1" in
    */.nvm/* | */.fnm/* | */.local/share/fnm/* | */.volta/* | */.asdf/* | */.n/* | \
      */.nodenv/* | */.nodebrew/* | */nvs/* | */pnpm/* | */pnpm) return 0 ;;
    *) return 1 ;;
  esac
}

# OpenClaw rewrites the unit whenever the service is installed, and adds nvm's
# directory to its PATH when NVM_DIR is set in the installing shell, as it is in
# the agent's .bashrc. This removes just those entries and leaves the rest of
# the unit as OpenClaw wrote it.
gateway_path() {
  local name="gateway service PATH"
  if ! as_agent test -f "$GATEWAY_UNIT"; then
    report skipped "$name: no $GATEWAY_UNIT"
    return
  fi

  local found
  found="$(as_agent grep -n -E '^Environment="?PATH=' "$GATEWAY_UNIT" || true)"
  if [ -z "$found" ]; then
    report ok "$name: not set"
    return
  fi
  if [ "$(wc -l <<<"$found")" -ne 1 ]; then
    fail "$name: more than one PATH line in $GATEWAY_UNIT; fix it by hand"
  fi

  local lineno="${found%%:*}" value="${found#*:Environment=}" quote=""
  if [[ $value == \"*\" ]]; then
    quote='"'
    value="${value:1:-1}"
  fi
  value="${value#PATH=}"
  if [[ $value == *[[:space:]\"\\]* ]]; then
    fail "$name: unexpected PATH line in $GATEWAY_UNIT; fix it by hand"
  fi

  local entry
  local -a entries kept=() removed=() notes=()
  IFS=: read -r -a entries <<<"$value"
  for entry in "${entries[@]}"; do
    if is_version_manager_dir "$entry"; then
      removed+=("$entry")
      if as_agent test -e "$entry"; then
        notes+=("$entry exists, so the running gateway keeps it on its PATH until it next restarts")
      fi
    else
      kept+=("$entry")
    fi
  done

  if [ ${#removed[@]} -eq 0 ]; then
    report ok "$name"
  elif $check; then
    drift=true
    report drift "$name: would remove ${removed[*]}"
  else
    local new_line
    new_line="Environment=${quote}PATH=$(
      IFS=:
      echo "${kept[*]}"
    )${quote}"
    as_agent cp -p "$GATEWAY_UNIT" "$GATEWAY_UNIT.deploy-bak"
    as_agent cp -p "$GATEWAY_UNIT" "$GATEWAY_UNIT.deploy-new"
    as_agent cat "$GATEWAY_UNIT" |
      NEW_LINE="$new_line" awk -v n="$lineno" 'NR == n { print ENVIRON["NEW_LINE"]; next } { print }' |
      as_agent tee "$GATEWAY_UNIT.deploy-new" >/dev/null
    as_agent mv -f "$GATEWAY_UNIT.deploy-new" "$GATEWAY_UNIT"
    report changed "$name: removed ${removed[*]}; previous unit kept as $GATEWAY_UNIT.deploy-bak"
  fi

  local note
  for note in "${notes[@]}"; do
    echo "         $note"
  done
}

# Asks systemd rather than remembering what this run changed, so a reload that
# failed last time is done on the next run. Reloading never restarts the gateway.
gateway_unit_loaded() {
  local name="gateway unit loaded by systemd"
  if ! as_agent test -f "$GATEWAY_UNIT"; then
    report skipped "$name: no $GATEWAY_UNIT"
    return
  fi
  if ! systemctl is-active --quiet "user@$AGENT_UID.service"; then
    report skipped "$name: $AGENT has no systemd user manager running"
    return
  fi
  if [ "$(as_agent systemctl --user show -p NeedDaemonReload --value openclaw-gateway.service)" != yes ]; then
    report ok "$name"
  elif $check; then
    drift=true
    report drift "$name: unit file changed on disk, would run daemon-reload"
  else
    as_agent systemctl --user daemon-reload
    report changed "$name: ran daemon-reload"
  fi
}

if $check; then
  echo "check only: nothing on the box will change"
fi

gateway_path
gateway_unit_loaded

if $check && $drift; then
  exit 1
fi
