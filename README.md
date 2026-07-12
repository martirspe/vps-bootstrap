# VPS Bootstrap

Script Bash idempotente para endurecer un VPS Ubuntu/Debian y dejarlo listo para producción: SSH, firewall, Fail2ban, parches automáticos, auditd y hardening del kernel.

## Requisitos

- VPS con **Ubuntu 20.04+** o **Debian 11+**
- Acceso **root** (primera conexión del proveedor)
- Clave SSH pública (ed25519 recomendada)
- Ejecutar **desde el VPS**, no en Windows/macOS local

## Inicio rápido

```bash
# Clonar en el VPS (o subir el script)
git clone https://github.com/martirspe/vps-bootstrap.git
cd vps-bootstrap

chmod +x bootstrap.sh
sudo ./bootstrap.sh
```

Alternativa con `scp`:

```bash
scp bootstrap.sh root@TU_IP:/root/
ssh root@TU_IP
chmod +x bootstrap.sh
./bootstrap.sh
```

El script pedirá:

- Usuario admin (ej. `deploy`)
- Clave pública SSH
- Puerto SSH (por defecto `22`)



## Modo automatizado (recomendado)

Evita prompts interactivos usando variables de entorno:

```bash
export NEW_USER="deploy"
export PUB_KEY="$(cat ~/.ssh/id_ed25519.pub)"
export SSH_PORT="2222"
export ADMIN_IP="203.0.113.10"   # opcional: whitelist Fail2ban

sudo ./bootstrap.sh --keep-port-22
```

O con archivo de entorno:

```bash
cp bootstrap.env.example bootstrap.env
# Editar bootstrap.env con tus valores
sudo ./bootstrap.sh --env-file bootstrap.env --keep-port-22
```



## Opciones CLI


| Opción                | Descripción                                    |
| --------------------- | ---------------------------------------------- |
| `--env-file FILE`     | Carga variables desde un archivo `KEY=VALUE`   |
| `--dry-run`           | Muestra acciones sin aplicar cambios           |
| `--web-ports`         | Abre UFW en 80/tcp y 443/tcp                   |
| `--no-web-ports`      | No abre puertos web (por defecto)              |
| `--keep-port-22`      | Mantiene el puerto 22 durante migración de SSH |
| `--finalize-ssh-port` | Cierra el puerto legacy tras migración exitosa |
| `--allow-ssh-forwarding` | Habilita túneles SSH (TCP/agent forwarding) |
| `--verbose`           | Log de depuración                              |
| `-h, --help`          | Ayuda                                          |




## Variables de entorno


| Variable   | Obligatoria | Descripción                      |
| ---------- | ----------- | -------------------------------- |
| `NEW_USER` | Sí*         | Usuario admin con sudo           |
| `PUB_KEY`  | Sí*         | Clave pública SSH (una línea)    |
| `SSH_PORT` | No          | Puerto SSH (default: `22`)       |
| `ADMIN_IP` | No          | IP/CIDR en whitelist de Fail2ban |
| `ALLOW_SSH_FORWARDING` | No   | `true` para habilitar túneles SSH |


\* No requeridas con `--finalize-ssh-port`.

## Migración segura de puerto SSH

Si cambias el puerto (ej. 22 → 2222), **no cierres la sesión actual** hasta verificar el acceso.

```bash
# Paso 1: bootstrap con ambos puertos abiertos
sudo ./bootstrap.sh --keep-port-22

# Paso 2: probar en otra terminal
ssh -p 2222 deploy@TU_IP

# Paso 3: cerrar puerto legacy
sudo ./bootstrap.sh --finalize-ssh-port
```



## Qué configura el script



### Acceso y SSH

- Validación de OS, espacio en disco y `authorized_keys` antes del lockdown
- Usuario admin con sudo (logging en `/var/log/sudo.log` o `/var/log/auth.log` según versión de sudo)
- Solo autenticación por clave (`PasswordAuthentication no`)
- `AllowUsers` restringido al admin
- Drop-in en `/etc/ssh/sshd_config.d/99-vps-bootstrap.conf`
- Limpieza de drop-ins legacy y directivas duplicadas en `sshd_config`
- Algoritmos SSH modernos (ed25519, chacha20-poly1305)
- Banner legal en `/etc/issue.net`
- Root sin login por contraseña
- SSH forwarding desactivado por defecto (`--allow-ssh-forwarding` para habilitarlo)



### Perímetro

- UFW: deny incoming por defecto, allow outgoing
- Fail2ban: jail `sshd` + `recidive` con `banaction = ufw` (ambos puertos durante migración)



### Mantenimiento

- Parches de seguridad automáticos (`unattended-upgrades`)
- Reinicio automático desactivado por defecto
- `needrestart` en modo list-only (no reinicia servicios automáticamente)



### Observabilidad

- Auditd con reglas para identidad, sudoers, SSH y `authorized_keys` del admin
- Rotación de logs (`sudo.log`, `fail2ban.log`)
- Reporte final PASS / FAIL / WARN al terminar



### Sistema

- Sysctl hardening (SYN cookies, rp_filter, ASLR, symlinks protegidos)
- Límites de recursos (`nofile`, `nproc`)
- Retención de journald acotada (100M)
- Desactivación de servicios innecesarios (avahi, cups, bluetooth)
- Sincronización horaria (systemd-timesyncd / chrony)
- Backup y rollback de SSH con rotación (últimos 10 en `/root/ssh-backups`)



## Simular sin cambios

```bash
sudo ./bootstrap.sh --dry-run --verbose
```



## Checklist post-bootstrap

El script endurece el VPS, pero en producción conviene completar manualmente:

- [ ] Probar SSH en el puerto nuevo antes de `--finalize-ssh-port`
- [ ] Configurar backups off-site (snapshots, restic, etc.)
- [ ] Monitoreo y alertas (disco, CPU, Fail2ban)
- [ ] TLS si hay tráfico web (Certbot, Caddy, etc.)
- [ ] Desplegar la aplicación (Docker, nginx, etc.)



## Seguridad y re-ejecución

- El script es **idempotente**: puedes re-ejecutarlo sin romper la configuración.
- Valida la config SSH con `sshd -t` antes de reiniciar.
- Si el restart de SSH falla, restaura automáticamente el backup.
- **Mantén siempre una sesión SSH abierta** mientras pruebas cambios de puerto o firewall.



## Estructura del repositorio

```
bootstrap.sh              # Script principal
bootstrap.env.example     # Plantilla de variables
CHANGELOG.md              # Historial de cambios
README.md
```



## Versionado

La versión del script se define en la variable `VERSION` dentro de `bootstrap.sh`.  
Los releases se marcan con tags de Git (`v1.0`, `v1.1`, …). Consulta [CHANGELOG.md](CHANGELOG.md) para el detalle de cada versión.

## Licencia

Uso libre. Revisa y adapta el script a tu entorno antes de usarlo en producción.