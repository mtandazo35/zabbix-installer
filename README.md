# zabbix-installer

Instalador de [Zabbix](https://www.zabbix.com) en Debian/Ubuntu: **server + frontend (nginx + PHP-FPM) + MariaDB + Agent 2** en un solo comando, desde el repositorio oficial de Zabbix.

Deja el frontend listo para entrar: **no hay que pasar por el asistente de instalación** ni por el aviso de locales al cambiar de idioma.

## ⚡ Quick install (one-liner)

```bash
curl -sSL https://raw.githubusercontent.com/mtandazo35/zabbix-installer/main/install.sh | sudo bash
```

Al terminar entra en `http://<IP_DEL_SERVIDOR>` con **Admin / zabbix** (cámbiala en el primer ingreso).
Las credenciales de la base de datos quedan en `/root/zabbix-credentials.txt` (modo 600).

### Revisar el servidor sin instalar nada

```bash
curl -sSL https://raw.githubusercontent.com/mtandazo35/zabbix-installer/main/install.sh | sudo bash -s -- --check
```

Sale con código 0 si el servidor cumple los requisitos y 1 si no. No modifica nada.

### Solo el agente, en una máquina monitoreada

```bash
curl -sSL https://raw.githubusercontent.com/mtandazo35/zabbix-installer/main/install.sh | sudo bash -s -- --agent 10.0.0.5
```

## Opciones

| Opción | Default | Para qué |
|--------|---------|----------|
| `--check` | — | Solo revisa requisitos e instalación existente, sin cambiar nada |
| `--force` | — | Continúa aunque falten requisitos o ya haya Zabbix instalado |
| `--version 7.0\|7.2\|7.4\|8.0` | `7.0` (LTS) | Rama de Zabbix a instalar |
| `--port 80` | `80` | Puerto HTTP del frontend |
| `--tz America/Guayaquil` | `America/Guayaquil` | Zona horaria de PHP |
| `--locales "auto"` | `auto` | Locales del frontend: `auto` = todos los idiomas que ofrece Zabbix |
| `--locales-only` | — | Solo genera locales y reinicia PHP-FPM (arregla el aviso de idioma) |
| `--db-pass CLAVE` | aleatoria | Clave del usuario `zabbix` en la BD |
| `--db-root-pass CLAVE` | (socket) | Clave de root de MySQL/MariaDB si no entra por socket |
| `--agent IP_O_HOST` | — | Instala **solo** el Agent 2 apuntando a ese server |

También como variables de entorno: `ZBX_VERSION`, `ZBX_PORT`, `ZBX_TZ`, `ZBX_LOCALES`, `ZBX_DB_PASS`, `ZBX_DB_ROOT_PASS`, `ZBX_DB_NAME`, `ZBX_DB_USER`.

## Revisión previa

Antes de tocar el sistema, el instalador valida y muestra un resumen. Si algo marca `[FALLA]`, aborta sin instalar (o continúa con `--force`):

```
Sistema:
  [ ok ] Debian GNU/Linux 13 (trixie) — amd64
  [ ok ] systemd activo
  [ ok ] arquitectura amd64 soportada
Recursos:
  [ ok ] RAM 3934 MB
  [ ok ] 2 vCPU
  [ ok ] espacio libre en /var: 18234 MB
  [ ok ] zona horaria America/Guayaquil
  [ ok ] locales del frontend sin generar (típico en imágenes cloud): el instalador los genera
Puertos y servicios:
  [ ok ] puerto 80 libre
  [ ok ] puerto 10051 libre
  [ ok ] apt/dpkg libres
Repositorio oficial:
  [ ok ] Zabbix 7.0 disponible para debian13
Instalación existente:
  [ ok ] no hay Zabbix instalado
  [ ok ] sin motor de base de datos: se instalará MariaDB
```

Qué se valida:

- **Sistema**: distro y versión soportadas, `systemd` corriendo, arquitectura, y que la distro no esté fuera de soporte.
- **Que la rama exista para ese sistema**: consulta `repo.zabbix.com` de verdad. Pedir Zabbix 8.0 en un Ubuntu viejo falla aquí, antes de instalar nada.
- **Recursos**: RAM (mínimo 512 MB, recomendado 1900+), vCPU, espacio libre en `/var` (mínimo 2 GB, recomendado 5+ GB), zona horaria válida.
- **Puertos**: el del frontend, 10051 y 10050. Si los ocupa `nginx` o el propio Zabbix se acepta; si los ocupa otro proceso (Apache, un contenedor…) se marca como falla con el nombre del proceso.
- **Que no haya un `apt`/`dpkg` corriendo**, que rompería la instalación a medias.
- **Instalación existente**: paquetes, binarios y units de Zabbix, más el estado de los servicios y si ya existe la base `zabbix`.

## No reinstala encima

Si detecta un Zabbix server ya instalado, muestra la versión y el estado de los servicios y **sale sin modificar nada**. El one-liner se puede volver a correr sin miedo. Para actuar sobre una instalación existente:

- `--force` → reconfigura sobre lo que ya está (no reimporta el esquema si la base tiene tablas; reutiliza la clave de `/root/zabbix-credentials.txt`).
- `--locales-only` → solo arregla los locales del frontend.
- `--agent IP` → funciona igual con el agente ya instalado: solo reajusta a qué server apunta.

## El aviso de idioma del frontend

> Locale for language "en_US" is not found on the web server. Unable to translate Zabbix interface.

Las imágenes cloud de Debian/Ubuntu traen únicamente los locales `C`, `C.utf8` y `POSIX`. El frontend hace `setlocale()` con el idioma elegido y todas sus variantes; si el locale no está **generado** en el sistema, PHP devuelve `false` en todas y Zabbix no puede traducir la interfaz.

El instalador lo resuelve solo: lee los idiomas que ofrece el frontend instalado (`include/locales.inc.php`, 35 en 7.0) y genera cada `xx_YY.UTF-8`, así **cambiar de idioma nunca falla**. Detalles:

- Solo escribe `/etc/locale.gen` y ejecuta `locale-gen`; **no cambia el `LANG` del sistema**, que es lo único que gettext necesita para traducir.
- Filtra contra la lista `SUPPORTED` de glibc, porque pedirle un locale inexistente hace fallar a `locale-gen`.
- `fa_IR` y `vi_VN` existen en glibc **sin** el sufijo de charset (`fa_IR UTF-8`), y se generan con ese nombre — Zabbix prueba también el código pelado, así que funciona.
- Con `--locales "es_ES.UTF-8 en_US.UTF-8"` se limita a los que interesen. `en_US.UTF-8` se añade siempre porque es el idioma por defecto del frontend.

En un servidor ya instalado, sin reinstalar nada:

```bash
curl -sSL https://raw.githubusercontent.com/mtandazo35/zabbix-installer/main/install.sh | sudo bash -s -- --locales-only
```

## Qué hace la instalación

1. Corre la revisión previa y **busca el `zabbix-release` correcto en repo.zabbix.com** probando los dos layouts que usa Zabbix (7.0 sirve desde `/<distro>/`, 7.2+ desde `/release/<distro>/`, y arm64 desde un árbol aparte).
2. Instala `zabbix-server-mysql`, `zabbix-frontend-php`, `zabbix-nginx-conf`, `zabbix-sql-scripts`, `zabbix-agent2` y los plugins del agente.
3. Instala MariaDB si no hay motor, crea la base `zabbix` (`utf8mb4_bin`), el usuario y los permisos.
4. Importa el esquema buscando `server.sql.gz` en runtime — la ruta cambió de `/usr/share/zabbix-sql-scripts/` (7.0) a `/usr/share/zabbix/sql-scripts/` (7.2+). Si la base ya tiene tablas, **no** reimporta.
5. Configura `zabbix_server.conf`, `nginx.conf` (puerto y `server_name _`), la zona horaria de PHP, los locales y `zabbix.conf.php` del frontend.
6. Habilita y arranca `zabbix-server`, `nginx`, `php-fpm` y `zabbix-agent2`.
7. Si UFW está activo, abre el puerto del frontend más 10050 y 10051.
8. Guarda las credenciales en `/root/zabbix-credentials.txt`.

## Detalles que conviene saber

- **El sitio default de nginx se deshabilita** cuando el frontend queda en el puerto 80: `/etc/nginx/sites-enabled/default` ocupa ese puerto como `default_server` y nginx no admite dos. Se avisa en pantalla al hacerlo.
- **Bases más nuevas que la rama de Zabbix**: Debian 13 trae MariaDB 11.8 y Zabbix 7.0 soporta hasta 11.4, así que el server no arranca. El instalador lo detecta en el journal y agrega `AllowUnsupportedDBVersions=1`.
- **Re-ejecutable**: los parámetros se escriben borrando la línea activa y añadiéndola al final, sin descomentar las líneas de documentación ni duplicar claves.
- **8.0 sigue en pre-release** (LTS prevista para 2026 Q3). Para producción usa `7.0` LTS o `7.4`.
- El motor de base de datos es MySQL/MariaDB; PostgreSQL no está contemplado.

## Verificación

```bash
systemctl status zabbix-server nginx zabbix-agent2
tail -f /var/log/zabbix/zabbix_server.log
ss -tulpn | grep -E ':80|:10051'
locale -a | grep -c utf8          # locales generados
```

## Gestión

```bash
systemctl restart zabbix-server
systemctl restart nginx php8.4-fpm       # la versión de PHP depende de la distro
cat /root/zabbix-credentials.txt
```
