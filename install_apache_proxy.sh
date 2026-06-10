#!/bin/bash
set -Eeuo pipefail

# ============================================================================
# Installer Apache reverse-proxy (AJP) per webapp Zucchetti (AGO / Presenze).
# Espone su HTTPS le webapp servite via AJP dai Tomcat di backend.
# TLS: Let's Encrypt (certbot). Esecuzione unattended via variabili d'ambiente.
#
# Variabili principali:
#   SERVER_NAME        nome DNS pubblico (es. ciancaleoni.poloinformatico.it)   [obbligatoria]
#   LETSENCRYPT_EMAIL  email per Let's Encrypt                                  [obbligatoria]
#   BACKEND_AJP_HOST   IP LAN del Tomcat di backend (default per le route)      [obbligatoria]
#   WEBAPP_ROUTES      mappa webapp->AJP, es:                                    [obbligatoria]
#                      "HRPORTAL:8009 PagheWEB:8009 AGO:8010 AGO_fui:8010"
#                      forma estesa per backend diversi: "APP:host:porta"
#   DEFAULT_APP        webapp di default per il redirect di "/" (es. HRPORTAL)  [opzionale]
#   AJP_SECRET         secret AJP se i Tomcat lo richiedono (default: nessuno)   [opzionale]
#   PROXY_TIMEOUT      timeout proxy in secondi (default 600)                    [opzionale]
#   LIMIT_REQUEST_BODY byte max upload, 0 = illimitato (default 0)               [opzionale]
#   TIMEZONE           default Europe/Rome
#   ENABLE_ROOT_SSH_PASSWORD  1 abilita login root/password (default 1)
#   UNATTENDED         1 = nessuna domanda interattiva
# ============================================================================

UNATTENDED="${UNATTENDED:-0}"
TIMEZONE="${TIMEZONE:-Europe/Rome}"
ENABLE_ROOT_SSH_PASSWORD="${ENABLE_ROOT_SSH_PASSWORD:-1}"
SERVER_NAME="${SERVER_NAME:-}"
LETSENCRYPT_EMAIL="${LETSENCRYPT_EMAIL:-}"
BACKEND_AJP_HOST="${BACKEND_AJP_HOST:-}"
WEBAPP_ROUTES="${WEBAPP_ROUTES:-}"
DEFAULT_APP="${DEFAULT_APP:-}"
AJP_SECRET="${AJP_SECRET:-}"
PROXY_TIMEOUT="${PROXY_TIMEOUT:-600}"
LIMIT_REQUEST_BODY="${LIMIT_REQUEST_BODY:-0}"

SSL_OPTS="/etc/letsencrypt/options-ssl-apache.conf"
WEBROOT="/var/www/html"

log() { echo "[$(date '+%F %T')] $*"; }
fail() { echo "ERRORE: $*" >&2; exit 1; }

[ "$EUID" -eq 0 ] || fail "Lo script deve essere eseguito come root"

require_var() {
  local name="$1" value="$2"
  [ -n "$value" ] || fail "Variabile obbligatoria mancante: $name"
}

configure_timezone_and_ssh() {
  log "Configuro timezone $TIMEZONE e accesso SSH"
  if [ -f "/usr/share/zoneinfo/$TIMEZONE" ]; then
    ln -snf "/usr/share/zoneinfo/$TIMEZONE" /etc/localtime
    echo "$TIMEZONE" > /etc/timezone
    timedatectl set-timezone "$TIMEZONE" >/dev/null 2>&1 || true
  fi
  if [ "$ENABLE_ROOT_SSH_PASSWORD" = "1" ] && [ -f /etc/ssh/sshd_config ]; then
    grep -Eq '^[#[:space:]]*PermitRootLogin[[:space:]]+' /etc/ssh/sshd_config \
      && sed -ri 's|^[#[:space:]]*PermitRootLogin[[:space:]]+.*|PermitRootLogin yes|' /etc/ssh/sshd_config \
      || echo 'PermitRootLogin yes' >> /etc/ssh/sshd_config
    grep -Eq '^[#[:space:]]*PasswordAuthentication[[:space:]]+' /etc/ssh/sshd_config \
      && sed -ri 's|^[#[:space:]]*PasswordAuthentication[[:space:]]+.*|PasswordAuthentication yes|' /etc/ssh/sshd_config \
      || echo 'PasswordAuthentication yes' >> /etc/ssh/sshd_config
    systemctl restart ssh >/dev/null 2>&1 || systemctl restart sshd >/dev/null 2>&1 || true
  fi
}

install_packages() {
  export DEBIAN_FRONTEND=noninteractive
  log "Installo i pacchetti necessari"
  apt update -y
  apt install -y curl wget apache2 certbot python3-certbot-apache ncdu locate gnupg2 \
    net-tools apt-transport-https ca-certificates sudo openssh-server
}

enable_modules() {
  log "Abilito i moduli Apache"
  a2enmod rewrite ssl proxy proxy_http proxy_ajp headers >/dev/null
}

# Genera le direttive ProxyPass/ProxyPassReverse da WEBAPP_ROUTES.
render_routes() {
  local secret_opt=""
  [ -n "$AJP_SECRET" ] && secret_opt=" secret=${AJP_SECRET}"
  local route app rest host port
  for route in $WEBAPP_ROUTES; do
    app="${route%%:*}"
    rest="${route#*:}"
    if printf '%s' "$rest" | grep -q ':'; then
      host="${rest%%:*}"
      port="${rest#*:}"
    else
      host="$BACKEND_AJP_HOST"
      port="$rest"
    fi
    [ -n "$app" ] && [ -n "$host" ] && [ -n "$port" ] || fail "Route non valida: $route (atteso APP:porta o APP:host:porta)"
    echo "        ProxyPass /${app} ajp://${host}:${port}/${app}${secret_opt}"
    echo "        ProxyPassReverse /${app} ajp://${host}:${port}/${app}"
  done
}

write_http_vhost() {
  # VHost HTTP minimo: serve la webroot (per la challenge ACME) e, se il cert
  # esiste, redirige a HTTPS.
  local redirect="$1"  # "1" per attivare il redirect a HTTPS
  cat > /etc/apache2/sites-available/zucchetti-proxy.conf <<EOF
<VirtualHost *:80>
  ServerName ${SERVER_NAME}
  UseCanonicalName Off
  ServerAdmin "${LETSENCRYPT_EMAIL}"
  DocumentRoot "${WEBROOT}/"
  CustomLog /var/log/apache2/${SERVER_NAME}_access.log combined
  ErrorLog /var/log/apache2/${SERVER_NAME}_error.log
EOF
  if [ "$redirect" = "1" ]; then
    cat >> /etc/apache2/sites-available/zucchetti-proxy.conf <<EOF
  RewriteEngine On
  RewriteCond %{REQUEST_URI} !^/\.well-known/acme-challenge/
  RewriteCond %{HTTPS} !=on
  RewriteRule ^/?(.*) https://%{SERVER_NAME}/\$1 [R=301,L]
EOF
  fi
  echo "</VirtualHost>" >> /etc/apache2/sites-available/zucchetti-proxy.conf
}

write_full_vhost() {
  # VHost completo: 80 -> redirect HTTPS, 443 -> reverse proxy AJP con cert LE.
  local routes
  routes="$(render_routes)"
  local redirect_root=""
  [ -n "$DEFAULT_APP" ] && redirect_root="  RedirectMatch ^/\$ https://${SERVER_NAME}/${DEFAULT_APP}"
  local limit=""
  [ "$LIMIT_REQUEST_BODY" != "0" ] && limit="  LimitRequestBody ${LIMIT_REQUEST_BODY}"

  cat > /etc/apache2/sites-available/zucchetti-proxy.conf <<EOF
<VirtualHost *:80>
  ServerName ${SERVER_NAME}
  UseCanonicalName Off
  ServerAdmin "${LETSENCRYPT_EMAIL}"
  DocumentRoot "${WEBROOT}/"
  CustomLog /var/log/apache2/${SERVER_NAME}_access.log combined
  ErrorLog /var/log/apache2/${SERVER_NAME}_error.log
  RewriteEngine On
  RewriteCond %{REQUEST_URI} !^/\.well-known/acme-challenge/
  RewriteCond %{HTTPS} !=on
  RewriteRule ^/?(.*) https://%{SERVER_NAME}/\$1 [R=301,L]
</VirtualHost>

<VirtualHost *:443>
  ServerName ${SERVER_NAME}
  UseCanonicalName Off
  ServerAdmin "${LETSENCRYPT_EMAIL}"
  DocumentRoot "${WEBROOT}/"
  CustomLog /var/log/apache2/${SERVER_NAME}_ssl_access.log combined
  ErrorLog /var/log/apache2/${SERVER_NAME}_ssl_error.log

  SSLEngine on
  SSLCertificateFile /etc/letsencrypt/live/${SERVER_NAME}/fullchain.pem
  SSLCertificateKeyFile /etc/letsencrypt/live/${SERVER_NAME}/privkey.pem
  Include ${SSL_OPTS}
  Header always set Strict-Transport-Security "max-age=31536000"

  ProxyPreserveHost On
  ProxyTimeout ${PROXY_TIMEOUT}
${limit}
${redirect_root}

${routes}
</VirtualHost>
EOF
}

obtain_certificate() {
  if [ -f "/etc/letsencrypt/live/${SERVER_NAME}/fullchain.pem" ]; then
    log "Certificato Let's Encrypt gia' presente per ${SERVER_NAME}"
    return
  fi
  log "Richiedo il certificato Let's Encrypt per ${SERVER_NAME} (HTTP-01 via webroot)"
  certbot certonly --webroot -w "${WEBROOT}" -d "${SERVER_NAME}" \
    --non-interactive --agree-tos -m "${LETSENCRYPT_EMAIL}" \
    || fail "Emissione certificato Let's Encrypt fallita (verificare che la porta 80 di ${SERVER_NAME} sia raggiungibile da internet e il DNS sia corretto)"
  # Reload di Apache al rinnovo automatico
  mkdir -p /etc/letsencrypt/renewal-hooks/deploy
  cat > /etc/letsencrypt/renewal-hooks/deploy/reload-apache.sh <<'EOS'
#!/bin/bash
systemctl reload apache2 || true
EOS
  chmod 750 /etc/letsencrypt/renewal-hooks/deploy/reload-apache.sh
}

# Garantisce una configurazione TLS moderna (Mozilla intermediate) anche quando
# certbot e' usato in modalita' "certonly" e non genera options-ssl-apache.conf.
ensure_ssl_opts() {
  [ -f "$SSL_OPTS" ] && return
  log "Creo configurazione TLS moderna ${SSL_OPTS}"
  cat > "$SSL_OPTS" <<'EOS'
SSLProtocol             all -SSLv3 -TLSv1 -TLSv1.1
SSLCipherSuite          ECDHE-ECDSA-AES128-GCM-SHA256:ECDHE-RSA-AES128-GCM-SHA256:ECDHE-ECDSA-AES256-GCM-SHA384:ECDHE-RSA-AES256-GCM-SHA384:ECDHE-ECDSA-CHACHA20-POLY1305:ECDHE-RSA-CHACHA20-POLY1305:DHE-RSA-AES128-GCM-SHA256:DHE-RSA-AES256-GCM-SHA384
SSLHonorCipherOrder     off
SSLSessionTickets       off
EOS
}

main() {
  require_var SERVER_NAME "$SERVER_NAME"
  require_var LETSENCRYPT_EMAIL "$LETSENCRYPT_EMAIL"
  require_var BACKEND_AJP_HOST "$BACKEND_AJP_HOST"
  require_var WEBAPP_ROUTES "$WEBAPP_ROUTES"

  install_packages
  configure_timezone_and_ssh
  enable_modules

  mkdir -p "${WEBROOT}"
  # 1) VHost HTTP semplice per risolvere la challenge ACME
  a2dissite 000-default.conf >/dev/null 2>&1 || true
  write_http_vhost 0
  a2ensite zucchetti-proxy.conf >/dev/null
  apache2ctl configtest
  systemctl reload apache2

  # 2) Certificato Let's Encrypt
  obtain_certificate
  ensure_ssl_opts

  # 3) VHost completo (80 redirect + 443 reverse proxy AJP)
  write_full_vhost
  apache2ctl configtest || fail "Configurazione Apache non valida"
  systemctl reload apache2
  systemctl enable apache2 >/dev/null 2>&1 || true

  log "Reverse proxy pronto: https://${SERVER_NAME}/ -> backend AJP ${BACKEND_AJP_HOST}"
  log "Route configurate:"
  render_routes | sed 's/^/  /'
}

main "$@"
