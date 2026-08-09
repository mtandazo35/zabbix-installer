#!/bin/bash
#
# install.sh - Zabbix Server + Frontend (nginx) + Agent 2 en Debian/Ubuntu
# Uso: curl -sSL https://raw.githubusercontent.com/mtandazo35/zabbix-installer/main/install.sh | sudo bash
#
set -e

ZBX_VERSION="${ZBX_VERSION:-7.0}"
ZBX_PORT="${ZBX_PORT:-80}"
ZBX_TZ="${ZBX_TZ:-America/Guayaquil}"
ZBX_DB_NAME="${ZBX_DB_NAME:-zabbix}"
ZBX_DB_USER="${ZBX_DB_USER:-zabbix}"
ZBX_DB_PASS="${ZBX_DB_PASS:-}"
ZBX_DB_ROOT_PASS="${ZBX_DB_ROOT_PASS:-}"
AGENT_ONLY=""
CREDS_FILE="/root/zabbix-credentials.txt"

usage() {
  cat <<'EOF'
Instalador de Zabbix (server + frontend nginx + agent 2) para Debian/Ubuntu.

  --version 7.0|7.2|7.4|8.0   Rama de Zabbix (default: 7.0 LTS)
  --port 80                   Puerto HTTP del frontend (default: 80)
  --tz America/Guayaquil      Zona horaria de PHP
  --db-pass CLAVE             Clave del usuario zabbix en la BD (default: aleatoria)
  --db-root-pass CLAVE        Clave de root de MySQL/MariaDB si no entra por socket
  --agent IP_O_HOST           Instala SOLO el Agent 2 apuntando a ese Zabbix server

Ejemplos:
  curl -sSL .../install.sh | sudo bash
  curl -sSL .../install.sh | sudo bash -s -- --version 7.4 --tz America/Guayaquil
  curl -sSL .../install.sh | sudo bash -s -- --agent 10.0.0.5
EOF
}

while [ $# -gt 0 ]; do
  case "$1" in
    --version)       ZBX_VERSION="$2"; shift 2 ;;
    --port)          ZBX_PORT="$2"; shift 2 ;;
    --tz)            ZBX_TZ="$2"; shift 2 ;;
    --db-pass)       ZBX_DB_PASS="$2"; shift 2 ;;
    --db-root-pass)  ZBX_DB_ROOT_PASS="$2"; shift 2 ;;
    --agent)         AGENT_ONLY="$2"; shift 2 ;;
    -h|--help)       usage; exit 0 ;;
    *) echo "Opción desconocida: $1"; echo; usage; exit 1 ;;
  esac
done

msg() { echo ""; echo ">>> $*"; }
die() { echo "ERROR: $*" >&2; exit 1; }

# Los .conf de Zabbix traen la línea de documentación (# DBName=) junto a la activa:
# se borra la activa y se añade al final para no acabar con la clave duplicada.
set_conf() {
  local file=$1 key=$2 value=$3
  sed -i "/^${key}=/d" "$file"
  echo "${key}=${value}" >> "$file"
}

[ "$(id -u)" -eq 0 ] || die "Ejecuta como root (sudo)"

case "$ZBX_DB_PASS" in
  *\'*|*\\*) die "La clave de la BD no puede llevar comillas simples ni backslash" ;;
esac

# ------------------------------------------------------------------ detectar OS
. /etc/os-release
case "$ID" in
  debian)   OSCODE="debian${VERSION_ID%%.*}";   DISTS="debian" ;;
  ubuntu)   OSCODE="ubuntu${VERSION_ID}";       DISTS="ubuntu" ;;
  raspbian) OSCODE="raspbian${VERSION_ID%%.*}"; DISTS="raspbian" ;;
  *) die "Distro no soportada: $ID (solo Debian, Ubuntu y Raspbian)" ;;
esac

# Algunas ramas publican arm64 en un árbol aparte
if [ "$(dpkg --print-architecture)" = "arm64" ]; then
  DISTS="${DISTS}-arm64 $DISTS"
fi

export DEBIAN_FRONTEND=noninteractive

msg "Zabbix ${ZBX_VERSION} sobre ${PRETTY_NAME} (${OSCODE})"
apt-get update -qq
apt-get install -y -qq curl wget gnupg ca-certificates openssl >/dev/null

# ----------------------------------------------------- localizar zabbix-release
# El layout del repo cambia entre ramas: 7.0 sirve desde /<dist>/, 7.2+ desde /release/<dist>/
DEB_URL=""
for dist in $DISTS; do
  for prefix in "release/" ""; do
    url="https://repo.zabbix.com/zabbix/${ZBX_VERSION}/${prefix}${dist}/pool/main/z/zabbix-release/zabbix-release_latest_${ZBX_VERSION}+${OSCODE}_all.deb"
    if curl -fsI "$url" >/dev/null 2>&1; then DEB_URL="$url"; break 2; fi
  done
done
[ -n "$DEB_URL" ] || die "repo.zabbix.com no publica Zabbix ${ZBX_VERSION} para ${OSCODE}"

msg "Agregando el repositorio oficial"
tmpdeb=$(mktemp --suffix=.deb)
curl -fsSL "$DEB_URL" -o "$tmpdeb"
dpkg -i "$tmpdeb" >/dev/null
rm -f "$tmpdeb"
apt-get update -qq

# ================================================================= modo agente
if [ -n "$AGENT_ONLY" ]; then
  msg "Instalando Zabbix Agent 2 (server: ${AGENT_ONLY})"
  apt-get install -y -qq zabbix-agent2 >/dev/null
  apt-get install -y -qq 'zabbix-agent2-plugin-*' >/dev/null 2>&1 || true

  conf=/etc/zabbix/zabbix_agent2.conf
  HOSTNAME_FQDN=$(hostname -f 2>/dev/null || hostname)
  set_conf "$conf" Server "$AGENT_ONLY"
  set_conf "$conf" ServerActive "$AGENT_ONLY"
  set_conf "$conf" Hostname "$HOSTNAME_FQDN"

  systemctl enable zabbix-agent2 >/dev/null 2>&1
  systemctl restart zabbix-agent2

  if ufw status 2>/dev/null | grep -q "^Status: active"; then
    ufw allow 10050/tcp >/dev/null
  fi

  echo ""
  echo "=================================================="
  echo " Zabbix Agent 2 instalado"
  echo " Hostname: ${HOSTNAME_FQDN}"
  echo " Server:   ${AGENT_ONLY}"
  echo "=================================================="
  systemctl is-active zabbix-agent2
  exit 0
fi

# =============================================== instalación server + frontend
msg "Instalando paquetes de Zabbix"
apt-get install -y -qq zabbix-server-mysql zabbix-frontend-php zabbix-nginx-conf \
                       zabbix-sql-scripts zabbix-agent2 >/dev/null
apt-get install -y -qq 'zabbix-agent2-plugin-*' >/dev/null 2>&1 || true

# --------------------------------------------------------------- base de datos
if ! command -v mysqld >/dev/null 2>&1 && ! command -v mariadbd >/dev/null 2>&1; then
  msg "Instalando MariaDB"
  apt-get install -y -qq mariadb-server >/dev/null
fi
systemctl enable mariadb >/dev/null 2>&1 || systemctl enable mysql >/dev/null 2>&1 || true
systemctl start mariadb >/dev/null 2>&1 || systemctl start mysql >/dev/null 2>&1 || true

if [ -n "$ZBX_DB_ROOT_PASS" ]; then
  MYSQL_ROOT="mysql -uroot -p${ZBX_DB_ROOT_PASS}"
else
  MYSQL_ROOT="mysql -uroot"
fi
$MYSQL_ROOT -e "SELECT 1" >/dev/null 2>&1 || \
  die "No se puede entrar a MySQL/MariaDB como root — reintenta con --db-root-pass CLAVE"

# Si ya hay esquema, se conserva y se reutiliza la clave guardada
TABLES=$($MYSQL_ROOT -N -B -e \
  "SELECT COUNT(*) FROM information_schema.tables WHERE table_schema='${ZBX_DB_NAME}'" 2>/dev/null || echo 0)
[ -n "$TABLES" ] || TABLES=0

if [ -z "$ZBX_DB_PASS" ]; then
  if [ "$TABLES" -gt 0 ] && [ -f "$CREDS_FILE" ]; then
    ZBX_DB_PASS=$(awk -F': *' '/^DB pass/{print $2; exit}' "$CREDS_FILE")
  fi
  [ -n "$ZBX_DB_PASS" ] || ZBX_DB_PASS=$(openssl rand -base64 32 | tr -dc 'A-Za-z0-9' | cut -c1-20)
fi

msg "Preparando la base de datos ${ZBX_DB_NAME}"
$MYSQL_ROOT <<SQL
CREATE DATABASE IF NOT EXISTS \`${ZBX_DB_NAME}\` CHARACTER SET utf8mb4 COLLATE utf8mb4_bin;
CREATE USER IF NOT EXISTS '${ZBX_DB_USER}'@'localhost' IDENTIFIED BY '${ZBX_DB_PASS}';
ALTER USER '${ZBX_DB_USER}'@'localhost' IDENTIFIED BY '${ZBX_DB_PASS}';
GRANT ALL PRIVILEGES ON \`${ZBX_DB_NAME}\`.* TO '${ZBX_DB_USER}'@'localhost';
FLUSH PRIVILEGES;
SQL

if [ "$TABLES" -gt 0 ]; then
  msg "El esquema ya existe (${TABLES} tablas): no se reimporta"
else
  # La ruta del dump cambia entre ramas (7.0: /usr/share/zabbix-sql-scripts, 7.2+: /usr/share/zabbix/sql-scripts)
  SQLGZ=""
  for f in /usr/share/zabbix-sql-scripts/mysql/server.sql.gz \
           /usr/share/zabbix/sql-scripts/mysql/server.sql.gz; do
    [ -f "$f" ] && SQLGZ="$f" && break
  done
  [ -n "$SQLGZ" ] || SQLGZ=$(find /usr/share -path '*mysql*' -name 'server.sql.gz' 2>/dev/null | sed -n 1p)
  [ -n "$SQLGZ" ] || die "No se encontró server.sql.gz (paquete zabbix-sql-scripts)"

  msg "Importando el esquema desde ${SQLGZ} — tarda un par de minutos"
  $MYSQL_ROOT -e "SET GLOBAL log_bin_trust_function_creators = 1" 2>/dev/null || true
  zcat "$SQLGZ" | $MYSQL_ROOT --default-character-set=utf8mb4 "$ZBX_DB_NAME"
  $MYSQL_ROOT -e "SET GLOBAL log_bin_trust_function_creators = 0" 2>/dev/null || true
fi

# -------------------------------------------------------------- zabbix-server
msg "Configurando zabbix-server"
SRVCONF=/etc/zabbix/zabbix_server.conf
set_conf "$SRVCONF" DBName "$ZBX_DB_NAME"
set_conf "$SRVCONF" DBUser "$ZBX_DB_USER"
set_conf "$SRVCONF" DBPassword "$ZBX_DB_PASS"
chmod 640 "$SRVCONF"

# ------------------------------------------------------------------- frontend
msg "Configurando nginx y PHP (zona horaria ${ZBX_TZ})"
NGXCONF=/etc/zabbix/nginx.conf
sed -i -e "s|^\s*#\s*listen\s.*|        listen ${ZBX_PORT};|" \
       -e "s|^\s*#\s*server_name\s.*|        server_name _;|" \
       -e "s|^\s*listen\s\+[0-9]\+;|        listen ${ZBX_PORT};|" "$NGXCONF"

# El postinst crea estos enlaces, pero se verifican por si nginx/php llegaron después
if [ -d /etc/nginx/conf.d ] && [ ! -e /etc/nginx/conf.d/zabbix.conf ]; then
  ln -s "$NGXCONF" /etc/nginx/conf.d/zabbix.conf
fi
for pool in /etc/php/*/fpm/pool.d; do
  if [ -d "$pool" ] && [ ! -e "$pool/zabbix-php-fpm.conf" ]; then
    ln -sf /etc/zabbix/php-fpm.conf "$pool/zabbix-php-fpm.conf"
  fi
done

# El sitio default de nginx ocupa el 80 como default_server
if [ "$ZBX_PORT" = "80" ] && [ -e /etc/nginx/sites-enabled/default ]; then
  rm -f /etc/nginx/sites-enabled/default
  echo "    se deshabilitó /etc/nginx/sites-enabled/default para liberar el puerto 80"
fi

# El php-fpm.conf de Zabbix no trae date.timezone y el frontend lo exige
PHPCONF=/etc/zabbix/php-fpm.conf
if [ -f "$PHPCONF" ]; then
  if grep -q 'date.timezone' "$PHPCONF"; then
    sed -i "s|^\s*;\?\s*php_value\[date.timezone\].*|php_value[date.timezone] = ${ZBX_TZ}|" "$PHPCONF"
  else
    echo "php_value[date.timezone] = ${ZBX_TZ}" >> "$PHPCONF"
  fi
fi

# Preconfigurar el frontend para saltarse el asistente de instalación
WEBCONF=/etc/zabbix/web/zabbix.conf.php
mkdir -p /etc/zabbix/web
cat > "$WEBCONF" <<PHPEOF
<?php
// Zabbix GUI configuration file.

\$DB['TYPE']				= 'MYSQL';
\$DB['SERVER']			= 'localhost';
\$DB['PORT']				= '0';
\$DB['DATABASE']			= '${ZBX_DB_NAME}';
\$DB['USER']				= '${ZBX_DB_USER}';
\$DB['PASSWORD']			= '${ZBX_DB_PASS}';

// Schema name. Used for PostgreSQL.
\$DB['SCHEMA']			= '';

// Used for TLS connection.
\$DB['ENCRYPTION']		= false;
\$DB['KEY_FILE']			= '';
\$DB['CERT_FILE']		= '';
\$DB['CA_FILE']			= '';
\$DB['VERIFY_HOST']		= true;
\$DB['CIPHER_LIST']		= '';

// Vault configuration. Used if database credentials are stored in Vault secrets manager.
\$DB['VAULT']			= '';
\$DB['VAULT_URL']		= '';
\$DB['VAULT_PREFIX']		= '';
\$DB['VAULT_DB_PATH']	= '';
\$DB['VAULT_TOKEN']		= '';
\$DB['VAULT_CERT_FILE']	= '';
\$DB['VAULT_KEY_FILE']	= '';

\$ZBX_SERVER_NAME		= '$(hostname)';

\$IMAGE_FORMAT_DEFAULT	= IMAGE_FORMAT_PNG;
PHPEOF
chown root:www-data "$WEBCONF"
chmod 640 "$WEBCONF"

# ------------------------------------------------------------------ servicios
PHPFPM=$(systemctl list-unit-files --type=service --no-legend 'php*fpm*.service' 2>/dev/null \
         | awk '/fpm/{print $1; exit}')
[ -n "$PHPFPM" ] || PHPFPM="php-fpm"

msg "Arrancando servicios"
nginx -t >/dev/null 2>&1 || die "nginx no valida la configuración (revisa ${NGXCONF})"
systemctl enable zabbix-server zabbix-agent2 nginx "$PHPFPM" >/dev/null 2>&1
systemctl restart "$PHPFPM"
systemctl restart nginx
systemctl restart zabbix-server zabbix-agent2

# MariaDB/MySQL más nuevos que lo soportado por la rama: el server no arranca sin este flag
sleep 3
if journalctl -u zabbix-server --since "-2 min" --no-pager 2>/dev/null | grep -qi "unsupported.*database"; then
  msg "Versión de BD fuera del rango soportado: habilitando AllowUnsupportedDBVersions"
  set_conf "$SRVCONF" AllowUnsupportedDBVersions 1
  systemctl restart zabbix-server
fi

# ------------------------------------------------------------------- firewall
if ufw status 2>/dev/null | grep -q "^Status: active"; then
  msg "Abriendo puertos en UFW (${ZBX_PORT}, 10050, 10051)"
  ufw allow "${ZBX_PORT}/tcp" >/dev/null
  ufw allow 10050/tcp >/dev/null
  ufw allow 10051/tcp >/dev/null
fi

# -------------------------------------------------------------------- resumen
IP=$(hostname -I 2>/dev/null | awk '{print $1}')
[ -n "$IP" ] || IP=$(hostname)
URL="http://${IP}"
[ "$ZBX_PORT" = "80" ] || URL="http://${IP}:${ZBX_PORT}"

cat > "$CREDS_FILE" <<EOF
Zabbix ${ZBX_VERSION} — instalado $(date '+%Y-%m-%d %H:%M')
Frontend: ${URL}
Login:    Admin / zabbix   (cambiar en el primer ingreso)
DB name:  ${ZBX_DB_NAME}
DB user:  ${ZBX_DB_USER}
DB pass:  ${ZBX_DB_PASS}
EOF
chmod 600 "$CREDS_FILE"

echo ""
echo "=================================================="
echo " Zabbix ${ZBX_VERSION} instalado"
echo " Frontend: ${URL}"
echo " Login:    Admin / zabbix"
echo " Claves:   ${CREDS_FILE}"
echo "=================================================="
systemctl is-active zabbix-server nginx "$PHPFPM" zabbix-agent2 | paste -sd' ' -
echo ""
