# Changelog

Todos los cambios relevantes de este proyecto se documentan aquí.

El formato sigue [Keep a Changelog](https://keepachangelog.com/es-ES/1.1.0/) y el proyecto usa [Semantic Versioning](https://semver.org/lang/es/).

## [1.3.0]

- Prepara el acceso en una primera sesión y requiere confirmación con sudo desde el puerto destino.
- Conserva los puertos anteriores durante la preparación y restaura SSH, UFW y Fail2ban si falla la operación.
- Corrige el modo simulación y carga la configuración como datos literales, con precedencia documentada.
- Valida la política efectiva de OpenSSH, conserva reglas UFW ajenas y comprueba los servicios antes de reportar éxito.
- Añade ShellCheck, pruebas de regresión y una matriz de VMs para Ubuntu 24.04 y Debian 12.

## [1.2.3] — 2026-07-12

### Fixed

- `--finalize-ssh-port` elimina reglas UFW del puerto 22 aunque el drop-in ya solo tenga `Port 2222`
- Elimina reglas UFW IPv4 e IPv6 en bucle (varias reglas por puerto)
- Orden de finalize: primero SSH, luego UFW (no reabre el puerto legacy)

## [1.2.2] — 2026-07-12

### Added

- Paso opcional para definir contraseña de sudo del admin (`passwd`, no afecta login SSH)
- Flags `--set-sudo-password` / `--skip-sudo-password` y variables `SET_SUDO_PASSWORD` / `SKIP_SUDO_PASSWORD`
- En modo interactivo pregunta por defecto si configurar contraseña de sudo

## [1.2.1] — 2026-07-12

### Fixed

- Ubuntu 24.04+/26.04: desactiva `ssh.socket` para que `sshd` escuche en todos los puertos del drop-in (p. ej. 2222)
- Verificación post-restart de que cada puerto SSH configurado está en escucha
- Mensaje más claro cuando falta `bootstrap.env`

## [1.2.0] — 2026-07-12

### Added

- Preflight: validación de OS, espacio en disco y `authorized_keys` antes del lockdown SSH
- Limpieza de drop-in legacy (`99-enterprise-hardening.conf`)
- Sanitización de directivas duplicadas en `/etc/ssh/sshd_config`
- `--allow-ssh-forwarding` / `ALLOW_SSH_FORWARDING` para túneles SSH
- Fail2ban monitoriza ambos puertos SSH durante migración
- Límites de recursos (`/etc/security/limits.d/99-vps-bootstrap.conf`)
- Retención de journald (`SystemMaxUse=100M`)
- Logrotate para `sudo.log` y `fail2ban.log`
- `needrestart` en modo list-only
- Auditd vigila `authorized_keys` del usuario admin
- Desactivación de servicio `bluetooth`

### Changed

- Orden de ejecución: usuario y claves verificados antes del hardening SSH
- Eliminadas reglas UFW SSH duplicadas sin efecto

## [1.1.3] — 2026-07-12

### Fixed

- El prompt interactivo del puerto SSH ya no se omite por el default anticipado `SSH_PORT=22`

## [1.1.2] — 2026-07-12

### Fixed

- Mensajes `log`/`warn`/`err` ya no contaminan archivos generados (salida a stderr)
- Generación de sudoers sin captura de stdout (`nameref` en lugar de `$(...)`)
- Validación `visudo` con permisos `0440` en archivo temporal

## [1.1.1] — 2026-07-12

### Fixed

- Compatibilidad de sudoers con versiones que no soportan `logfile`, `log_input` y `log_output`
- Fallback automático a logging vía syslog (`/var/log/auth.log`) cuando las opciones avanzadas no están disponibles

## [1.1] — 2026-07-01

### Added

- Script único `bootstrap.sh` con hardening completo para producción
- Autenticación SSH solo por clave (`PasswordAuthentication no`, `AuthenticationMethods publickey`)
- Restricción de acceso SSH con `AllowUsers`
- Drop-in SSH en `/etc/ssh/sshd_config.d/99-vps-bootstrap.conf`
- Algoritmos SSH modernos (ed25519, chacha20-poly1305)
- Migración segura de puerto SSH (`--keep-port-22`, `--finalize-ssh-port`)
- UFW con política deny incoming por defecto
- Fail2ban con jails `sshd` y `recidive` (`banaction = ufw`)
- Parches de seguridad automáticos (`unattended-upgrades`)
- Auditd con reglas para identidad, sudoers y SSH
- Sysctl hardening (SYN cookies, rp_filter, ASLR, symlinks protegidos)
- Sudo con logging en `/var/log/sudo.log`
- Banner legal en `/etc/issue.net`
- Bloqueo de contraseña de root
- Backup y rollback de SSH con rotación
- Modo no interactivo (`--env-file`, variables de entorno)
- `--dry-run`, `--web-ports`, `--verbose`
- Reporte final PASS / FAIL / WARN
- Plantilla `bootstrap.env.example`

### Changed

- Repositorio renombrado a **vps-bootstrap**
- Scripts versionados (`vps-enterprise-bootstrap-v1.0.sh`, `v1.1.sh`) sustituidos por un único `bootstrap.sh`
- README ampliado con documentación de uso y checklist post-bootstrap

### Removed

- `vps-enterprise-bootstrap-v1.0.sh`
- `vps-enterprise-bootstrap-v1.1.sh`

## [1.0] — 2026-07-01

### Added

- Bootstrap básico idempotente
- Creación de usuario admin con clave SSH
- Hardening SSH mínimo (`PermitRootLogin no`, `MaxAuthTries`, etc.)
- UFW con puertos SSH, 80 y 443
- Fail2ban básico para sshd
- Backup y rollback de configuración SSH
