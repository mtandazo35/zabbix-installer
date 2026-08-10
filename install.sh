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
# El frontend hace setlocale() del idioma elegido y solo funciona si ese locale está
# GENERADO en el sistema; las imágenes cloud traen únicamente C, C.utf8 y POSIX.
# "auto" = todos los idiomas que ofrece el frontend instalado.
ZBX_LOCALES="${ZBX_LOCALES:-auto}"
AGENT_ONLY=""
CHECK_ONLY=""
LOCALES_ONLY=""
FORCE=""
CREDS_FILE="/root/zabbix-credentials.txt"

# Mínimos para server + frontend + base de datos en la misma máquina
MIN_RAM_MB=512
REC_RAM_MB=1900
MIN_DISK_MB=2048
REC_DISK_MB=5120

usage() {
  cat <<'EOF'
Instalador de Zabbix (server + frontend nginx + agent 2) para Debian/Ubuntu.

  --check                     Solo revisa requisitos y qué hay instalado, no cambia nada
  --force                     Continúa aunque falten requisitos o ya haya Zabbix instalado
  --version 7.0|7.2|7.4|8.0   Rama de Zabbix (default: 7.0 LTS)
  --port 80                   Puerto HTTP del frontend (default: 80)
  --tz America/Guayaquil      Zona horaria de PHP
  --locales "auto"            Locales del frontend: "auto" = todos los idiomas que
                              ofrece Zabbix, o una lista ("en_US.UTF-8 es_ES.UTF-8")
  --locales-only              Solo genera los locales y reinicia PHP-FPM (arregla el
                              aviso "Locale for language ... is not found")
  --db-pass CLAVE             Clave del usuario zabbix en la BD (default: aleatoria)
  --db-root-pass CLAVE        Clave de root de MySQL/MariaDB si no entra por socket
  --agent IP_O_HOST           Instala SOLO el Agent 2 apuntando a ese Zabbix server

Ejemplos:
  curl -sSL .../install.sh | sudo bash
  curl -sSL .../install.sh | sudo bash -s -- --check
  curl -sSL .../install.sh | sudo bash -s -- --version 7.4 --port 8080
  curl -sSL .../install.sh | sudo bash -s -- --locales-only
  curl -sSL .../install.sh | sudo bash -s -- --agent 10.0.0.5
EOF
}

while [ $# -gt 0 ]; do
  case "$1" in
    --check)         CHECK_ONLY=1; shift ;;
    --force)         FORCE=1; shift ;;
    --locales-only)  LOCALES_ONLY=1; shift ;;
    --version)       ZBX_VERSION="$2"; shift 2 ;;
    --port)          ZBX_PORT="$2"; shift 2 ;;
    --tz)            ZBX_TZ="$2"; shift 2 ;;
    --locales)       ZBX_LOCALES="$2"; shift 2 ;;
    --db-pass)       ZBX_DB_PASS="$2"; shift 2 ;;
    --db-root-pass)  ZBX_DB_ROOT_PASS="$2"; shift 2 ;;
    --agent)         AGENT_ONLY="$2"; shift 2 ;;
    -h|--help)       usage; exit 0 ;;
    *) echo "Opción desconocida: $1"; echo; usage; exit 1 ;;
  esac
done

msg() { echo ""; echo ">>> $*"; }
die() { echo "ERROR: $*" >&2; exit 1; }

FAILS=0
WARNS=0
ok()   { echo "  [ ok ] $*"; }
warn() { echo "  [warn] $*"; WARNS=$((WARNS+1)); }
bad()  { echo "  [FALLA] $*"; FAILS=$((FAILS+1)); }

is_num() { case "$1" in ''|*[!0-9]*) return 1 ;; *) return 0 ;; esac }

# Los .conf de Zabbix traen la línea de documentación (# DBName=) junto a la activa:
# se borra la activa y se añade al final para no acabar con la clave duplicada.
set_conf() {
  local file=$1 key=$2 value=$3
  sed -i "/^${key}=/d" "$file"
  echo "${key}=${value}" >> "$file"
}

# HEAD sobre una URL con lo que haya disponible
http_head() {
  if command -v curl >/dev/null 2>&1; then
    curl -fsI --max-time 15 "$1" >/dev/null 2>&1
  else
    wget -q --spider --timeout=15 "$1" >/dev/null 2>&1
  fi
}
have_http() { command -v curl >/dev/null 2>&1 || command -v wget >/dev/null 2>&1; }

# Quién escucha en un puerto TCP (vacío si está libre o no se puede saber)
port_owner() {
  ss -Hltnp 2>/dev/null | awk -v p="[:.]$1\$" '$4 ~ p' \
    | sed -n 's/.*users:(("\([^"]*\)".*/\1/p' | sed -n 1p
}
port_busy() {
  ss -Hltn 2>/dev/null | awk -v p="[:.]$1\$" '$4 ~ p {found=1} END{exit !found}'
}

pkg_installed() {
  dpkg-query -W -f='${Status}' "$1" 2>/dev/null | grep -q "install ok installed"
}

zbx_server_installed() {
  pkg_installed zabbix-server-mysql && return 0
  pkg_installed zabbix-server-pgsql && return 0
  command -v zabbix_server >/dev/null 2>&1 && return 0
  [ -f /lib/systemd/system/zabbix-server.service ] && return 0
  [ -f /etc/systemd/system/zabbix-server.service ] && return 0
  return 1
}

zbx_agent_installed() {
  pkg_installed zabbix-agent2 && return 0
  pkg_installed zabbix-agent && return 0
  command -v zabbix_agent2 >/dev/null 2>&1 && return 0
  return 1
}

# ------------------------------------------------------------------- locales
# 'locale -a' imprime en_US.utf8 para el locale en_US.UTF-8: se normaliza para comparar
locale_present() {
  local want
  want=$(echo "$1" | tr 'A-Z' 'a-z' | tr -d '-')
  locale -a 2>/dev/null | tr 'A-Z' 'a-z' | tr -d '-' | grep -qxF "$want"
}

# Idiomas que ofrece el frontend instalado (la ruta cambió de sitio en 7.2+)
frontend_locales() {
  local f
  for f in /usr/share/zabbix/ui/include/locales.inc.php \
           /usr/share/zabbix/include/locales.inc.php; do
    if [ -f "$f" ]; then
      sed -n "s/^[[:space:]]*'\([a-z][a-z]_[A-Z][A-Z]\)'[[:space:]]*=>.*/\1.UTF-8/p" "$f" | sort -u
      return 0
    fi
  done
  return 1
}

# Genera los locales que falten. Solo toca /etc/locale.gen: no cambia el LANG
# del sistema, que es lo único que necesita gettext para traducir el frontend.
ensure_locales() {
  local wanted="$1" want charset name entry pending=0 skipped="" still="" checklist=""

  command -v locale-gen >/dev/null 2>&1 || apt-get install -y -qq locales >/dev/null
  [ -f /etc/locale.gen ] || touch /etc/locale.gen

  for want in $wanted; do
    case "$want" in
      *.*) charset=${want#*.} ;;
      *)   want="${want}.UTF-8"; charset="UTF-8" ;;
    esac

    # glibc solo genera lo que figure en su lista SUPPORTED: pedirle otra cosa hace
    # fallar a locale-gen y con set -e se llevaría por delante al instalador. Además
    # algunos locales solo existen sin el sufijo de charset (fa_IR UTF-8, vi_VN UTF-8).
    entry="${want} ${charset}"
    if [ -f /usr/share/i18n/SUPPORTED ]; then
      if grep -q "^${want} " /usr/share/i18n/SUPPORTED; then
        entry="${want} ${charset}"
      elif grep -q "^${want%%.*} ${charset}\$" /usr/share/i18n/SUPPORTED; then
        entry="${want%%.*} ${charset}"
      else
        skipped="${skipped} ${want}"
        continue
      fi
    fi

    name=${entry% *}
    checklist="${checklist} ${name}"
    locale_present "$name" && continue

    if grep -qE "^[#[:space:]]*${name} " /etc/locale.gen; then
      sed -i "s|^[#[:space:]]*${name} .*|${entry}|" /etc/locale.gen
    else
      echo "$entry" >> /etc/locale.gen
    fi
    pending=$((pending+1))
  done

  if [ -n "$skipped" ]; then
    echo "    glibc no soporta estos locales, se omiten:${skipped}"
  fi

  if [ "$pending" -eq 0 ]; then
    msg "Los locales del frontend ya estaban generados"
    return 0
  fi

  msg "Generando ${pending} locale(s) del frontend — tarda un momento"
  locale-gen >/dev/null 2>&1 || echo "    locale-gen reportó errores, se verifica el resultado"

  for name in $checklist; do
    locale_present "$name" || still="${still} ${name}"
  done
  if [ -n "$still" ]; then
    echo "    quedaron sin generar:${still}"
  else
    echo "    todos los idiomas del frontend quedaron disponibles"
  fi
}

php_fpm_unit() {
  local u
  u=$(systemctl list-unit-files --type=service --no-legend 'php*fpm*.service' 2>/dev/null \
      | awk '/fpm/{print $1; exit}')
  [ -n "$u" ] && echo "$u" || echo "php-fpm"
}

# Lista de locales a generar según --locales
resolve_locales() {
  local list=""
  if [ "$ZBX_LOCALES" = "auto" ]; then
    list=$(frontend_locales 2>/dev/null | tr '\n' ' ' || true)
    [ -n "$list" ] || list="en_US.UTF-8 es_ES.UTF-8"
  else
    list="$ZBX_LOCALES"
  fi
  # en_US es el idioma por defecto del frontend: siempre tiene que estar
  case " $list " in *" en_US.UTF-8 "*) : ;; *) list="en_US.UTF-8 $list" ;; esac
  echo "$list"
}

[ "$(id -u)" -eq 0 ] || die "Ejecuta como root (sudo)"

# ============================================== arreglo puntual de los locales
if [ -n "$LOCALES_ONLY" ]; then
  export DEBIAN_FRONTEND=noninteractive
  LOC=$(resolve_locales)
  msg "Locales solicitados: ${LOC}"
  ensure_locales "$LOC"
  PHPFPM=$(php_fpm_unit)
  systemctl restart "$PHPFPM" 2>/dev/null || warn "no se pudo reiniciar ${PHPFPM}"
  echo ""
  echo "=================================================="
  echo " Locales generados. Recarga el frontend (Ctrl+F5)"
  echo " PHP-FPM reiniciado: ${PHPFPM}"
  echo "=================================================="
  echo ""
  exit 0
fi

# ------------------------------------------------------------- validar entrada
case "$ZBX_VERSION" in
  [0-9]*.[0-9]*) : ;;
  *) die "Rama de Zabbix inválida: '${ZBX_VERSION}' (formato esperado: 7.0)" ;;
esac
is_num "$ZBX_PORT" && [ "$ZBX_PORT" -ge 1 ] && [ "$ZBX_PORT" -le 65535 ] || \
  die "Puerto inválido: '${ZBX_PORT}'"
case "$ZBX_DB_PASS" in
  *\'*|*\\*) die "La clave de la BD no puede llevar comillas simples ni backslash" ;;
esac

# ------------------------------------------------------------------ detectar OS
[ -r /etc/os-release ] || die "No existe /etc/os-release: sistema no identificable"
. /etc/os-release
case "$ID" in
  debian)   OSCODE="debian${VERSION_ID%%.*}"; DISTS="debian" ;;
  ubuntu)   OSCODE="ubuntu${VERSION_ID}";     DISTS="ubuntu" ;;
  # El árbol raspbian etiqueta sus paquetes como debianNN, no raspbianNN
  raspbian) OSCODE="debian${VERSION_ID%%.*}"; DISTS="raspbian" ;;
  *) die "Distro no soportada: ${ID:-desconocida} (solo Debian, Ubuntu y Raspbian)" ;;
esac
ARCH=$(dpkg --print-architecture)
# Algunas ramas publican arm64 en un árbol aparte
if [ "$ARCH" = "arm64" ]; then
  DISTS="${DISTS}-arm64 $DISTS"
fi

# Un agente pesa mucho menos que el stack completo
if [ -n "$AGENT_ONLY" ]; then
  MIN_RAM_MB=64; REC_RAM_MB=128; MIN_DISK_MB=128; REC_DISK_MB=512
fi

# ================================================================== REVISIÓN
echo ""
echo "=================================================="
echo " Revisión previa — Zabbix ${ZBX_VERSION}"
echo "=================================================="
echo ""
echo "Sistema:"

ok "${PRETTY_NAME:-$ID $VERSION_ID} — ${ARCH}"

if [ -z "$VERSION_ID" ]; then
  bad "la distro no declara VERSION_ID (¿testing/sid?): Zabbix no publica paquetes para ella"
else
  case "$ID" in
    debian|raspbian)
      if is_num "${VERSION_ID%%.*}" && [ "${VERSION_ID%%.*}" -lt 11 ]; then
        warn "${ID} ${VERSION_ID} está fuera de soporte: conviene actualizar el sistema"
      fi ;;
    ubuntu)
      if is_num "${VERSION_ID%%.*}" && [ "${VERSION_ID%%.*}" -lt 20 ]; then
        warn "Ubuntu ${VERSION_ID} está fuera de soporte: conviene actualizar el sistema"
      fi ;;
  esac
fi

if [ -d /run/systemd/system ]; then
  ok "systemd activo"
else
  bad "no hay systemd corriendo: los servicios de Zabbix no se podrían gestionar"
fi

if [ "$ARCH" = "amd64" ] || [ "$ARCH" = "arm64" ]; then
  ok "arquitectura ${ARCH} soportada"
else
  warn "arquitectura ${ARCH}: puede que Zabbix no publique paquetes para ella"
fi

# ------------------------------------------------------------------- recursos
echo ""
echo "Recursos:"

RAM_MB=$(awk '/^MemTotal:/{print int($2/1024)}' /proc/meminfo 2>/dev/null || echo 0)
is_num "$RAM_MB" || RAM_MB=0
if [ "$RAM_MB" -lt "$MIN_RAM_MB" ]; then
  bad "RAM ${RAM_MB} MB: por debajo del mínimo de ${MIN_RAM_MB} MB"
elif [ "$RAM_MB" -lt "$REC_RAM_MB" ]; then
  warn "RAM ${RAM_MB} MB: justa para server + frontend + base de datos (recomendado ${REC_RAM_MB}+ MB)"
else
  ok "RAM ${RAM_MB} MB"
fi

CPUS=$(nproc 2>/dev/null || echo 1)
if [ "$CPUS" -lt 2 ] && [ -z "$AGENT_ONLY" ]; then
  warn "${CPUS} vCPU: Zabbix rinde mejor con 2 o más"
else
  ok "${CPUS} vCPU"
fi

DISK_TARGET=/var
[ -d /var ] || DISK_TARGET=/
DISK_MB=$(df -Pm "$DISK_TARGET" 2>/dev/null | awk 'NR==2{print $4}')
is_num "$DISK_MB" || DISK_MB=0
if [ "$DISK_MB" -lt "$MIN_DISK_MB" ]; then
  bad "espacio libre en ${DISK_TARGET}: ${DISK_MB} MB (mínimo ${MIN_DISK_MB} MB)"
elif [ "$DISK_MB" -lt "$REC_DISK_MB" ]; then
  warn "espacio libre en ${DISK_TARGET}: ${DISK_MB} MB (recomendado ${REC_DISK_MB}+ MB para el histórico)"
else
  ok "espacio libre en ${DISK_TARGET}: ${DISK_MB} MB"
fi

if [ -z "$AGENT_ONLY" ]; then
  if [ -f "/usr/share/zoneinfo/${ZBX_TZ}" ]; then
    ok "zona horaria ${ZBX_TZ}"
  else
    bad "zona horaria inválida: ${ZBX_TZ} (no existe /usr/share/zoneinfo/${ZBX_TZ})"
  fi

  # Las imágenes cloud solo traen C/POSIX y el frontend no puede traducir sin locales
  if locale_present en_US.UTF-8; then
    ok "locale en_US.UTF-8 generado"
  else
    ok "locales del frontend sin generar (típico en imágenes cloud): el instalador los genera"
  fi
fi

# --------------------------------------------------------------------- puertos
echo ""
echo "Puertos y servicios:"

if ! command -v ss >/dev/null 2>&1; then
  warn "sin 'ss' (iproute2): no se puede comprobar qué ocupa los puertos"
else
  if [ -n "$AGENT_ONLY" ]; then
    CHECK_PORTS="10050"
  else
    CHECK_PORTS="${ZBX_PORT} 10051 10050"
  fi
  for p in $CHECK_PORTS; do
    if port_busy "$p"; then
      owner=$(port_owner "$p")
      case "$owner" in
        nginx|zabbix_server|zabbix_agent2)
          ok "puerto ${p} ocupado por ${owner} (parte de esta instalación)" ;;
        "")
          warn "puerto ${p} ocupado por un proceso no identificado" ;;
        *)
          bad "puerto ${p} ocupado por '${owner}': libéralo o usa otro puerto" ;;
      esac
    else
      ok "puerto ${p} libre"
    fi
  done
fi

if pgrep -x apt >/dev/null 2>&1 || pgrep -x apt-get >/dev/null 2>&1 || pgrep -x dpkg >/dev/null 2>&1; then
  bad "hay otro apt/dpkg corriendo: espera a que termine"
else
  ok "apt/dpkg libres"
fi

# --------------------------------------------------- disponibilidad del paquete
echo ""
echo "Repositorio oficial:"

# El layout cambia entre ramas: 7.0 sirve desde /<distro>/, 7.2+ desde /release/<distro>/
DEB_URL=""
if have_http; then
  for dist in $DISTS; do
    for prefix in "release/" ""; do
      url="https://repo.zabbix.com/zabbix/${ZBX_VERSION}/${prefix}${dist}/pool/main/z/zabbix-release/zabbix-release_latest_${ZBX_VERSION}+${OSCODE}_all.deb"
      if http_head "$url"; then DEB_URL="$url"; break 2; fi
    done
  done
  if [ -n "$DEB_URL" ]; then
    ok "Zabbix ${ZBX_VERSION} disponible para ${OSCODE}"
  else
    bad "repo.zabbix.com no publica Zabbix ${ZBX_VERSION} para ${OSCODE} (¿rama o versión de OS equivocada?)"
  fi
else
  warn "sin curl ni wget: la disponibilidad se verificará tras instalarlos"
fi

# --------------------------------------------------------- qué hay ya instalado
echo ""
echo "Instalación existente:"

ZBX_PRESENT=""
if zbx_server_installed; then
  ZBX_PRESENT=1
  ver=$(zabbix_server -V 2>/dev/null | sed -n 1p || true)
  ok "Zabbix server YA instalado${ver:+: $ver}"
  for unit in zabbix-server nginx zabbix-agent2; do
    state=$(systemctl is-active "$unit" 2>/dev/null || true)
    echo "         ${unit}: ${state:-no instalado}"
  done
  if [ -f "$CREDS_FILE" ]; then
    echo "         credenciales: ${CREDS_FILE}"
  fi
elif zbx_agent_installed; then
  ok "solo el agente está instalado (no hay server)"
else
  ok "no hay Zabbix instalado"
fi

if [ -z "$AGENT_ONLY" ]; then
  if command -v mysql >/dev/null 2>&1; then
    if [ -n "$ZBX_DB_ROOT_PASS" ]; then
      MYSQL_ROOT="mysql -uroot -p${ZBX_DB_ROOT_PASS}"
    else
      MYSQL_ROOT="mysql -uroot"
    fi
    if $MYSQL_ROOT -e "SELECT 1" >/dev/null 2>&1; then
      dbver=$($MYSQL_ROOT -N -B -e "SELECT VERSION()" 2>/dev/null || true)
      ok "base de datos accesible como root (${dbver})"
      t=$($MYSQL_ROOT -N -B -e "SELECT COUNT(*) FROM information_schema.tables WHERE table_schema='${ZBX_DB_NAME}'" 2>/dev/null || echo 0)
      is_num "$t" || t=0
      if [ "$t" -gt 0 ]; then
        warn "ya existe la base '${ZBX_DB_NAME}' con ${t} tablas: se reutilizará sin reimportar"
      fi
    else
      warn "hay cliente MySQL pero root no entra: usa --db-root-pass si el motor ya está instalado"
    fi
  else
    ok "sin motor de base de datos: se instalará MariaDB"
  fi
fi

# ------------------------------------------------------------------- veredicto
echo ""
echo "--------------------------------------------------"
echo " Resultado: ${FAILS} falla(s), ${WARNS} advertencia(s)"
echo "--------------------------------------------------"

if [ -n "$CHECK_ONLY" ]; then
  echo ""
  if [ "$FAILS" -gt 0 ]; then
    echo "El sistema NO cumple los requisitos para instalar Zabbix ${ZBX_VERSION}."
    exit 1
  fi
  echo "El sistema cumple los requisitos para instalar Zabbix ${ZBX_VERSION}."
  if [ -n "$ZBX_PRESENT" ]; then
    echo "Ojo: ya hay una instalación de Zabbix; una corrida normal no la tocaría."
  fi
  exit 0
fi

if [ "$FAILS" -gt 0 ]; then
  if [ -n "$FORCE" ]; then
    msg "${FAILS} requisito(s) sin cumplir — se continúa porque se pasó --force"
  else
    echo ""
    die "${FAILS} requisito(s) sin cumplir. Corrígelos, o usa --force para instalar de todos modos."
  fi
fi

# No reinstalar encima de una instalación existente
if [ -n "$ZBX_PRESENT" ] && [ -z "$AGENT_ONLY" ] && [ -z "$FORCE" ]; then
  echo ""
  echo "=================================================="
  echo " Zabbix ya está instalado: no se modifica nada"
  echo "=================================================="
  echo " --force          reconfigura sobre lo ya instalado"
  echo " --check          solo muestra estado y requisitos"
  echo " --locales-only   arregla el aviso de locales del frontend"
  echo ""
  exit 0
fi

if [ -n "$AGENT_ONLY" ] && zbx_agent_installed && [ -z "$FORCE" ]; then
  msg "El Agent 2 ya está instalado: solo se ajustará a qué server apunta"
fi

# ================================================================= INSTALACIÓN
export DEBIAN_FRONTEND=noninteractive

msg "Instalando Zabbix ${ZBX_VERSION} en ${PRETTY_NAME} (${OSCODE})"
apt-get update -qq
apt-get install -y -qq curl wget gnupg ca-certificates openssl >/dev/null

# Si en la revisión no había cliente HTTP, ahora sí se puede resolver la URL
if [ -z "$DEB_URL" ]; then
  for dist in $DISTS; do
    for prefix in "release/" ""; do
      url="https://repo.zabbix.com/zabbix/${ZBX_VERSION}/${prefix}${dist}/pool/main/z/zabbix-release/zabbix-release_latest_${ZBX_VERSION}+${OSCODE}_all.deb"
      if http_head "$url"; then DEB_URL="$url"; break 2; fi
    done
  done
  [ -n "$DEB_URL" ] || die "repo.zabbix.com no publica Zabbix ${ZBX_VERSION} para ${OSCODE}"
fi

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
is_num "$TABLES" || TABLES=0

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

# Locales del frontend: sin ellos Zabbix avisa "Locale for language ... is not found"
# y no puede traducir la interfaz al cambiar de idioma.
ensure_locales "$(resolve_locales)"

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
PHPFPM=$(php_fpm_unit)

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
