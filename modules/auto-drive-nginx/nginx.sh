# Installs the Auto Drive site's nginx configuration and checks its certificate.
# Sourced by the deploys, staging's and production's, not run. The caller sets
# STAGED_DIR, which holds the rendered nginx.conf, and CERT_NAME and
# CERT_DOMAINS; ensure_certificate also needs LE_EMAIL and LE_STAGING.
# NGINX_RETIRE lists files of an earlier configuration that would clash with
# this one, moved aside whenever the site is installed.

: "${STAGED_DIR:?STAGED_DIR is required}"
: "${CERT_NAME:?CERT_NAME is required}"
: "${CERT_DOMAINS:?CERT_DOMAINS is required}"
NGINX_RETIRE="${NGINX_RETIRE:-}"
SITE=/etc/nginx/sites-available/auto-drive
SITE_LINK=/etc/nginx/sites-enabled/auto-drive
# the file nginx serves: the certificate, then its chain
CERT_FILE="/etc/letsencrypt/live/$CERT_NAME/fullchain.pem"
BACKUP_DIR=/var/backups/auto-drive-nginx
# a backup being written or deleted: hidden, so any listed in BACKUP_DIR is whole
PARTIAL_BACKUP="$BACKUP_DIR/.partial"

# what the site being installed replaced, until the caller settles on it
nginx_backup=""

# Puts the staged nginx.conf and the given site in place and moves the files in
# NGINX_RETIRE out of the way. All they replace is copied to BACKUP_DIR first, so
# an interruption at any point leaves it there to put back.
place_nginx() {
  local path backup
  backup="$BACKUP_DIR/$(date -u +%Y%m%dT%H%M%SZ)"
  rm -rf "$PARTIAL_BACKUP"
  install -d -m 0700 "$BACKUP_DIR" "$PARTIAL_BACKUP"
  for path in /etc/nginx/nginx.conf "$SITE" "$SITE_LINK" $NGINX_RETIRE; do
    if [ -e "$path" ] || [ -L "$path" ]; then cp -a --parents "$path" "$PARTIAL_BACKUP"; fi
  done
  mv -T "$PARTIAL_BACKUP" "$backup"
  nginx_backup="$backup"

  for path in $NGINX_RETIRE; do rm -f "$path"; done
  install -m 0644 "$STAGED_DIR/nginx.conf" /etc/nginx/nginx.conf
  install -m 0644 "$1" "$SITE"
  ln -sfn "$SITE" "$SITE_LINK"
}

# Puts back everything place_nginx replaced, and leaves the backup to the caller.
# Checks the copy itself, since an EXIT trap or an `if` runs it without errexit.
restore_nginx() {
  local path
  cp -a --remove-destination "$nginx_backup/etc/." /etc/ || return 1
  for path in "$SITE" "$SITE_LINK"; do
    if [ ! -L "$nginx_backup$path" ] && [ ! -e "$nginx_backup$path" ]; then rm -f "$path"; fi
  done
}

# Deletes the backup, once what it holds is back in place
drop_backup() {
  mv -T "$nginx_backup" "$PARTIAL_BACKUP"
  rm -rf "$PARTIAL_BACKUP"
  nginx_backup=""
}

# Settles on the new site. What it replaced stays in BACKUP_DIR.
keep_nginx() {
  echo "    kept the files it replaced in $nginx_backup"
  nginx_backup=""
}

# For the caller's EXIT trap: puts the previous configuration back if the deploy
# ended before settling on the new one
undo_nginx() {
  if [ -z "$nginx_backup" ]; then return 0; fi
  if restore_nginx && nginx -t -q && reload_nginx; then
    drop_backup
    echo "The deploy did not finish; the previous nginx configuration is back in place." >&2
  else
    echo "The deploy did not finish, and going back failed. nginx keeps the configuration it last loaded: put back the one in $nginx_backup before anything reloads or restarts it." >&2
  fi
}

nginx_workers() {
  pgrep -P "$(cat /run/nginx.pid)" | sort
}

# Reloads nginx and waits for workers on the new configuration. nginx can refuse
# one that passes `nginx -t`, and then the old workers stay and the reload still
# exits 0.
reload_nginx() {
  local before
  before="$(nginx_workers)"
  systemctl reload nginx
  for _ in {1..20}; do
    sleep 0.5
    # 0 spelled out: in an EXIT trap a bare return passes on the failure before it
    if [ -n "$(comm -13 <(echo "$before") <(nginx_workers))" ]; then return 0; fi
  done
  echo "nginx did not start workers on the new configuration; see /var/log/nginx/error.log" >&2
  return 1
}

# Installs nginx.conf and the given site, and reloads nginx only if they pass
# `nginx -t`. Otherwise what they replaced goes back, so a rejected config
# never waits on disk for the next restart. With --check it stops after the
# test and puts back what they replaced either way. With --keep it leaves the
# caller to keep_nginx, or undo_nginx, after its own checks.
install_nginx() {
  local check=false keep=false
  while [[ "$1" == --* ]]; do
    case "$1" in
      --check) check=true ;;
      --keep) keep=true ;;
      *) echo "install_nginx: unknown option $1" >&2; exit 2 ;;
    esac
    shift
  done
  place_nginx "$1"
  if ! nginx -t -q; then
    restore_nginx
    drop_backup
    echo "nginx rejected the new configuration; the previous one is back in place" >&2
    exit 1
  fi
  if $check; then
    restore_nginx
    drop_backup
    return
  fi
  systemctl enable -q nginx
  if systemctl is-active -q nginx; then reload_nginx; else systemctl start nginx; fi
  if ! $keep; then keep_nginx; fi
}

# the certificate's names, sorted, or nothing if there isn't one
cert_names() {
  [ -f "$CERT_FILE" ] || return 0
  openssl x509 -in "$CERT_FILE" -noout -ext subjectAltName \
    | grep -o 'DNS:[^,]*' | cut -d: -f2 | sort | paste -sd' ' -
}

wanted_cert_names() {
  tr ' ' '\n' <<< "$CERT_DOMAINS" | sort | paste -sd' ' -
}

cert_from_staging_ca() {
  [ -f "$CERT_FILE" ] && openssl x509 -in "$CERT_FILE" -noout -issuer | grep -q STAGING
}

# Issues the certificate through certbot's nginx authenticator if there is none,
# or if it is from the other CA than LE_STAGING asks for
ensure_certificate() {
  : "${LE_EMAIL:?LE_EMAIL is required}"
  : "${LE_STAGING:?LE_STAGING is required}"
  local have wanted staging_issued=false need_cert=false certbot_args domain
  have="$(cert_names)"
  wanted="$(wanted_cert_names)"
  if cert_from_staging_ca; then staging_issued=true; fi

  if [ -n "$have" ] && [ "$have" != "$wanted" ]; then
    echo "The certificate $CERT_NAME covers '$have', not '$wanted'." >&2
    echo "Remove it with 'sudo certbot delete --cert-name $CERT_NAME' and apply again to issue one for the new names." >&2
    exit 1
  fi

  if [ -z "$have" ]; then
    need_cert=true
  elif [ "$LE_STAGING" = true ] && ! $staging_issued; then
    need_cert=true
  elif [ "$LE_STAGING" = false ] && $staging_issued; then
    need_cert=true
  fi
  if ! $need_cert; then return; fi

  echo "==> Requesting a Let's Encrypt certificate for $wanted"
  # a site that already has a certificate keeps serving it while certbot works
  if [ -z "$have" ]; then install_nginx "$STAGED_DIR/site-bootstrap.conf"; fi
  certbot_args=(certonly --nginx --non-interactive --agree-tos --email "$LE_EMAIL"
    --cert-name "$CERT_NAME" --deploy-hook 'systemctl reload nginx')
  for domain in $CERT_DOMAINS; do certbot_args+=(-d "$domain"); done
  if [ "$LE_STAGING" = true ]; then certbot_args+=(--test-cert); fi
  if [ -n "$have" ]; then certbot_args+=(--force-renewal --break-my-certs); fi
  certbot "${certbot_args[@]}"
}

# Stops unless a trusted certificate covering exactly CERT_DOMAINS is already in
# place, for a host whose certificate is renewed but never issued from here. A
# reload loads the certificate on disk, and undo_nginx can't bring back the one
# loaded before, so this comes before anything changes.
require_certificate() {
  local have wanted
  have="$(cert_names)"
  wanted="$(wanted_cert_names)"
  if [ -z "$have" ]; then
    echo "There is no certificate $CERT_NAME, and this deploy issues none." >&2
    exit 1
  fi
  if [ "$have" != "$wanted" ]; then
    echo "The certificate $CERT_NAME covers '$have', not '$wanted', and this deploy issues none." >&2
    exit 1
  fi
  # checks the first certificate in the file, with the rest as its chain
  if ! openssl verify -purpose sslserver -untrusted "$CERT_FILE" "$CERT_FILE" >/dev/null; then
    echo "The certificate $CERT_NAME is not trusted, or not valid today, and this deploy issues none." >&2
    exit 1
  fi
}

# Fetches each path from the site through nginx on this host. Only a 2xx passes: a
# public site redirects what it doesn't serve, so a lost route answers 302.
check_site() {
  local path code insecure=()
  # nothing trusts Let's Encrypt's staging CA
  if cert_from_staging_ca; then insecure=(-k); fi
  for path in "$@"; do
    code="$(curl -sS "${insecure[@]}" -m 15 -o /dev/null -w '%{http_code}' --resolve "$CERT_NAME:443:127.0.0.1" "https://$CERT_NAME$path")" || code=none
    if [[ "$code" != 2* ]]; then
      echo "https://$CERT_NAME$path answered $code" >&2
      return 1
    fi
    echo "    https://$CERT_NAME$path OK"
  done
}
