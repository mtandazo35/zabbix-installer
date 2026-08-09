# zabbix-installer

Instalador de [Zabbix](https://www.zabbix.com) en Debian/Ubuntu: **server + frontend (nginx + PHP-FPM) + MariaDB + Agent 2** en un solo comando, desde el repositorio oficial de Zabbix.

Deja el frontend listo para entrar: **no hay que pasar por el asistente de instalación**, el instalador escribe `zabbix.conf.php` con las credenciales de la base de datos.

## ⚡ Quick install (one-liner)

```bash
curl -sSL https://raw.githubusercontent.com/mtandazo35/zabbix-installer/main/install.sh | sudo bash
```

Al terminar entra en `http://<IP_DEL_SERVIDOR>` con **Admin / zabbix** (cámbiala en el primer ingreso).
Las credenciales de la base de datos quedan en `/root/zabbix-credentials.txt` (modo 600).

### Solo el agente, en una máquina monitoreada

```bash
curl -sSL https://raw.githubusercontent.com/mtandazo35/zabbix-installer/main/install.sh | sudo bash -s -- --agent 10.0.0.5
```

Instala Zabbix Agent 2, lo apunta al server indicado y usa el FQDN del host como `Hostname`.

## Opciones

| Opción | Default | Para qué |
|--------|---------|----------|
| `--version 7.0\|7.2\|7.4\|8.0` | `7.0` (LTS) | Rama de Zabbix a instalar |
| `--port 80` | `80` | Puerto HTTP del frontend |
| `--tz America/Guayaquil` | `America/Guayaquil` | Zona horaria de PHP |
| `--db-pass CLAVE` | aleatoria | Clave del usuario `zabbix` en la BD |
| `--db-root-pass CLAVE` | (socket) | Clave de root de MySQL/MariaDB si no entra por socket |
| `--agent IP_O_HOST` | — | Instala **solo** el Agent 2 apuntando a ese server |

Todas existen también como variables de entorno: `ZBX_VERSION`, `ZBX_PORT`, `ZBX_TZ`, `ZBX_DB_PASS`, `ZBX_DB_ROOT_PASS`, `ZBX_DB_NAME`, `ZBX_DB_USER`.

```bash
curl -sSL .../install.sh | sudo bash -s -- --version 7.4 --port 8080
```

## Qué hace

1. Detecta distro y arquitectura, y **busca el `zabbix-release` correcto en repo.zabbix.com** probando los dos layouts que usa Zabbix (7.0 sirve desde `/<distro>/`, 7.2+ desde `/release/<distro>/`, y arm64 desde un árbol aparte). Si la rama no tiene paquetes para ese sistema, aborta antes de tocar nada.
2. Instala `zabbix-server-mysql`, `zabbix-frontend-php`, `zabbix-nginx-conf`, `zabbix-sql-scripts`, `zabbix-agent2` y los plugins del agente.
3. Instala MariaDB si no hay motor, crea la base `zabbix` (`utf8mb4_bin`), el usuario y los permisos.
4. Importa el esquema buscando `server.sql.gz` en runtime — la ruta cambió de `/usr/share/zabbix-sql-scripts/` (7.0) a `/usr/share/zabbix/sql-scripts/` (7.2+). Si la base ya tiene tablas, **no** reimporta.
5. Configura `zabbix_server.conf`, `nginx.conf` (puerto y `server_name _`), la zona horaria de PHP y `zabbix.conf.php` del frontend.
6. Habilita y arranca `zabbix-server`, `nginx`, `php-fpm` y `zabbix-agent2`.
7. Si UFW está activo, abre el puerto del frontend más 10050 y 10051.
8. Guarda las credenciales en `/root/zabbix-credentials.txt`.

## Detalles que conviene saber

- **El sitio default de nginx se deshabilita** cuando el frontend queda en el puerto 80: `/etc/nginx/sites-enabled/default` ocupa ese puerto como `default_server` y nginx no admite dos. Se avisa en pantalla al hacerlo.
- **Bases más nuevas que la rama de Zabbix**: Debian 13 trae MariaDB 11.8 y Zabbix 7.0 soporta hasta 11.4, así que el server no arranca. El instalador lo detecta en el journal y agrega `AllowUnsupportedDBVersions=1`.
- **Re-ejecutable**: los parámetros se escriben borrando la línea activa y añadiéndola al final, sin descomentar las líneas de documentación ni duplicar claves. Si la base ya existe se reutiliza la clave de `/root/zabbix-credentials.txt`.
- **8.0 sigue en pre-release** (LTS prevista para 2026 Q3). Para producción usa `7.0` LTS o `7.4`.
- El motor de base de datos es MySQL/MariaDB; PostgreSQL no está contemplado.

## Verificación

```bash
systemctl status zabbix-server nginx zabbix-agent2
tail -f /var/log/zabbix/zabbix_server.log
ss -tulpn | grep -E ':80|:10051'
zabbix_get -s 127.0.0.1 -k agent.ping    # requiere zabbix-get
```

## Gestión

```bash
systemctl restart zabbix-server
systemctl restart nginx php8.2-fpm       # la versión de PHP depende de la distro
cat /root/zabbix-credentials.txt
```
