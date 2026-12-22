#!/bin/bash

# Installs the Auto Drive site's nginx configuration Terraform uploaded, on a
# host whose services and certificate are looked after elsewhere: production's
# backends, whose services auto-drive's own workflow deploys. It installs no
# packages and issues no certificate. A configuration nginx rejects, or one
# under which the site stops answering, is replaced by the previous one.

set -euo pipefail

: "${NGINX_LIB:?NGINX_LIB is required}"
: "${CHECK_PATHS:?CHECK_PATHS is required}"
read -ra check_paths <<< "$CHECK_PATHS"
# shellcheck source=nginx.sh
source "$NGINX_LIB"

cleanup() {
  # a dropped connection must not stop the previous configuration going back
  trap '' HUP INT TERM PIPE
  set +e
  undo_nginx
  rm -f "$STAGED_DIR/nginx.conf" "$STAGED_DIR/site.conf"
}
trap cleanup EXIT
# cleanup here too: a signal that arrives just as the EXIT trap starts ends it early
trap 'cleanup; exit 1' HUP INT TERM PIPE

for package in nginx certbot; do
  if ! dpkg-query -W -f='${Status}\n' "$package" 2>/dev/null | grep -q 'install ok installed'; then
    echo "$package is not installed, and this deploy installs no packages." >&2
    exit 1
  fi
done

require_certificate

echo "==> Checking the site answers before the change"
if ! check_site "${check_paths[@]}"; then
  echo "The site is already failing its checks, so they couldn't judge a change. Nothing was changed." >&2
  exit 1
fi

echo "==> Installing the site"
install_nginx --keep "$STAGED_DIR/site.conf"

echo "==> Checking the site answers through nginx"
# the old workers go on accepting for a moment after the new ones start
sleep 1
check_site "${check_paths[@]}"
keep_nginx
