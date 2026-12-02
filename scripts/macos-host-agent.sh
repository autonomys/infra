#!/bin/bash

# Installs the host agent on a macOS host as native launchd daemons: the same
# vmagent, node_exporter and smartctl_exporter that modules/host-agent runs in
# Docker on the Linux fleet, and Grafana Alloy sending the agent's logs and SSH,
# sudo and login events to Loki. scripts/macos-host-agent.md describes how to
# run it.
#
#   sudo bash macos-host-agent.sh install --name NAME [--new-credential]
#   sudo bash macos-host-agent.sh status
#
# install is safe to re-run. It asks for the fleet's write credential the first
# time, or again with --new-credential. Written for /bin/bash 3.2, which macOS
# ships, and Apple silicon.

set -euo pipefail
export PATH=/usr/bin:/bin:/usr/sbin:/sbin LC_ALL=C

PREFIX=/usr/local/autonomys/host-agent
BIN=$PREFIX/bin
ETC=$PREFIX/etc
TEXTFILES=$PREFIX/textfiles
CREDENTIALS=$PREFIX/credentials
LOG_DIR=/var/log/autonomys
NEWSYSLOG_CONF=/etc/newsyslog.d/xyz.autonomys.host-agent.conf
AGENT_USER=_hostagent
VMETRICS_URL=https://vmetrics.subspace.network/api/v1/write
LOKI_URL=https://logging.subspace.network/loki/api/v1/push
MANAGED="Managed by scripts/macos-host-agent.sh in autonomys/infra."
LABELS="xyz.autonomys.node-exporter xyz.autonomys.smartctl-exporter xyz.autonomys.vmagent xyz.autonomys.alloy xyz.autonomys.auth-log"
# Only what these programs log themselves: the libraries and activity tracing
# under them add over ten times as many lines per login
AUTH_PREDICATE='eventType == "logEvent" AND (senderImagePath ENDSWITH "/sshd-session" OR senderImagePath ENDSWITH "/sshd-auth" OR senderImagePath ENDSWITH "/sshd" OR senderImagePath ENDSWITH "/sudo" OR senderImagePath ENDSWITH "/su" OR senderImagePath ENDSWITH "/login")'

# Apple silicon builds, pinned to the SHA-256 each project publishes. The
# versions match local.images in resources/terraform/host-agents.
NODE_EXPORTER_VERSION=1.12.1
NODE_EXPORTER_URL=https://github.com/prometheus/node_exporter/releases/download/v1.12.1/node_exporter-1.12.1.darwin-arm64.tar.gz
NODE_EXPORTER_SHA256=35b246a34af55a8f0c3f11067f17aecf9836cfd4689bde364776b3a4ad3a84d6
VMAGENT_VERSION=v1.155.0
VMUTILS_URL=https://github.com/VictoriaMetrics/VictoriaMetrics/releases/download/v1.155.0/vmutils-darwin-arm64-v1.155.0.tar.gz
VMUTILS_SHA256=30c316c0bfb840962a8b878a451acf6dcdae50294543b3a829d54ca0bb6674e1
SMARTCTL_EXPORTER_VERSION=0.15.0
SMARTCTL_EXPORTER_URL=https://github.com/prometheus-community/smartctl_exporter/releases/download/v0.15.0/smartctl_exporter-0.15.0.darwin-arm64.tar.gz
SMARTCTL_EXPORTER_SHA256=513345e9075a65dabad8b3de3e65e612c37024adfe10267d828fcaf22c12799b
ALLOY_VERSION=v1.22.0
ALLOY_URL=https://github.com/grafana/alloy/releases/download/v1.22.0/alloy-darwin-arm64.zip
ALLOY_SHA256=f7d758226b3c6d3dc05623c2f805ae1c7910b8caa5ab6790c9234d663161b071
# smartmontools publishes only an MD5 beside its package. This SHA-256 is of a
# download whose MD5 matched theirs (414d905b7a6c6ea8861d4e6f7fa14c1c).
SMARTMONTOOLS_VERSION=7.5
SMARTMONTOOLS_URL=https://github.com/smartmontools/smartmontools/releases/download/RELEASE_7_5/smartmontools-7.5.dmg
SMARTMONTOOLS_SHA256=4aa176c161612488f3db053fdf3eee47bbc5178c8fe46afb2002d8dbdf563cc5

die() {
  echo "ERROR: $*" >&2
  exit 1
}

usage() {
  cat >&2 <<'EOF'
Usage:
  sudo bash macos-host-agent.sh install --name NAME [--new-credential]
  sudo bash macos-host-agent.sh status
EOF
  exit 2
}

fetch() {
  local file=$work/$1 url=$2 sha256=$3
  echo "    downloading $url"
  curl -fsSL --proto '=https' --retry 3 -o "$file" "$url"
  echo "$sha256  $file" | shasum -a 256 -c --status || die "$url does not match its pinned SHA-256."
}

# has_version TEXT COMMAND...: whether the command's output contains TEXT
has_version() {
  local text=$1 output
  shift
  output=$("$@" 2>&1 || true)
  grep -qF -- "$text" <<<"$output"
}

smartctl_path() {
  local p
  for p in /usr/local/sbin/smartctl /usr/local/bin/smartctl; do
    if [ -x "$p" ]; then
      echo "$p"
      return 0
    fi
  done
  return 1
}

ensure_agent_user() {
  if dscl . -read "/Users/$AGENT_USER" UniqueID >/dev/null 2>&1; then
    return 0
  fi
  echo "==> Service account $AGENT_USER"
  local id=400
  while [ -n "$(dscl . -search /Users UniqueID "$id")" ] || [ -n "$(dscl . -search /Groups PrimaryGroupID "$id")" ]; do
    id=$((id + 1))
    [ "$id" -lt 500 ] || die "No free ID between 400 and 499 for $AGENT_USER."
  done
  dscl . -create "/Groups/$AGENT_USER" PrimaryGroupID "$id"
  dscl . -create "/Groups/$AGENT_USER" RealName "Autonomys host agent"
  dscl . -create "/Groups/$AGENT_USER" Password '*'
  dscl . -create "/Users/$AGENT_USER" UniqueID "$id"
  dscl . -create "/Users/$AGENT_USER" PrimaryGroupID "$id"
  dscl . -create "/Users/$AGENT_USER" UserShell /usr/bin/false
  dscl . -create "/Users/$AGENT_USER" NFSHomeDirectory /var/empty
  dscl . -create "/Users/$AGENT_USER" RealName "Autonomys host agent"
  dscl . -create "/Users/$AGENT_USER" Password '*'
  dscl . -create "/Users/$AGENT_USER" IsHidden 1
}

ensure_credential() {
  install -d -o "$AGENT_USER" -g "$AGENT_USER" -m 700 "$CREDENTIALS"
  if [ "$new_credential" = 0 ] && [ -s "$CREDENTIALS/vmetrics-username" ] && [ -s "$CREDENTIALS/vmetrics-password" ]; then
    return 0
  fi
  echo "==> The fleet's vmetrics write credential (vmetrics_fleet_username and"
  echo "    vmetrics_fleet_password in the host-agents tfvars in Infisical)"
  local username password
  read -r -p "    username: " username
  read -r -s -p "    password: " password
  echo
  if [ -z "$username" ] || [ -z "$password" ]; then
    die "Both the username and the password are needed."
  fi
  (
    umask 077
    printf '%s' "$username" >"$CREDENTIALS/vmetrics-username"
    printf '%s' "$password" >"$CREDENTIALS/vmetrics-password"
  )
  chown "$AGENT_USER:$AGENT_USER" "$CREDENTIALS/vmetrics-username" "$CREDENTIALS/vmetrics-password"
  chmod 400 "$CREDENTIALS/vmetrics-username" "$CREDENTIALS/vmetrics-password"
}

install_binaries() {
  echo "==> Binaries in $BIN"
  install -d -o root -g wheel -m 755 "$PREFIX" "$BIN"
  local smartctl pkg

  if ! has_version "version $NODE_EXPORTER_VERSION " "$BIN/node_exporter" --version; then
    fetch node_exporter.tar.gz "$NODE_EXPORTER_URL" "$NODE_EXPORTER_SHA256"
    tar -xzf "$work/node_exporter.tar.gz" -C "$work"
    install -o root -g wheel -m 755 "$work/node_exporter-$NODE_EXPORTER_VERSION.darwin-arm64/node_exporter" "$BIN/node_exporter"
  fi

  if ! has_version "-tags-$VMAGENT_VERSION-" "$BIN/vmagent" -version; then
    fetch vmutils.tar.gz "$VMUTILS_URL" "$VMUTILS_SHA256"
    tar -xzf "$work/vmutils.tar.gz" -C "$work" vmagent-prod
    install -o root -g wheel -m 755 "$work/vmagent-prod" "$BIN/vmagent"
  fi

  if ! has_version "version $SMARTCTL_EXPORTER_VERSION " "$BIN/smartctl_exporter" --version; then
    fetch smartctl_exporter.tar.gz "$SMARTCTL_EXPORTER_URL" "$SMARTCTL_EXPORTER_SHA256"
    tar -xzf "$work/smartctl_exporter.tar.gz" -C "$work"
    install -o root -g wheel -m 755 "$work/smartctl_exporter-$SMARTCTL_EXPORTER_VERSION.darwin-arm64/smartctl_exporter" "$BIN/smartctl_exporter"
  fi

  if ! has_version "version $ALLOY_VERSION " "$BIN/alloy" --version; then
    fetch alloy.zip "$ALLOY_URL" "$ALLOY_SHA256"
    unzip -q -o "$work/alloy.zip" -d "$work/alloy"
    install -o root -g wheel -m 755 "$work/alloy/alloy-darwin-arm64" "$BIN/alloy"
  fi

  if ! smartctl=$(smartctl_path) || ! has_version "smartctl $SMARTMONTOOLS_VERSION " "$smartctl" -V; then
    echo "    installing smartmontools $SMARTMONTOOLS_VERSION"
    fetch smartmontools.dmg "$SMARTMONTOOLS_URL" "$SMARTMONTOOLS_SHA256"
    hdiutil attach -quiet -nobrowse -readonly -mountpoint "$work/smartmontools" "$work/smartmontools.dmg"
    pkg=$(find "$work/smartmontools" -maxdepth 2 -name '*.pkg' | head -n 1)
    [ -n "$pkg" ] || die "No installer package in $SMARTMONTOOLS_URL."
    installer -pkg "$pkg" -target /
    hdiutil detach -quiet "$work/smartmontools"
    smartctl_path >/dev/null || die "smartmontools installed, but smartctl is not in /usr/local/sbin or /usr/local/bin."
  fi
}

# Appends a command's output to a log file a line at a time. launchd keeps a
# StandardErrorPath file open for the life of the job, so newsyslog could rotate
# it away but the job would keep writing to the rotated file. The command
# replaces the shell, so launchd signals it and waits for it to exit, and the
# reader ignores SIGTERM and reads to the end. Otherwise a stopping job loses
# its shutdown output, and a Go program writing it is killed by SIGPIPE before
# it has saved its state.
logged_wrapper() {
  cat <<'EOF'
#!/bin/bash
log=$1
shift
exec "$@" > >(trap '' TERM; while IFS= read -r line; do printf '%s\n' "$line" >>"$log"; done) 2>&1
EOF
}

# Apple's SSD controller refuses the NVMe error information log, and
# smartctl_exporter drops the whole disk when smartctl reports that failure, so
# the exporter's --log=error is left out
smartctl_wrapper() {
  cat <<EOF
#!/bin/bash
args=()
for arg in "\$@"; do
  [ "\$arg" = --log=error ] || args+=("\$arg")
done
exec "$1" "\${args[@]}"
EOF
}

scrape_config() {
  cat <<EOF
# $MANAGED
# The jobs of modules/host-agent/scrape.yml.tftpl, plus Alloy.
global:
  scrape_interval: 15s

scrape_configs:
  - job_name: node
    static_configs:
      - targets: ["127.0.0.1:9100"]
        labels:
          instance: "$name"

  - job_name: smartctl
    scrape_interval: 60s
    static_configs:
      - targets: ["127.0.0.1:9633"]
        labels:
          instance: "$name"

  - job_name: vmagent
    static_configs:
      - targets: ["127.0.0.1:8430"]
        labels:
          instance: "$name"

  - job_name: alloy
    static_configs:
      - targets: ["127.0.0.1:12345"]
        labels:
          instance: "$name"
EOF
}

alloy_config() {
  cat <<EOF
// $MANAGED

// One JSON object per line from \`log stream\`: the message becomes the line,
// the program a label, and the event's own time the timestamp
local.file_match "auth" {
  path_targets = [{"__path__" = "$LOG_DIR/auth.ndjson", "job" = "macos-auth"}]
}

loki.source.file "auth" {
  targets    = local.file_match.auth.targets
  forward_to = [loki.process.auth.receiver]
}

loki.process "auth" {
  stage.json {
    expressions = {message = "eventMessage", image = "processImagePath", time = "timestamp"}
  }

  stage.regex {
    source     = "image"
    expression = "(?P<process>[^/]+)\$"
  }

  stage.labels {
    values = {process = ""}
  }

  stage.timestamp {
    source = "time"
    format = "2006-01-02 15:04:05.000000-0700"
  }

  stage.output {
    source = "message"
  }

  forward_to = [loki.write.fleet.receiver]
}

// Alloy's own log stays local, so a failing push can't feed on itself
local.file_match "agent" {
  path_targets = [{"__path__" = "$LOG_DIR/*.log", "__path_exclude__" = "$LOG_DIR/alloy.log", "job" = "host-agent"}]
}

loki.source.file "agent" {
  targets    = local.file_match.agent.targets
  forward_to = [loki.write.fleet.receiver]
}

loki.write "fleet" {
  endpoint {
    url = "$LOKI_URL"
  }
  external_labels = {host = "$name"}
}
EOF
}

newsyslog_config() {
  cat <<EOF
# $MANAGED
# logfilename                       [owner:group]           mode count size(KB) when flags
$LOG_DIR/auth.ndjson                root:$AGENT_USER         640  7     10240    *    J
$LOG_DIR/*.log                      $AGENT_USER:$AGENT_USER  644  3     10240    *    GJ
EOF
}

xml_escape() {
  sed -e 's/&/\&amp;/g' -e 's/</\&lt;/g' -e 's/>/\&gt;/g' <<<"$1"
}

# daemon_plist LABEL USER WHEN PROGRAM [ARG...], where WHEN is "always" for a
# job launchd keeps running, or the seconds between runs
daemon_plist() {
  local label=$1 user=$2 when=$3 arg
  shift 3
  cat <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>Label</key>
	<string>$label</string>
	<key>UserName</key>
	<string>$user</string>
	<key>ProgramArguments</key>
	<array>
EOF
  for arg in "$@"; do
    printf '\t\t<string>%s</string>\n' "$(xml_escape "$arg")"
  done
  printf '\t</array>\n\t<key>RunAtLoad</key>\n\t<true/>\n'
  if [ "$when" = always ]; then
    printf '\t<key>KeepAlive</key>\n\t<true/>\n'
  else
    printf '\t<key>StartInterval</key>\n\t<integer>%s</integer>\n' "$when"
  fi
  printf '</dict>\n</plist>\n'
}

write_daemon() {
  local label=$1
  daemon_plist "$@" >"$work/$label.plist"
  plutil -lint -s "$work/$label.plist"
  install -o root -g wheel -m 644 "$work/$label.plist" "/Library/LaunchDaemons/$label.plist"
}

install_files() {
  echo "==> Configuration, textfiles and logs"
  local smartctl log
  smartctl=$(smartctl_path)
  install -d -o root -g wheel -m 755 "$ETC" "$TEXTFILES" "$LOG_DIR"
  install -d -o "$AGENT_USER" -g "$AGENT_USER" -m 700 "$PREFIX/vmagent-data" "$PREFIX/alloy-data"

  logged_wrapper >"$work/logged"
  install -o root -g wheel -m 755 "$work/logged" "$BIN/logged"
  smartctl_wrapper "$smartctl" >"$work/smartctl"
  install -o root -g wheel -m 755 "$work/smartctl" "$BIN/smartctl"
  scrape_config >"$work/scrape.yml"
  install -o root -g wheel -m 644 "$work/scrape.yml" "$ETC/scrape.yml"
  alloy_config >"$work/config.alloy"
  install -o root -g wheel -m 644 "$work/config.alloy" "$ETC/config.alloy"
  newsyslog_config >"$work/newsyslog.conf"
  install -o root -g wheel -m 644 "$work/newsyslog.conf" "$NEWSYSLOG_CONF"

  printf '# HELP node_disks_expected How many disks this server should have.\n# TYPE node_disks_expected gauge\nnode_disks_expected 1\n' >"$work/disks.prom"
  install -o root -g wheel -m 644 "$work/disks.prom" "$TEXTFILES/disks.prom"

  for log in node-exporter smartctl-exporter vmagent alloy; do
    touch "$LOG_DIR/$log.log"
    chown "$AGENT_USER:$AGENT_USER" "$LOG_DIR/$log.log"
    chmod 644 "$LOG_DIR/$log.log"
  done
  touch "$LOG_DIR/auth.ndjson"
  chown "root:$AGENT_USER" "$LOG_DIR/auth.ndjson"
  chmod 640 "$LOG_DIR/auth.ndjson"

  echo "==> Launch daemons"
  write_daemon xyz.autonomys.node-exporter "$AGENT_USER" always \
    /bin/bash "$BIN/logged" "$LOG_DIR/node-exporter.log" "$BIN/node_exporter" \
    --web.listen-address=127.0.0.1:9100 --collector.textfile.directory="$TEXTFILES"
  write_daemon xyz.autonomys.smartctl-exporter root always \
    /bin/bash "$BIN/logged" "$LOG_DIR/smartctl-exporter.log" "$BIN/smartctl_exporter" \
    --web.listen-address=127.0.0.1:9633 --smartctl.path="$BIN/smartctl" --smartctl.device=disk0
  write_daemon xyz.autonomys.vmagent "$AGENT_USER" always \
    /bin/bash "$BIN/logged" "$LOG_DIR/vmagent.log" "$BIN/vmagent" \
    -httpListenAddr=127.0.0.1:8430 -promscrape.config="$ETC/scrape.yml" \
    -remoteWrite.url="$VMETRICS_URL" \
    -remoteWrite.basicAuth.usernameFile="$CREDENTIALS/vmetrics-username" \
    -remoteWrite.basicAuth.passwordFile="$CREDENTIALS/vmetrics-password" \
    -remoteWrite.tmpDataPath="$PREFIX/vmagent-data" -remoteWrite.maxDiskUsagePerURL=1GB \
    -remoteWrite.label=host="$name"
  write_daemon xyz.autonomys.alloy "$AGENT_USER" always \
    /bin/bash "$BIN/logged" "$LOG_DIR/alloy.log" "$BIN/alloy" run \
    --server.http.listen-addr=127.0.0.1:12345 --storage.path="$PREFIX/alloy-data" \
    --disable-reporting "$ETC/config.alloy"
  write_daemon xyz.autonomys.auth-log root always \
    /bin/bash "$BIN/logged" "$LOG_DIR/auth.ndjson" /usr/bin/log stream --style ndjson --level info \
    --predicate "$AUTH_PREDICATE"
}

start_daemons() {
  echo "==> Starting the agent"
  local label waited
  for label in $LABELS; do
    launchctl bootout "system/$label" 2>/dev/null || true
    # bootout returns while the job is still shutting down, and bootstrapping
    # it before it has gone fails. launchd kills it after 20 seconds.
    waited=0
    while launchctl print "system/$label" >/dev/null 2>&1; do
      [ "$waited" -lt 30 ] || die "$label was still running 30 seconds after launchctl bootout."
      sleep 1
      waited=$((waited + 1))
    done
    launchctl bootstrap system "/Library/LaunchDaemons/$label.plist"
  done
}

# fetch_body URL: the response, or nothing. Captured whole, because grep -q
# closing the pipe early would make a long curl fail under pipefail.
fetch_body() {
  curl -fsS --max-time 5 "$1" 2>/dev/null || true
}

wait_for() {
  local what=$1 url=$2 pattern=$3 log=$4
  for _ in $(seq 1 60); do
    if grep -q -- "$pattern" <<<"$(fetch_body "$url")"; then
      echo "    $what ok"
      return 0
    fi
    sleep 2
  done
  echo "$what isn't answering on $url after 120 seconds. The end of $log:" >&2
  tail -n 20 "$log" >&2
  exit 1
}

successful_writes() {
  awk '/^vmagent_remotewrite_requests_total\{.*status_code="2XX"/ { n += $NF } END { print n + 0 }' \
    <<<"$(fetch_body http://127.0.0.1:8430/metrics)"
}

wait_healthy() {
  echo "==> Waiting for the agent"
  wait_for node_exporter http://127.0.0.1:9100/metrics '^node_disks_expected 1' "$LOG_DIR/node-exporter.log"
  wait_for smartctl_exporter http://127.0.0.1:9633/metrics '^smartctl_device_smart_status' "$LOG_DIR/smartctl-exporter.log"
  wait_for vmagent http://127.0.0.1:8430/health 'OK' "$LOG_DIR/vmagent.log"
  wait_for alloy http://127.0.0.1:12345/-/ready 'ready' "$LOG_DIR/alloy.log"

  local before
  before=$(successful_writes)
  for _ in $(seq 1 45); do
    if [ "$(successful_writes)" -gt "$before" ]; then
      echo "    vmagent is writing to the monitoring host"
      return 0
    fi
    sleep 2
  done
  echo "vmagent hasn't written successfully in 90 seconds. The end of $LOG_DIR/vmagent.log:" >&2
  tail -n 20 "$LOG_DIR/vmagent.log" >&2
  exit 1
}

status() {
  local label state
  echo "==> Launch daemons"
  for label in $LABELS; do
    state=$(launchctl print "system/$label" 2>/dev/null | awk '$1 == "state" { print $3; exit }' || true)
    printf '    %-36s %s\n' "$label" "${state:-not loaded}"
  done
  echo "==> Endpoints"
  printf '    node_exporter      %s\n' "$(grep -c '^node_' <<<"$(fetch_body http://127.0.0.1:9100/metrics)") node_ series"
  printf '    smartctl_exporter  %s\n' "$(grep -c '^smartctl_device_smart_status' <<<"$(fetch_body http://127.0.0.1:9633/metrics)") disk(s) reporting SMART status"
  printf '    vmagent            %s successful writes since it started\n' "$(successful_writes)"
  printf '    alloy              %s\n' "$(fetch_body http://127.0.0.1:12345/-/ready)"
  echo "==> Textfiles"
  grep -h -v '^#' "$TEXTFILES"/*.prom 2>/dev/null | sed 's/^/    /' || true
}

mode=${1:-}
if [ $# -gt 0 ]; then
  shift
fi
name=
new_credential=0
while [ $# -gt 0 ]; do
  case $1 in
    --name)
      [ $# -ge 2 ] || usage
      name=$2
      shift 2
      ;;
    --new-credential)
      new_credential=1
      shift
      ;;
    *) usage ;;
  esac
done

case $mode in
  install | status) ;;
  *) usage ;;
esac
[ "$(id -u)" -eq 0 ] || die "Run with sudo."
[ "$(uname -s)" = Darwin ] && [ "$(uname -m)" = arm64 ] || die "This script is for macOS on Apple silicon."

if [ "$mode" = status ]; then
  [ -z "$name" ] && [ "$new_credential" = 0 ] || usage
  status
  exit 0
fi

case $name in
  '' | -* | *[!a-z0-9-]*) die "--name takes the server's name in lower case, as in Notion and Grafana." ;;
esac

work=$(mktemp -d)
cleanup() {
  hdiutil detach -quiet "$work/smartmontools" 2>/dev/null || true
  rm -rf "$work"
}
trap cleanup EXIT

ensure_agent_user
ensure_credential
install_binaries
install_files
start_daemons
wait_healthy
echo
status
