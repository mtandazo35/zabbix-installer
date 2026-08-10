#!/bin/bash
#
# agent.sh - Un solo enlace para instalar el Zabbix Agent en cualquier Linux.
# Detecta distro, versión y arquitectura, y elige el paquete que corresponde.
#
# Uso: curl -sSL https://raw.githubusercontent.com/mtandazo35/zabbix-installer/main/agent.sh | sudo bash -s -- 10.0.0.5
#
set -e

ZBX_SERVER="${ZBX_SERVER:-}"
ZBX_VERSION="${ZBX_VERSION:-7.0}"
ZBX_HOSTNAME="${ZBX_HOSTNAME:-}"
ZBX_METADATA="${ZBX_METADATA:-}"
PASSIVE_ONLY=""
CHECK_ONLY=""
FORCE=""

usage() {
  cat <<'EOF'
Instala el Zabbix Agent 2 (o el Agent 1 si la plataforma no tiene el 2) detectando
distro, versión y arquitectura. Un mismo enlace sirve para toda la flota Linux.

  <IP_O_HOST>            Zabbix server (primer argumento, o --server)
  --server IP_O_HOST     Igual que el argumento posicional
  --hostname NOMBRE      Nombre del host en Zabbix (default: FQDN de la máquina)
  --version 7.0          Rama de Zabbix (default: 7.0 LTS)
  --metadata TEXTO       HostMetadata, para autoregistro en el server
  --passive-only         Solo modo pasivo (no configura ServerActive)
  --check                Solo detecta el sistema y qué instalaría, sin cambiar nada
  --force                Reinstala el paquete aunque el agente ya esté presente

Ejemplos:
  curl -sSL .../agent.sh | sudo bash -s -- 10.0.0.5
  curl -sSL .../agent.sh | sudo bash -s -- 10.0.0.5 --hostname router-quevedo
  curl -sSL .../agent.sh | sudo bash -s -- --check
EOF
}

while [ $# -gt 0 ]; do
  case "$1" in
    --server)        ZBX_SERVER="$2"; shift 2 ;;
    --hostname)      ZBX_HOSTNAME="$2"; shift 2 ;;
    --version)       ZBX_VERSION="$2"; shift 2 ;;
    --metadata)      ZBX_METADATA="$2"; shift 2 ;;
    --passive-only)  PASSIVE_ONLY=1; shift ;;
    --check)         CHECK_ONLY=1; shift ;;
    --force)         FORCE=1; shift ;;
    -h|--help)       usage; exit 0 ;;
    -*) echo "Opción desconocida: $1"; echo; usage; exit 1 ;;
    *)  [ -z "$ZBX_SERVER" ] && ZBX_SERVER="$1" || { echo "Argumento de más: $1"; exit 1; }; shift ;;
  esac
done

msg() { echo ""; echo ">>> $*"; }
die() { echo "ERROR: $*" >&2; exit 1; }
ok()   { echo "  [ ok ] $*"; }
warn() { echo "  [warn] $*"; }

set_conf() {
  local file=$1 key=$2 value=$3
  sed -i "/^${key}=/d" "$file"
  echo "${key}=${value}" >> "$file"
}

http_head() {
  if command -v curl >/dev/null 2>&1; then
    curl -fsI --max-time 15 "$1" >/dev/null 2>&1
  else
    wget -q --spider --timeout=15 "$1" >/dev/null 2>&1
  fi
}

[ "$(id -u)" -eq 0 ] || die "Ejecuta como root (sudo)"
[ -r /etc/os-release ] || die "No existe /etc/os-release: sistema no identificable"
. /etc/os-release

case "$ZBX_VERSION" in
  [0-9]*.[0-9]*) : ;;
  *) die "Rama de Zabbix inválida: '${ZBX_VERSION}' (formato esperado: 7.0)" ;;
esac

# ------------------------------------------------------------------ arquitectura
ARCH_RAW=$(uname -m)
case "$ARCH_RAW" in
  x86_64|amd64)   DEB_ARCH=amd64; RPM_ARCH=x86_64 ;;
  aarch64|arm64)  DEB_ARCH=arm64; RPM_ARCH=aarch64 ;;
  armv7l|armv6l)  DEB_ARCH=armhf; RPM_ARCH=armv7hl ;;
  i386|i686)      DEB_ARCH=i386;  RPM_ARCH=i386 ;;
  *) die "Arquitectura no reconocida: ${ARCH_RAW}" ;;
esac

# ------------------------------------------------------- familia y versión del OS
# OSCODE/OSTAG son las etiquetas que usa Zabbix en los nombres de sus paquetes.
FAMILY=""; TREE=""; OSCODE=""; OSTAG=""; OSMAJOR=""; PM=""

# Los derivados no traen la versión del upstream en VERSION_ID: hay que traducirla
codename_to_debian() {
  case "$1" in
    buster) echo 10 ;; bullseye) echo 11 ;; bookworm) echo 12 ;;
    trixie) echo 13 ;; forky) echo 14 ;;
    *) return 1 ;;
  esac
}
codename_to_ubuntu() {
  case "$1" in
    focal) echo 20.04 ;; jammy) echo 22.04 ;; noble) echo 24.04 ;;
    plucky) echo 25.04 ;; questing) echo 25.10 ;; resolute) echo 26.04 ;;
    *) return 1 ;;
  esac
}

case "$ID" in
  debian)   FAMILY=deb; TREE=debian;   OSCODE="debian${VERSION_ID%%.*}" ;;
  # El árbol raspbian etiqueta sus paquetes como debianNN, no raspbianNN
  raspbian) FAMILY=deb; TREE=raspbian; OSCODE="debian${VERSION_ID%%.*}" ;;
  ubuntu)   FAMILY=deb; TREE=ubuntu;   OSCODE="ubuntu${VERSION_ID}" ;;
  rhel)     FAMILY=rpm; TREE=rhel;     OSMAJOR="${VERSION_ID%%.*}" ;;
  centos)   FAMILY=rpm; TREE=centos;   OSMAJOR="${VERSION_ID%%.*}" ;;
  rocky)    FAMILY=rpm; TREE=rocky;    OSMAJOR="${VERSION_ID%%.*}" ;;
  almalinux|alma) FAMILY=rpm; TREE=alma; OSMAJOR="${VERSION_ID%%.*}" ;;
  ol|oracle)      FAMILY=rpm; TREE=oracle; OSMAJOR="${VERSION_ID%%.*}" ;;
  amzn)     FAMILY=rpm; TREE=amazonlinux; OSMAJOR="${VERSION_ID}"; OSTAG="amzn${VERSION_ID}" ;;
  sles|sled) FAMILY=rpm; TREE=sles; OSMAJOR="${VERSION_ID%%.*}"; OSTAG="sles${VERSION_ID%%.*}" ;;
  *)
    # Derivados: se resuelve por ID_LIKE
    case " ${ID_LIKE:-} " in
      *ubuntu*)
        FAMILY=deb; TREE=ubuntu
        upstream=""
        if [ -r /etc/upstream-release/lsb-release ]; then
          upstream=$(. /etc/upstream-release/lsb-release 2>/dev/null; echo "${DISTRIB_RELEASE:-}")
        fi
        [ -n "$upstream" ] || upstream=$(codename_to_ubuntu "${UBUNTU_CODENAME:-${VERSION_CODENAME:-}}" || true)
        [ -n "$upstream" ] && OSCODE="ubuntu${upstream}" ;;
      *debian*)
        FAMILY=deb; TREE=debian
        upstream=$(codename_to_debian "${VERSION_CODENAME:-}" || true)
        if [ -z "$upstream" ] && [ -r /etc/debian_version ]; then
          dv=$(cat /etc/debian_version)
          case "$dv" in [0-9]*) upstream="${dv%%.*}" ;; esac
        fi
        [ -n "$upstream" ] && OSCODE="debian${upstream}" ;;
      *rhel*|*fedora*|*centos*)
        FAMILY=rpm; TREE=rhel; OSMAJOR="${VERSION_ID%%.*}" ;;
      *suse*)
        FAMILY=rpm; TREE=sles; OSMAJOR="${VERSION_ID%%.*}"; OSTAG="sles${VERSION_ID%%.*}" ;;
    esac ;;
esac

[ -n "$FAMILY" ] || die "Distro no soportada por los paquetes oficiales de Zabbix: ${PRETTY_NAME:-$ID}
Instala el agente desde el repositorio de tu distro, o mira https://www.zabbix.com/download_agents"

# Escape para casos raros: ZBX_OSCODE=debian12 fuerza la etiqueta del paquete
if [ -n "${ZBX_OSCODE:-}" ]; then
  OSCODE="$ZBX_OSCODE"
fi
if [ "$FAMILY" = "rpm" ] && [ -z "$OSTAG" ]; then
  OSTAG="el${OSMAJOR}"
fi
if [ "$FAMILY" = "deb" ] && [ -z "$OSCODE" ]; then
  die "No se pudo determinar la versión de Debian/Ubuntu equivalente a ${PRETTY_NAME:-$ID}
Pásala a mano con: ZBX_OSCODE=debian12 (o ubuntu22.04)"
fi

# Gestor de paquetes
if [ "$FAMILY" = "deb" ]; then
  PM=apt
elif command -v zypper >/dev/null 2>&1; then
  PM=zypper
elif command -v dnf >/dev/null 2>&1; then
  PM=dnf
elif command -v yum >/dev/null 2>&1; then
  PM=yum
else
  die "No se encontró apt, dnf, yum ni zypper"
fi

# --------------------------------------------------------- URL del repositorio
# El layout cambia entre ramas: 7.0 sirve desde /<tree>/..., 7.2+ desde /release/<tree>/...
REPO_URL=""
if [ "$FAMILY" = "deb" ]; then
  DIST_CANDIDATES="$TREE"
  [ "$DEB_ARCH" = "arm64" ] && DIST_CANDIDATES="${TREE}-arm64 $TREE"
  for dist in $DIST_CANDIDATES; do
    for prefix in "release/" ""; do
      u="https://repo.zabbix.com/zabbix/${ZBX_VERSION}/${prefix}${dist}/pool/main/z/zabbix-release/zabbix-release_latest_${ZBX_VERSION}+${OSCODE}_all.deb"
      if http_head "$u"; then REPO_URL="$u"; break 2; fi
    done
  done
else
  RPM_NAME="zabbix-release-latest-${ZBX_VERSION}.${OSTAG}.noarch.rpm"
  for u in \
    "https://repo.zabbix.com/zabbix/${ZBX_VERSION}/release/${TREE}/${OSMAJOR}/noarch/${RPM_NAME}" \
    "https://repo.zabbix.com/zabbix/${ZBX_VERSION}/${TREE}/${OSMAJOR}/${RPM_ARCH}/${RPM_NAME}" \
    "https://repo.zabbix.com/zabbix/${ZBX_VERSION}/${TREE}/${OSMAJOR}/noarch/${RPM_NAME}" ; do
    if http_head "$u"; then REPO_URL="$u"; break; fi
  done
fi

# ------------------------------------------------------------- agente existente
# El binario del Agent 1 es zabbix_agentd (no zabbix_agent) y en RHEL vive en /usr/sbin
AGENT_PRESENT=""
AGENT_BIN=""
if command -v zabbix_agent2 >/dev/null 2>&1; then
  AGENT_PRESENT=agent2; AGENT_BIN=$(command -v zabbix_agent2)
elif [ -x /usr/sbin/zabbix_agent2 ]; then
  AGENT_PRESENT=agent2; AGENT_BIN=/usr/sbin/zabbix_agent2
elif command -v zabbix_agentd >/dev/null 2>&1; then
  AGENT_PRESENT=agent; AGENT_BIN=$(command -v zabbix_agentd)
elif [ -x /usr/sbin/zabbix_agentd ]; then
  AGENT_PRESENT=agent; AGENT_BIN=/usr/sbin/zabbix_agentd
fi

# ===================================================================== resumen
echo ""
echo "=================================================="
echo " Zabbix Agent — detección del sistema"
echo "=================================================="
echo ""
ok "${PRETTY_NAME:-$ID $VERSION_ID}"
ok "arquitectura ${ARCH_RAW} → $([ "$FAMILY" = "deb" ] && echo "$DEB_ARCH" || echo "$RPM_ARCH")"
ok "paquetes $([ "$FAMILY" = "deb" ] && echo ".deb (${OSCODE})" || echo ".rpm (${TREE} ${OSMAJOR}, ${OSTAG})") vía ${PM}"

if [ -n "$REPO_URL" ]; then
  ok "repositorio: $(basename "$REPO_URL")"
else
  warn "repo.zabbix.com no publica la rama ${ZBX_VERSION} para este sistema"
fi

if [ -n "$AGENT_PRESENT" ]; then
  ver=$("$AGENT_BIN" -V 2>/dev/null | sed -n 1p || true)
  ok "ya instalado: zabbix-${AGENT_PRESENT}${ver:+ — $ver}"
else
  ok "no hay agente instalado"
fi

if [ -n "$CHECK_ONLY" ]; then
  echo ""
  if [ -z "$REPO_URL" ] && [ -z "$AGENT_PRESENT" ]; then
    echo "No se puede instalar el agente de la rama ${ZBX_VERSION} en este sistema."
    exit 1
  fi
  echo "Se instalaría zabbix-agent2 (o zabbix-agent si no existe para esta plataforma)."
  [ -n "$ZBX_SERVER" ] && echo "Server a configurar: ${ZBX_SERVER}"
  exit 0
fi

[ -n "$ZBX_SERVER" ] || die "Falta la IP o el host del Zabbix server.
Uso: curl -sSL .../agent.sh | sudo bash -s -- 10.0.0.5"

# ================================================================ instalación
if [ -n "$AGENT_PRESENT" ] && [ -z "$FORCE" ]; then
  msg "El agente ya está instalado: solo se reconfigura (usa --force para reinstalar)"
  AGENT="$AGENT_PRESENT"
else
  [ -n "$REPO_URL" ] || die "repo.zabbix.com no publica Zabbix ${ZBX_VERSION} para este sistema"

  msg "Agregando el repositorio oficial de Zabbix"
  if [ "$FAMILY" = "deb" ]; then
    export DEBIAN_FRONTEND=noninteractive
    apt-get update -qq
    apt-get install -y -qq curl ca-certificates >/dev/null
    tmp=$(mktemp --suffix=.deb)
    curl -fsSL "$REPO_URL" -o "$tmp"
    dpkg -i "$tmp" >/dev/null
    rm -f "$tmp"
    apt-get update -qq
  else
    case "$PM" in
      zypper) rpm -Uvh --force --nosignature "$REPO_URL" >/dev/null; zypper --gpg-auto-import-keys refresh >/dev/null ;;
      *)      rpm -Uvh --force "$REPO_URL" >/dev/null ;;
    esac
  fi

  msg "Instalando el agente"
  AGENT=""
  install_pkg() {
    case "$PM" in
      apt)    apt-get install -y -qq "$1" >/dev/null 2>&1 ;;
      dnf)    dnf -y -q install "$1" >/dev/null 2>&1 ;;
      yum)    yum -y -q install "$1" >/dev/null 2>&1 ;;
      zypper) zypper -n install -y "$1" >/dev/null 2>&1 ;;
    esac
  }
  # Agent 2 es el recomendado; algunas plataformas/arquitecturas solo tienen el 1
  if install_pkg zabbix-agent2; then
    AGENT=agent2
    case "$PM" in
      apt) apt-get install -y -qq 'zabbix-agent2-plugin-*' >/dev/null 2>&1 || true ;;
    esac
  elif install_pkg zabbix-agent; then
    AGENT=agent
    warn "esta plataforma no tiene zabbix-agent2: se instaló zabbix-agent (Agent 1)"
  else
    die "No se pudo instalar ni zabbix-agent2 ni zabbix-agent con ${PM}"
  fi
fi

# ------------------------------------------------------------------ configurar
if [ "$AGENT" = "agent2" ]; then
  CONF=/etc/zabbix/zabbix_agent2.conf
  UNIT=zabbix-agent2
else
  CONF=/etc/zabbix/zabbix_agentd.conf
  UNIT=zabbix-agent
fi
[ -f "$CONF" ] || die "No se encontró ${CONF}"

[ -n "$ZBX_HOSTNAME" ] || ZBX_HOSTNAME=$(hostname -f 2>/dev/null || hostname)

msg "Configurando ${CONF}"
set_conf "$CONF" Server "$ZBX_SERVER"
set_conf "$CONF" Hostname "$ZBX_HOSTNAME"
if [ -n "$PASSIVE_ONLY" ]; then
  sed -i "/^ServerActive=/d" "$CONF"
else
  set_conf "$CONF" ServerActive "$ZBX_SERVER"
fi
[ -n "$ZBX_METADATA" ] && set_conf "$CONF" HostMetadata "$ZBX_METADATA"

if [ -d /run/systemd/system ]; then
  systemctl enable "$UNIT" >/dev/null 2>&1 || true
  systemctl restart "$UNIT"
  STATE=$(systemctl is-active "$UNIT" 2>/dev/null || true)
else
  service "$UNIT" restart >/dev/null 2>&1 || true
  STATE="sin systemd: reinicia el servicio a mano"
fi

# ------------------------------------------------------------------- firewall
if ufw status 2>/dev/null | grep -q "^Status: active"; then
  ufw allow 10050/tcp >/dev/null && echo "    UFW: abierto el 10050/tcp"
elif command -v firewall-cmd >/dev/null 2>&1 && firewall-cmd --state >/dev/null 2>&1; then
  firewall-cmd --permanent --add-port=10050/tcp >/dev/null 2>&1 || true
  firewall-cmd --reload >/dev/null 2>&1 || true
  echo "    firewalld: abierto el 10050/tcp"
fi

echo ""
echo "=================================================="
echo " Zabbix ${AGENT} instalado y configurado"
echo " Hostname: ${ZBX_HOSTNAME}"
echo " Server:   ${ZBX_SERVER}"
echo " Servicio: ${UNIT} — ${STATE}"
echo "=================================================="
echo ""
echo "Ahora crea el host en el frontend con ese Hostname exacto,"
echo "o usa autoregistro si pasaste --metadata."
echo ""
