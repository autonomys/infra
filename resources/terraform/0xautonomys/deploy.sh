#!/usr/bin/env bash

# Brings the 0xautonomys box in line with this repo: its swapfile, the OpenClaw
# gateway's service and the gateway's secrets in Infisical. Terraform re-runs
# this whenever it or a secret changes, so every step must be safe over a live
# host: each looks first, changes only what differs, and never restarts the
# gateway. --check changes nothing, reports what would change, and exits 1 when
# something differs:
#   ssh 0xautonomys 'sudo bash -s -- --check' < deploy.sh
# Run that way the script itself arrives on stdin, so no step may read stdin.
#
# The secret steps run only when SECRETS_DIR names the directory Terraform
# uploaded the secrets to, and the uploaded copies are removed however this ends.

set -euo pipefail

SECRETS_DIR="${SECRETS_DIR:-}"
SECRET_FILES=(agent.env auto-respawn-wallet.json google-oauth-client.json)
clear_secrets() {
  local f
  for f in "${SECRET_FILES[@]}"; do rm -f "$SECRETS_DIR/$f"; done
}
if [ -n "$SECRETS_DIR" ]; then
  trap clear_secrets EXIT
  trap 'exit 1' HUP INT TERM
fi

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
OPENCLAW="/home/$AGENT/.openclaw"
GATEWAY_UNIT="/home/$AGENT/.config/systemd/user/openclaw-gateway.service"

drift=false

# The agent can write anywhere in its home, so root never opens a file there
# itself: a symlink the agent planted would turn a root write into a write to
# any file on the box. Every read and write in that home runs as the agent.
as_agent() { sudo -H -u "$AGENT" XDG_RUNTIME_DIR="/run/user/$AGENT_UID" "$@"; }
# Same, with a umask that keeps any file or directory the command creates private.
# shellcheck disable=SC2016 # $0 and $@ belong to the agent's shell
as_agent_private() { as_agent sh -c 'umask 077 && exec "$0" "$@"' "$@"; }

fail() {
  echo "deploy.sh: $*" >&2
  exit 1
}

report() { printf '%-8s %s\n' "$1" "$2"; }

SWAPFILE=/swapfile
SWAP_SIZE=2G

# The box has no swap otherwise, and the gateway's memory peaks while its jobs
# run, so this gives the kernel room before its OOM killer picks the gateway.
# The file is built under a temporary name, so a /swapfile that exists is whole.
swap_file() {
  local name="swap" active=false listed=false
  local -a would=() did=()
  if swapon --show=NAME --noheadings | grep -qx "$SWAPFILE"; then active=true; fi
  if grep -qE "^${SWAPFILE}[[:space:]]" /etc/fstab; then listed=true; fi
  if [ ! -e "$SWAPFILE" ]; then
    would+=("create a $SWAP_SIZE $SWAPFILE")
    did+=("created a $SWAP_SIZE $SWAPFILE")
  fi
  if ! $active; then
    would+=("enable $SWAPFILE")
    did+=("enabled $SWAPFILE")
  fi
  if ! $listed; then
    would+=("add $SWAPFILE to /etc/fstab")
    did+=("added $SWAPFILE to /etc/fstab, previous kept as /etc/fstab.deploy-bak")
  fi

  if [ ${#would[@]} -eq 0 ]; then
    report ok "$name"
    return
  fi
  if $check; then
    drift=true
    report drift "$name: would $(join_comma "${would[@]}")"
    return
  fi
  if [ ! -e "$SWAPFILE" ]; then
    install -m 600 /dev/null "$SWAPFILE.deploy-new"
    # A failed fallocate keeps the space it did get, leaving the disk full.
    if ! fallocate -l "$SWAP_SIZE" "$SWAPFILE.deploy-new"; then
      rm -f "$SWAPFILE.deploy-new"
      fail "$name: could not create a $SWAP_SIZE $SWAPFILE"
    fi
    mkswap "$SWAPFILE.deploy-new" >/dev/null
    mv "$SWAPFILE.deploy-new" "$SWAPFILE"
  fi
  $active || swapon "$SWAPFILE"
  if ! $listed; then
    cp -p /etc/fstab /etc/fstab.deploy-bak
    if [ -n "$(tail -c 1 /etc/fstab)" ]; then echo >>/etc/fstab; fi
    echo "$SWAPFILE none swap sw 0 0" >>/etc/fstab
  fi
  report changed "$name: $(join_comma "${did[@]}")"
}

join_comma() {
  local out
  out="$(printf '%s, ' "$@")"
  echo "${out%, }"
}

# The entries behind OpenClaw doctor's "Gateway service PATH includes version
# managers or package managers", matched as its check matches them (the same in
# 2026.5.4 and 2026.10.34). That check reads only the unit file, so a drop-in
# can't clear it.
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
    # A unit can embed the gateway token, so its backup is private.
    as_agent install -p -m 600 "$GATEWAY_UNIT" "$GATEWAY_UNIT.deploy-bak"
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
  local needs_reload
  needs_reload="$(as_agent systemctl --user show -p NeedDaemonReload --value openclaw-gateway.service)" ||
    fail "$name: could not ask $AGENT's systemd"
  if [ "$needs_reload" = no ]; then
    report ok "$name"
  elif [ "$needs_reload" != yes ]; then
    fail "$name: systemd answered '$needs_reload' for NeedDaemonReload, not yes or no"
  elif $check; then
    drift=true
    report drift "$name: unit file changed on disk, would run daemon-reload"
  else
    as_agent systemctl --user daemon-reload
    report changed "$name: ran daemon-reload"
  fi
}

# Every uploaded secret is checked before anything on the box changes. No check
# prints a value.
validate_secrets() {
  local f
  for f in "${SECRET_FILES[@]}"; do
    [ -f "$SECRETS_DIR/$f" ] || fail "$f was not uploaded to $SECRETS_DIR"
  done
  grep -q -E '^[A-Za-z_][A-Za-z0-9_]*=' "$SECRETS_DIR/agent.env" ||
    fail "agent.env holds no KEY=value lines"
  if awk '!/^[[:space:]]*(#.*)?$/ && !/^[A-Za-z_][A-Za-z0-9_]*=/ { bad = 1 } END { exit !bad }' "$SECRETS_DIR/agent.env"; then
    fail "agent.env has a line that is not KEY=value, a comment or blank"
  fi
  # jq reads a file as a stream of documents, so -s is what catches extra content
  # after the first one.
  jq -e -s 'length == 1 and (.[0] | [.keyring.address, .keyring.encoded, .evmAddress, .evmKeystore]
    | all(type == "string" and . != ""))' "$SECRETS_DIR/auto-respawn-wallet.json" >/dev/null 2>&1 ||
    fail "auto-respawn-wallet.json is not a single JSON object with the wallet's keyring, evmAddress and evmKeystore"
  OAUTH_CLIENT_ID="$(jq -e -r -s 'select(length == 1) | .[0] | .installed // .web
    | select(.client_secret | type == "string" and . != "") | .client_id' "$SECRETS_DIR/google-oauth-client.json" 2>/dev/null)" ||
    fail "google-oauth-client.json is not a single JSON object with a client_id and client_secret under installed or web"
  [[ $OAUTH_CLIENT_ID =~ ^[0-9]+-[a-z0-9]+\.apps\.googleusercontent\.com$ ]] ||
    fail "google-oauth-client.json holds no Google OAuth client ID"
}

# Root reads the uploaded copy in the deploy user's own directory, and the agent
# writes it into its home, keeping the file it replaces. A file whose content
# already matches is only set back to mode 600. Sets secret_state.
install_secret() {
  local name="$1" staged="$SECRETS_DIR/$2" dest="$3" verb=replace mode
  if as_agent test -f "$dest" && as_agent cat "$dest" | cmp -s - "$staged"; then
    mode="$(as_agent stat -L -c %a "$dest")"
    if [ "$mode" = 600 ]; then
      secret_state=ok
      report ok "$name"
    elif $check; then
      secret_state=mode
      drift=true
      report drift "$name: mode is $mode, would set 600"
    else
      as_agent chmod 600 "$dest"
      secret_state=mode
      report changed "$name: mode was $mode, set 600"
    fi
    return
  fi
  as_agent test -f "$dest" || verb=create
  if $check; then
    secret_state=drift
    drift=true
    report drift "$name: would $verb $dest"
    return
  fi
  as_agent_private mkdir -p "$(dirname "$dest")"
  if [ $verb = replace ]; then
    as_agent install -p -m 600 "$dest" "$dest.deploy-bak"
  fi
  as_agent rm -f "$dest.deploy-new"
  as_agent_private tee "$dest.deploy-new" <"$staged" >/dev/null
  as_agent mv -f "$dest.deploy-new" "$dest"
  secret_state=changed
  if [ $verb = replace ]; then
    report changed "$name: replaced $dest; previous kept as $dest.deploy-bak"
  else
    report changed "$name: created $dest"
  fi
}

# Names the keys that differ between the box's .env ($2) and the upload ($1),
# never their values.
env_key_changes() {
  {
    printf '\001old\n'
    as_agent cat "$2" 2>/dev/null || true
    printf '\n\001new\n'
    cat "$1"
  } | awk '
    $0 == "\001old" { side = "old"; next }
    $0 == "\001new" { side = "new"; next }
    /^[A-Za-z_][A-Za-z0-9_]*=/ {
      k = substr($0, 1, index($0, "=") - 1)
      v = substr($0, index($0, "=") + 1)
      if (side == "old") { old[k] = v; next }
      seen[k] = 1
      if (!(k in old)) print "added " k
      else if (old[k] != v) print "changed " k
    }
    END { for (k in old) if (!(k in seen)) print "removed " k }' | sort -u
}

agent_env() {
  local dest="$OPENCLAW/.env" changes
  changes="$(env_key_changes "$SECRETS_DIR/agent.env" "$dest")"
  install_secret "agent .env" agent.env "$dest"
  case $secret_state in ok | mode) return ;; esac
  local line
  while read -r line; do
    if [ -n "$line" ]; then echo "         $line"; fi
  done <<<"$changes"
  echo "         the gateway reads .env when it starts, so this applies at its next restart"
  if grep -q '^removed ' <<<"$changes"; then
    echo "         a removed key stays set if $OPENCLAW/gateway.systemd.env still holds it, until the next openclaw gateway install"
  fi
}

if $check; then
  echo "check only: nothing on the box will change"
fi

if [ -n "$SECRETS_DIR" ]; then
  validate_secrets
fi

# The secrets go first, so a step that fails can't keep them from the box.
if [ -n "$SECRETS_DIR" ]; then
  agent_env
  install_secret "auto-respawn wallet" auto-respawn-wallet.json "$OPENCLAW/auto-respawn/wallets/0xautonomys.json"
  install_secret "Google OAuth client" google-oauth-client.json "$OPENCLAW/credentials/client_secret_$OAUTH_CLIENT_ID.json"
else
  report skipped "secrets: no SECRETS_DIR, so .env, the wallet and the OAuth client were not compared"
fi

swap_file
gateway_path
gateway_unit_loaded

if $check && $drift; then
  exit 1
fi
