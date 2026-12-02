# VPS Bootstrap

Configura acceso SSH por clave, UFW, Fail2ban, actualizaciones automáticas y auditoría en un VPS Debian o Ubuntu con systemd. El acceso se prepara en una sesión y se confirma desde otra antes de cerrar el puerto anterior y deshabilitar el login SSH de root.

[![Pruebas del bootstrap](https://github.com/martirspe/vps-bootstrap/actions/workflows/bootstrap.yml/badge.svg)](https://github.com/martirspe/vps-bootstrap/actions/workflows/bootstrap.yml)

La [matriz de pruebas](.github/workflows/bootstrap.yml) ejecuta la instalación completa en **Ubuntu 24.04 LTS** y **Debian 12**, con imágenes cloud x86-64 y systemd. Consulta el resultado de la matriz para el commit que vayas a instalar. Si usas otra versión, una imagen modificada por el proveedor o un kernel restringido, valida el flujo en una VM equivalente antes de aplicarlo al VPS.

## Preparar el acceso

Necesitas una clave pública SSH, acceso de administrador y acceso a la consola de rescate del proveedor. Abre el puerto nuevo en el firewall del proveedor y conserva la sesión actual hasta comprobar la configuración final. Haz la instalación en un directorio accesible al nuevo admin, como `/opt/vps-bootstrap`.

```bash
sudo git clone https://github.com/martirspe/vps-bootstrap.git /opt/vps-bootstrap
cd /opt/vps-bootstrap
sudo cp bootstrap.env.example bootstrap.env
sudoedit bootstrap.env
bash bootstrap.sh --env-file bootstrap.env --dry-run
sudo ./bootstrap.sh --env-file bootstrap.env --set-sudo-password
```

En `bootstrap.env` configura el usuario, la clave **pública** y el puerto. Puedes conservar el puerto 22. La contraseña del admin permite usar sudo y debe ser válida antes de confirmar el acceso. También puedes establecerla desde la primera sesión con `sudo passwd deploy`. En automatizaciones, prepara la contraseña con el mecanismo de aprovisionamiento antes de ejecutar el bootstrap.

La preparación instala dependencias y la clave del administrador, agrega el puerto nuevo y conserva los puertos SSH que ya estaban configurados. Repetir la misma preparación conserva el estado pendiente. Durante esta fase se mantiene la política SSH vigente y el estado activo o inactivo de UFW.

## Confirmar desde una segunda sesión

Abre otra terminal y usa la clave correspondiente al nuevo admin. El ejemplo usa el puerto 2222.

```bash
ssh -o ControlMaster=no -o ControlPath=none -o PreferredAuthentications=publickey -p 2222 deploy@TU_IP
cd /opt/vps-bootstrap
sudo whoami
sudo --preserve-env=SSH_CONNECTION ./bootstrap.sh --finalize-ssh-port
```

`sudo whoami` debe imprimir `root`. La confirmación comprueba el usuario, el puerto y la conexión SSH activa. Después aplica la política por clave, deshabilita el login SSH de root, activa UFW y comprueba Fail2ban. El acceso a root desde la consola sigue sujeto a la configuración local del servidor.

Abre una **tercera conexión** y verifica que el login y sudo siguen funcionando con el firewall activado. Comprueba `sudo sshd -T`, `sudo ufw status verbose` y `sudo fail2ban-client status` antes de cerrar la sesión inicial. Si el VPS tiene un puerto traducido por NAT, la confirmación usa el puerto local que recibe el servidor.

Las reglas UFW ajenas se conservan. Si una regla antigua sigue autorizando el puerto anterior, verifica si pertenece a otra aplicación antes de retirarla. Si un archivo SSH ajeno contiene directivas incompatibles, el script aborta la finalización y restaura el estado anterior. En Ubuntu con el generador de OpenSSH, conserva la activación por socket. En imágenes con un socket de puerto fijo, migra al servicio SSH al aplicar un puerto personalizado.

## Recuperar y reintentar

Desde una sesión administrativa abierta o la consola del proveedor, ejecuta:

```bash
cd /opt/vps-bootstrap
sudo ./bootstrap.sh --rollback-ssh
```

Cada operación de acceso guarda una copia previa de los archivos gestionados de SSH, UFW y Fail2ban y del estado de sus unidades. Conserva hasta diez copias en `/var/lib/vps-bootstrap/backups`. Un fallo de validación, activación o verificación restaura la copia de esa operación. Si se interrumpe la máquina, la siguiente ejecución recupera la operación pendiente antes de continuar. `--rollback-ssh` recupera esa operación o la última operación de acceso registrada. La instalación de paquetes, las cuentas, las claves y los demás controles del sistema se pueden reconciliar por separado.

Si falla un control después de confirmar el acceso, corrige el error y repite la confirmación desde el puerto destino para volver a aplicar los controles del sistema. La salida solo anuncia que el bootstrap terminó cuando esos pasos han completado su comprobación.

Si actualizas desde la serie 1.2, revisa la configuración local de Fail2ban y las reglas de auditd antes de repetir el bootstrap. La versión anterior podía activar el modo inmutable de auditd con `-e 2`. Si `sudo auditctl -s` muestra `enabled 2` y faltan las nuevas reglas, revisa los archivos gestionados por tu VPS y reinicia desde la consola del proveedor para cargar los cambios. Conserva las reglas vigentes que necesites.

## Opciones y configuración

| Opción | Efecto |
|---|---|
| `--env-file FILE` | Lee valores literales del archivo. |
| `--dry-run` | Valida los campos disponibles y muestra un plan. Se puede ejecutar sin root y sin crear un usuario. |
| `--web-ports` / `--no-web-ports` | Abre HTTP y HTTPS al confirmar o retira las reglas web del bootstrap. |
| `--keep-port-22` | Opción de compatibilidad. La preparación conserva todos los puertos SSH existentes. |
| `--finalize-ssh-port` | Confirma desde la sesión SSH del admin en el puerto destino, incluso si el puerto sigue siendo 22. |
| `--rollback-ssh` | Restaura la última configuración de acceso registrada. |
| `--allow-ssh-forwarding` | Habilita forwarding TCP, de agente y de sockets Unix. |
| `--set-sudo-password` / `--skip-sudo-password` | Fuerza u omite la configuración interactiva de la contraseña. |
| `--verbose` / `--help` | Muestra detalles de ejecución o ayuda. |

La precedencia es **CLI > variables de entorno > archivo > valores predeterminados**. `sudo` puede limpiar el entorno, por lo que `--env-file` es la opción más simple cuando se elevan privilegios. La finalización usa los datos guardados durante la preparación. Las claves admitidas están en [bootstrap.env.example](bootstrap.env.example). El formato acepta `KEY=VALUE`, comillas exteriores y comentarios en líneas propias. El archivo se lee como datos literales.

## Firewall y Docker

Docker puede desviar el tráfico a puertos publicados antes de que pase por UFW. Si instalas Docker después del bootstrap, limita qué interfaces publican cada puerto y prueba la exposición desde otro host. Publica de forma explícita solo los servicios que deben ser públicos y aplica las restricciones del firewall del proveedor. [Documentación de Docker](https://docs.docker.com/engine/network/packet-filtering-firewalls/#docker-and-ufw).

Para un primer despliegue, comprueba también las reglas IPv4 e IPv6, el respaldo fuera del VPS y la sincronización horaria. Si el host usa VPN o rutas asimétricas, verifica la conectividad con el filtrado de ruta inversa del perfil base.

## Pruebas

```bash
shellcheck -x bootstrap.sh tests/*.sh
bash tests/unit.sh
bash tests/virtual-machine.sh ubuntu-24.04
bash tests/virtual-machine.sh debian-12
```

Los ensayos de VM necesitan Linux, QEMU, cloud-image-utils, curl y OpenSSH. Descargan imágenes oficiales, verifican sus sumas y usan KVM si está disponible. Los puertos de prueba están ligados a loopback en el host.

Consulta [CHANGELOG.md](CHANGELOG.md) para ver los cambios por versión.
