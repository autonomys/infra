#!/bin/bash

# Hardens a macOS host that we reach over SSH, such as a rented Mac mini.
# scripts/macos-host-hardening.md describes what it changes and how to run it.
#
#   sudo bash macos-host-hardening.sh check
#   sudo bash macos-host-hardening.sh apply --user NAME=PUBKEY_FILE [--user ...] [--hostname NAME]
#
# apply is safe to re-run on a live host. check changes nothing and exits 1 when
# a control is missing. Written for /bin/bash 3.2, the version macOS ships.

set -euo pipefail
export PATH=/usr/bin:/bin:/usr/sbin:/sbin LC_ALL=C

KEYS_DIR=/etc/ssh/authorized_keys
SSHD_DROPIN=/etc/ssh/sshd_config.d/000-hardening.conf
PF_ANCHOR=autonomys
PF_ANCHOR_FILE=/etc/pf.anchors/$PF_ANCHOR
PF_LABEL=xyz.autonomys.pf
PF_PLIST=/Library/LaunchDaemons/$PF_LABEL.plist
# The pf daemon and the ones scripts/macos-host-agent.sh installs
EXPECTED_LAUNCH_DAEMONS="$PF_LABEL xyz.autonomys.node-exporter xyz.autonomys.smartctl-exporter xyz.autonomys.vmagent xyz.autonomys.alloy xyz.autonomys.auth-log"
ALF=/usr/libexec/ApplicationFirewall/socketfilterfw
KICKSTART=/System/Library/CoreServices/RemoteManagement/ARDAgent.app/Contents/Resources/kickstart
SWU_PREFS=/Library/Preferences/com.apple.SoftwareUpdate
LOGIN_PREFS=/Library/Preferences/com.apple.loginwindow
MANAGED="Managed by scripts/macos-host-hardening.sh in autonomys/infra."

# Kerberos, SMB, AFP, Remote Apple Events, Remote Management, AirPlay, VNC,
# NetBIOS and mDNS. SSH is deliberately not in the list.
BLOCKED_TCP="88 445 548 3031 3283 5000 5900 7000"
BLOCKED_UDP="88 137 138 3283 5353"
REMOTE_SERVICES="com.apple.screensharing com.apple.AEServer com.apple.smbd"
# Not AutomaticCheckEnabled: macOS 27 checks for updates without it and drops
# the key at the next boot
UPDATE_KEYS="AutomaticDownload CriticalUpdateInstall ConfigDataInstall AutomaticallyInstallMacOSUpdates"

die() {
  echo "ERROR: $*" >&2
  exit 1
}

usage() {
  cat >&2 <<'EOF'
Usage:
  sudo bash macos-host-hardening.sh check
  sudo bash macos-host-hardening.sh apply --user NAME=PUBKEY_FILE [--user NAME=PUBKEY_FILE ...] [--hostname NAME]
EOF
  exit 2
}

sshd_dropin() {
  cat <<EOF
# $MANAGED
# sshd keeps the first value it reads for each setting. sshd_config includes
# this directory on its first line and 000- sorts first, so these win.
PasswordAuthentication no
KbdInteractiveAuthentication no
PermitRootLogin no
PubkeyAuthentication yes
AuthorizedKeysFile $KEYS_DIR/%u
AllowUsers $*
AllowAgentForwarding no
X11Forwarding no
LoginGraceTime 30
EOF
}

pf_anchor() {
  cat <<EOF
# $MANAGED
block drop in quick on ! lo0 proto tcp from any to any port { $BLOCKED_TCP }
block drop in quick on ! lo0 proto udp from any to any port { $BLOCKED_UDP }
EOF
}

# Apple's com.apple.pfctl daemon only loads /etc/pf.conf at boot, and pf stays
# disabled until something enables it, hence -E here.
pf_plist() {
  cat <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>Label</key>
	<string>$PF_LABEL</string>
	<key>ProgramArguments</key>
	<array>
		<string>/sbin/pfctl</string>
		<string>-E</string>
		<string>-f</string>
		<string>/etc/pf.conf</string>
	</array>
	<key>RunAtLoad</key>
	<true/>
</dict>
</plist>
EOF
}

validate_apply_args() {
  [ "${#users[@]}" -gt 0 ] || usage
  local i user file self_listed=0
  for i in "${!users[@]}"; do
    user=${users[$i]}
    file=${keyfiles[$i]}
    case $user in
      '' | *[!A-Za-z0-9._-]*) die "'$user' is not a valid account name." ;;
    esac
    dscl . -read "/Users/$user" UniqueID >/dev/null 2>&1 || die "There is no local account named $user."
    [ -f "$file" ] || die "$file does not exist."
    if grep -q 'PRIVATE KEY' "$file"; then
      die "$file holds a private key. Pass the .pub file."
    fi
    ssh-keygen -lf "$file" >/dev/null 2>&1 || die "$file holds no valid public key."
    if [ "$user" = "${SUDO_USER:-}" ]; then
      self_listed=1
    fi
  done
  if [ -n "${SUDO_USER:-}" ] && [ "$self_listed" = 0 ]; then
    die "$SUDO_USER is not in the --user list, so new SSH logins as $SUDO_USER would stop working."
  fi
  if [ -n "$new_hostname" ]; then
    case $new_hostname in
      -* | *[!A-Za-z0-9-]*) die "'$new_hostname' is not a valid hostname." ;;
    esac
  fi
}

apply_ssh() {
  echo "==> SSH: keys only, for ${users[*]}"
  install -d -o root -g wheel -m 755 "$KEYS_DIR"
  local i
  # A key can come from its installed copy, which install refuses to copy onto
  # itself, so every key is read before any is replaced
  for i in "${!users[@]}"; do
    cp "${keyfiles[$i]}" "$work/key.$i"
  done
  for i in "${!users[@]}"; do
    install -o root -g wheel -m 644 "$work/key.$i" "$KEYS_DIR/${users[$i]}"
  done

  sshd_dropin "${users[@]}" >"$work/dropin"
  if [ -f "$SSHD_DROPIN" ]; then
    cp -p "$SSHD_DROPIN" "$work/dropin.previous"
  fi
  install -o root -g wheel -m 644 "$work/dropin" "$SSHD_DROPIN"
  if ! sshd -t; then
    if [ -f "$work/dropin.previous" ]; then
      cp -p "$work/dropin.previous" "$SSHD_DROPIN"
    else
      rm -f "$SSHD_DROPIN"
    fi
    die "sshd rejected the new settings, so the previous ones are back in place."
  fi
}

apply_remote_services() {
  echo "==> Turning off Screen Sharing, Remote Management, Remote Apple Events and SMB file sharing"
  if [ -x "$KICKSTART" ]; then
    "$KICKSTART" -deactivate -configure -access -off \
      || echo "WARNING: kickstart failed, check Remote Management in System Settings" >&2
  fi
  local svc
  for svc in $REMOTE_SERVICES; do
    launchctl bootout "system/$svc" 2>/dev/null || true
    launchctl disable "system/$svc"
  done
}

apply_pf() {
  echo "==> pf: dropping remote desktop and sharing ports from the network"
  local out
  pf_anchor >"$work/anchor"
  if ! out=$(pfctl -n -a "$PF_ANCHOR" -f "$work/anchor" 2>&1); then
    die "pf rejected the anchor rules, nothing was changed: $out"
  fi
  install -o root -g wheel -m 644 "$work/anchor" "$PF_ANCHOR_FILE"

  cp /etc/pf.conf "$work/pf.conf"
  if ! grep -q "^anchor \"$PF_ANCHOR\"\$" "$work/pf.conf"; then
    printf '\n# %s\nanchor "%s"\nload anchor "%s" from "%s"\n' \
      "$MANAGED" "$PF_ANCHOR" "$PF_ANCHOR" "$PF_ANCHOR_FILE" >>"$work/pf.conf"
  fi
  if ! out=$(pfctl -nf "$work/pf.conf" 2>&1); then
    die "pf rejected the new pf.conf, /etc/pf.conf is unchanged: $out"
  fi
  if ! cmp -s "$work/pf.conf" /etc/pf.conf; then
    install -o root -g wheel -m 644 "$work/pf.conf" /etc/pf.conf
  fi

  pf_plist >"$work/pf.plist"
  plutil -lint -s "$work/pf.plist"
  install -o root -g wheel -m 644 "$work/pf.plist" "$PF_PLIST"
  launchctl bootout "system/$PF_LABEL" 2>/dev/null || true
  launchctl bootstrap system "$PF_PLIST"

  local tries=0
  until grep -q '^Status: Enabled' <<<"$(pfctl -s info 2>/dev/null || true)" \
    && grep -q 'block drop in quick' <<<"$(pfctl -a "$PF_ANCHOR" -s rules 2>/dev/null || true)"; do
    tries=$((tries + 1))
    [ "$tries" -lt 10 ] || die "$PF_LABEL ran but pf is not enabled with the $PF_ANCHOR rules."
    sleep 1
  done
}

apply_firewall() {
  echo "==> Application firewall on, with stealth mode"
  "$ALF" --setglobalstate on
  "$ALF" --setstealthmode on
}

apply_accounts() {
  echo "==> Guest account and automatic login off"
  sysadminctl -guestAccount off || echo "WARNING: sysadminctl could not turn the guest account off" >&2
  defaults write "$LOGIN_PREFS" GuestEnabled -bool false
  if defaults read "$LOGIN_PREFS" autoLoginUser >/dev/null 2>&1; then
    defaults delete "$LOGIN_PREFS" autoLoginUser
  fi
  rm -f /etc/kcpassword
}

apply_updates() {
  echo "==> Automatic update checks, downloads and installs"
  local key
  for key in $UPDATE_KEYS; do
    defaults write "$SWU_PREFS" "$key" -bool true
  done
}

apply_power() {
  echo "==> Never sleep, and start again after a power cut"
  pmset -a sleep 0 disksleep 0 autorestart 1
}

apply_hostname() {
  [ -n "$new_hostname" ] || return 0
  echo "==> Hostname $new_hostname"
  scutil --set ComputerName "$new_hostname"
  scutil --set LocalHostName "$new_hostname"
  scutil --set HostName "$new_hostname"
}

pass() { echo "  ok    $*"; }
warn() { echo "  warn  $*"; }
fail() {
  echo "  FAIL  $*"
  fails=$((fails + 1))
}

# OpenSSH 10 prints keywords in mixed case, older releases in lower case.
sshd_value() {
  awk -v k="$1" 'tolower($1) == k { $1 = ""; sub(/^ /, ""); print; exit }' <<<"$2"
}

check_ssh() {
  local cfg pair key want got allowed user file
  if ! cfg=$(sshd -T -C user=nobody,host=check.invalid,addr=192.0.2.1 2>&1); then
    fail "sshd -T failed: $cfg"
    return 0
  fi
  for pair in passwordauthentication=no kbdinteractiveauthentication=no permitrootlogin=no \
    "authorizedkeysfile=$KEYS_DIR/%u"; do
    key=${pair%%=*}
    want=${pair#*=}
    got=$(sshd_value "$key" "$cfg")
    if [ "$got" = "$want" ]; then
      pass "sshd $key $got"
    else
      fail "sshd $key is '$got', want '$want'"
    fi
  done

  allowed=$(awk 'tolower($1) == "allowusers" { for (i = 2; i <= NF; i++) print $i }' <<<"$cfg")
  if [ -z "$allowed" ]; then
    fail "sshd has no AllowUsers list"
  fi
  for user in $allowed; do
    file=$KEYS_DIR/$user
    if [ -f "$file" ] && [ "$(stat -f '%Su %Lp' "$file")" = "root 644" ] \
      && ssh-keygen -lf "$file" >/dev/null 2>&1; then
      pass "sshd allows $user, with $(ssh-keygen -lf "$file" | wc -l | tr -d ' ') key(s) in $file"
    else
      fail "$file is missing, has no valid key, or is not root-owned with mode 644"
    fi
  done
}

check_remote_services() {
  local svc
  for svc in $REMOTE_SERVICES; do
    if launchctl print "system/$svc" >/dev/null 2>&1; then
      fail "$svc is loaded"
    else
      pass "$svc is not loaded"
    fi
  done
  if pgrep -x ARDAgent >/dev/null; then
    fail "Remote Management (ARDAgent) is running"
  else
    pass "Remote Management is not running"
  fi
}

check_pf() {
  local info rules
  info=$(pfctl -s info 2>/dev/null || true)
  rules=$(pfctl -a "$PF_ANCHOR" -s rules 2>/dev/null || true)
  if grep -q '^Status: Enabled' <<<"$info"; then
    pass "pf is enabled"
  else
    fail "pf is disabled"
  fi
  if grep -q 'block drop in quick' <<<"$rules"; then
    pass "pf anchor $PF_ANCHOR is loaded"
  else
    fail "pf anchor $PF_ANCHOR has no rules loaded"
  fi
  if grep -q "^anchor \"$PF_ANCHOR\"\$" /etc/pf.conf; then
    pass "/etc/pf.conf loads the $PF_ANCHOR anchor"
  else
    fail "/etc/pf.conf does not load the $PF_ANCHOR anchor"
  fi
  if launchctl print "system/$PF_LABEL" >/dev/null 2>&1; then
    pass "$PF_LABEL enables pf at boot"
  else
    fail "$PF_LABEL is not loaded, so pf stays off after a restart"
  fi
}

check_firewall() {
  local state stealth
  state=$("$ALF" --getglobalstate 2>&1 || true)
  stealth=$("$ALF" --getstealthmode 2>&1 || true)
  if grep -q 'is enabled' <<<"$state"; then
    pass "application firewall on"
  else
    fail "application firewall: $state"
  fi
  if grep -Eqi 'stealth mode is on|stealth mode enabled' <<<"$stealth"; then
    pass "stealth mode on"
  else
    fail "stealth mode: $stealth"
  fi
}

check_accounts() {
  local guest
  guest=$(defaults read "$LOGIN_PREFS" GuestEnabled 2>/dev/null || echo 0)
  if [ "$guest" = 0 ]; then
    pass "guest account off"
  else
    fail "guest account on"
  fi
  if defaults read "$LOGIN_PREFS" autoLoginUser >/dev/null 2>&1 || [ -e /etc/kcpassword ]; then
    fail "automatic login is set up"
  else
    pass "automatic login off"
  fi
}

check_updates() {
  local key value
  for key in $UPDATE_KEYS; do
    value=$(defaults read "$SWU_PREFS" "$key" 2>/dev/null || echo unset)
    if [ "$value" = 1 ]; then
      pass "software update $key on"
    else
      fail "software update $key is $value"
    fi
  done
}

check_power() {
  local settings sleep_minutes autorestart
  settings=$(pmset -g)
  sleep_minutes=$(awk '$1 == "sleep" { print $2 }' <<<"$settings")
  autorestart=$(awk '$1 == "autorestart" { print $2 }' <<<"$settings")
  if [ "$sleep_minutes" = 0 ]; then
    pass "system sleep off"
  else
    fail "system sleeps after ${sleep_minutes:-?} minute(s) idle"
  fi
  if [ "$autorestart" = 1 ]; then
    pass "starts again after a power cut"
  else
    fail "autorestart is ${autorestart:-unset}"
  fi
}

check_platform() {
  if grep -q 'enabled\.' <<<"$(csrutil status 2>&1)"; then
    pass "System Integrity Protection on"
  else
    fail "System Integrity Protection: $(csrutil status 2>&1)"
  fi
  if grep -q 'enabled' <<<"$(csrutil authenticated-root status 2>&1)"; then
    pass "sealed system volume on"
  else
    fail "authenticated root: $(csrutil authenticated-root status 2>&1)"
  fi
}

report_persistence() {
  local f found=0
  for f in /Library/LaunchDaemons/* /Library/LaunchAgents/* /Library/StartupItems/* /Users/*/Library/LaunchAgents/*; do
    [ -e "$f" ] || continue
    if [ "$(dirname "$f")" = /Library/LaunchDaemons ]; then
      case " $EXPECTED_LAUNCH_DAEMONS " in
        *" $(basename "$f" .plist) "*) continue ;;
      esac
    fi
    warn "not installed by our scripts: $f"
    found=1
  done
  if [ "$found" = 0 ]; then
    pass "no launch daemons or agents besides ours"
  fi
}

report_listeners() {
  local ports
  ports=$(netstat -an -p tcp | awk '$NF == "LISTEN" && $4 !~ /^(127\.0\.0\.1|::1)\./ { print $4 }' | sort -u | tr '\n' ' ')
  echo "  info  TCP ports listening beyond loopback: ${ports:-none}"
}

run_checks() {
  echo "==> Checking"
  check_ssh
  check_remote_services
  check_pf
  check_firewall
  check_accounts
  check_updates
  check_power
  check_platform
  report_persistence
  report_listeners
  echo
  if [ "$fails" -eq 0 ]; then
    echo "All checks passed."
  else
    echo "$fails check(s) failed."
  fi
  [ "$fails" -eq 0 ]
}

mode=${1:-}
if [ $# -gt 0 ]; then
  shift
fi
users=()
keyfiles=()
new_hostname=
fails=0
while [ $# -gt 0 ]; do
  case $1 in
    --user)
      [ $# -ge 2 ] || usage
      case $2 in
        *=*) ;;
        *) usage ;;
      esac
      users+=("${2%%=*}")
      keyfiles+=("${2#*=}")
      shift 2
      ;;
    --hostname)
      [ $# -ge 2 ] || usage
      new_hostname=$2
      shift 2
      ;;
    *) usage ;;
  esac
done

case $mode in
  check | apply) ;;
  *) usage ;;
esac
[ "$(id -u)" -eq 0 ] || die "Run with sudo."
[ "$(uname -s)" = Darwin ] || die "This script is for macOS."
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

if [ "$mode" = check ]; then
  if [ "${#users[@]}" -gt 0 ] || [ -n "$new_hostname" ]; then
    usage
  fi
  run_checks
  exit 0
fi

validate_apply_args
apply_ssh
apply_remote_services
apply_pf
apply_firewall
apply_accounts
apply_updates
apply_power
apply_hostname
echo
status=0
run_checks || status=1
echo
echo "Keep this session open until a new SSH login with your key works from another terminal."
exit "$status"
