#!/usr/bin/env bash
set -euo pipefail
IFS=$'\n\t'

########################################
# VPS Bootstrap — production VPS hardening
########################################

VERSION="1.2.3"

# ---------- COLORS ----------
GREEN="\e[32m"
RED="\e[31m"
YELLOW="\e[33m"
CYAN="\e[36m"
RESET="\e[0m"

log()  { echo -e "${GREEN}[INFO]${RESET} $1" >&2; }
warn() { echo -e "${YELLOW}[WARN]${RESET} $1" >&2; }
err()  { echo -e "${RED}[ERROR]${RESET} $1" >&2; }
dbg()  { [[ "${VERBOSE:-false}" == "true" ]] && echo -e "${CYAN}[DEBUG]${RESET} $1" >&2 || true; }

trap 'err "Script failed at line $LINENO"' ERR

# ---------- DEFAULTS ----------
DRY_RUN=false
WEB_PORTS=false
KEEP_PORT_22=false
FINALIZE_SSH_PORT=false
VERBOSE=false
ALLOW_SSH_FORWARDING=false
SET_SUDO_PASSWORD=false
SKIP_SUDO_PASSWORD=false
ENV_FILE=""
OLD_SSH_PORT="22"
BACKUP_DIR="/root/ssh-backups"
BACKUP_RETENTION=10
SSHD="/etc/ssh/sshd_config"
SSHD_DROPIN="/etc/ssh/sshd_config.d/99-vps-bootstrap.conf"
TIMESTAMP=$(date +%Y%m%d-%H%M%S)
CHECK_RESULTS=()

# ---------- CLI ----------
usage() {
  cat <<EOF
Usage: $0 [OPTIONS]

Options:
  --env-file FILE       Load variables from a file (KEY=VALUE)
  --dry-run             Show actions without applying changes
  --web-ports           Allow UFW 80/tcp and 443/tcp
  --no-web-ports        Do not open web ports (default)
  --keep-port-22        Keep port 22 open when changing SSH port
  --finalize-ssh-port   Remove legacy SSH port after successful migration
  --allow-ssh-forwarding  Enable SSH TCP/agent forwarding (default: disabled)
  --set-sudo-password     Prompt to set admin password for sudo
  --skip-sudo-password    Skip sudo password setup
  --verbose             Enable debug output
  -h, --help            Show this help

Environment variables (non-interactive mode):
  NEW_USER              Admin username
  PUB_KEY               SSH public key (single line)
  SSH_PORT              SSH port (default: 22)
  ADMIN_IP              Optional Fail2ban whitelist IP/CIDR
  ALLOW_SSH_FORWARDING  Set to "true" to enable SSH forwarding
  SET_SUDO_PASSWORD     Set to "true" to prompt for admin sudo password
  SKIP_SUDO_PASSWORD    Set to "true" to skip sudo password setup

Examples:
  NEW_USER=deploy PUB_KEY="\$(cat ~/.ssh/id_ed25519.pub)" SSH_PORT=2222 $0
  $0 --env-file /root/bootstrap.env --web-ports
  $0 --finalize-ssh-port
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --env-file)          ENV_FILE="$2"; shift 2 ;;
    --dry-run)           DRY_RUN=true; shift ;;
    --web-ports)         WEB_PORTS=true; shift ;;
    --no-web-ports)      WEB_PORTS=false; shift ;;
    --keep-port-22)      KEEP_PORT_22=true; shift ;;
    --finalize-ssh-port) FINALIZE_SSH_PORT=true; shift ;;
    --allow-ssh-forwarding) ALLOW_SSH_FORWARDING=true; shift ;;
    --set-sudo-password) SET_SUDO_PASSWORD=true; shift ;;
    --skip-sudo-password) SKIP_SUDO_PASSWORD=true; shift ;;
    --verbose)           VERBOSE=true; shift ;;
    -h|--help)           usage; exit 0 ;;
    *)                   err "Unknown option: $1"; usage; exit 1 ;;
  esac
done

# ---------- HELPERS ----------
run() {
  if [[ "$DRY_RUN" == "true" ]]; then
    log "[DRY-RUN] $*"
  else
    "$@"
  fi
}

write_file() {
  local path="$1"
  local content="$2"
  local mode="${3:-644}"

  if [[ "$DRY_RUN" == "true" ]]; then
    log "[DRY-RUN] Would write: $path"
    return 0
  fi

  mkdir -p "$(dirname "$path")"
  printf '%s\n' "$content" > "$path"
  chmod "$mode" "$path"
}

check_pass() { CHECK_RESULTS+=("PASS|$1"); }
check_fail() { CHECK_RESULTS+=("FAIL|$1"); }
check_warn() { CHECK_RESULTS+=("WARN|$1"); }

ask_if_empty() {
  local var_name="$1"
  local prompt="$2"
  local current_value="${!var_name:-}"

  if [[ -z "$current_value" ]]; then
    read -rp "$prompt: " value
    printf -v "$var_name" "%s" "$value"
  fi
}

ask_yes_no() {
  local prompt="$1"
  local default="${2:-n}"
  local reply

  if [[ ! -t 0 ]]; then
    return 1
  fi

  if [[ "$default" == "y" ]]; then
    read -rp "$prompt [Y/n]: " reply
    reply="${reply:-y}"
  else
    read -rp "$prompt [y/N]: " reply
    reply="${reply:-n}"
  fi

  [[ "$reply" =~ ^[Yy]$ ]]
}

parse_bool_env() {
  case "${1,,}" in
    true|yes|1) return 0 ;;
    *) return 1 ;;
  esac
}

load_env_file() {
  [[ -z "$ENV_FILE" ]] && return 0
  [[ -f "$ENV_FILE" ]] || {
    err "Env file not found: $ENV_FILE"
    err "Create it with: cp bootstrap.env.example bootstrap.env"
    exit 1
  }

  log "Loading env file: $ENV_FILE"
  set -a
  # shellcheck disable=SC1090
  source "$ENV_FILE"
  set +a

  case "${ALLOW_SSH_FORWARDING,,}" in
    true|yes|1) ALLOW_SSH_FORWARDING=true ;;
  esac

  if parse_bool_env "${SET_SUDO_PASSWORD:-false}"; then
    SET_SUDO_PASSWORD=true
  fi
  if parse_bool_env "${SKIP_SUDO_PASSWORD:-false}"; then
    SKIP_SUDO_PASSWORD=true
  fi
}

validate_root() {
  if [[ "${EUID:-$(id -u)}" -ne 0 ]]; then
    err "This script must be run as root"
    exit 1
  fi
  check_pass "Running as root"
}

validate_username() {
  if [[ ! "$NEW_USER" =~ ^[a-z_][a-z0-9_-]{0,31}$ ]]; then
    err "Invalid username: $NEW_USER (use lowercase alphanumeric, _, -)"
    exit 1
  fi
  if [[ "$NEW_USER" == "root" ]]; then
    err "NEW_USER cannot be root"
    exit 1
  fi
  check_pass "Username format valid"
}

validate_ssh_port() {
  if [[ ! "$SSH_PORT" =~ ^[0-9]+$ ]] || (( SSH_PORT < 1 || SSH_PORT > 65535 )); then
    err "Invalid SSH port: $SSH_PORT"
    exit 1
  fi
  check_pass "SSH port valid ($SSH_PORT)"
}

validate_pubkey() {
  local tmp
  tmp=$(mktemp)
  echo "$PUB_KEY" > "$tmp"

  if ! ssh-keygen -l -f "$tmp" &>/dev/null; then
    rm -f "$tmp"
    err "Invalid SSH public key"
    exit 1
  fi
  rm -f "$tmp"
  check_pass "SSH public key format valid"
}

validate_os() {
  if [[ ! -f /etc/debian_version ]]; then
    err "This script supports Debian/Ubuntu only"
    exit 1
  fi
  local os_info
  os_info=$(lsb_release -ds 2>/dev/null || echo "Debian $(cat /etc/debian_version)")
  check_pass "OS supported ($os_info)"
}

validate_disk_space() {
  if [[ "$DRY_RUN" == "true" ]]; then
    return 0
  fi

  local avail_kb
  avail_kb=$(df -Pk / | awk 'NR==2 {print $4}')

  if (( avail_kb < 1048576 )); then
    check_warn "Low disk space on / (less than 1 GB free)"
  else
    check_pass "Sufficient disk space on /"
  fi
}

verify_ssh_access_ready() {
  if [[ "$DRY_RUN" == "true" ]]; then
    return 0
  fi

  local user_home auth_keys
  user_home=$(get_user_home)
  auth_keys="${user_home}/.ssh/authorized_keys"

  if [[ ! -s "$auth_keys" ]]; then
    err "authorized_keys is empty — refusing to lock down SSH"
    exit 1
  fi

  if ! grep -qE '^(ssh-|ecdsa-|sk-)' "$auth_keys"; then
    err "authorized_keys contains no valid SSH public key entries"
    exit 1
  fi

  check_pass "SSH authorized_keys verified before lockdown"
}

cleanup_legacy_configs() {
  local legacy_dropin="/etc/ssh/sshd_config.d/99-enterprise-hardening.conf"

  if [[ -f "$legacy_dropin" ]]; then
    run rm -f "$legacy_dropin"
    log "Removed legacy SSH drop-in: $legacy_dropin"
  fi

  check_pass "Legacy configs reviewed"
}

sanitize_main_sshd_config() {
  if [[ "$DRY_RUN" == "true" ]]; then
    return 0
  fi

  local -a keys=(Port PermitRootLogin PasswordAuthentication KbdInteractiveAuthentication)
  local key changed=false

  for key in "${keys[@]}"; do
    if grep -qE "^${key}[[:space:]]" "$SSHD" 2>/dev/null; then
      sed -i "s|^${key}[[:space:]].*|# ${key} (managed by vps-bootstrap drop-in)|" "$SSHD"
      changed=true
    fi
  done

  if [[ "$changed" == "true" ]]; then
    log "Commented duplicate SSH directives in $SSHD"
  fi

  check_pass "Main sshd_config sanitized"
}

get_fail2ban_ssh_ports() {
  local -a ports=("$SSH_PORT")

  if [[ "$SSH_PORT" != "$OLD_SSH_PORT" ]] && [[ "$FINALIZE_SSH_PORT" != "true" ]]; then
    ports=("$OLD_SSH_PORT" "$SSH_PORT")
  fi

  local IFS=,
  echo "${ports[*]}"
}

get_user_home() {
  getent passwd "$NEW_USER" | cut -d: -f6
}

detect_current_ssh_port() {
  local port="22"

  if [[ -f "$SSHD_DROPIN" ]]; then
    port=$(grep -E '^Port ' "$SSHD_DROPIN" 2>/dev/null | awk '{print $2}' | tail -1 || true)
  fi

  if [[ -z "$port" ]]; then
    port=$(grep -E '^[# ]*Port ' "$SSHD" 2>/dev/null | awk '{print $2}' | head -1 || true)
  fi

  OLD_SSH_PORT="${port:-22}"
  dbg "Detected current SSH port: $OLD_SSH_PORT"
}

detect_ports_for_finalize() {
  local -a ports=()

  if [[ ! -f "$SSHD_DROPIN" ]]; then
    err "Drop-in not found ($SSHD_DROPIN). Run full bootstrap first."
    exit 1
  fi

  mapfile -t ports < <(grep -E '^Port ' "$SSHD_DROPIN" | awk '{print $2}')

  if ((${#ports[@]} < 2)); then
    SSH_PORT="${ports[0]:-${SSH_PORT:-22}}"
    if [[ "$SSH_PORT" != "22" ]]; then
      OLD_SSH_PORT="22"
      log "Single port ${SSH_PORT} in drop-in — cleaning up legacy port 22"
    else
      OLD_SSH_PORT="$SSH_PORT"
      warn "Only port 22 configured — nothing to finalize"
    fi
    return 0
  fi

  OLD_SSH_PORT="${ports[0]}"
  SSH_PORT="${ports[-1]}"
  log "Finalize migration: $OLD_SSH_PORT -> $SSH_PORT"
}

rotate_backups() {
  [[ "$DRY_RUN" == "true" ]] && return 0
  [[ -d "$BACKUP_DIR" ]] || return 0

  mapfile -t backups < <(ls -1t "$BACKUP_DIR"/sshd_config.* 2>/dev/null || true)
  local i
  for (( i = BACKUP_RETENTION; i < ${#backups[@]}; i++ )); do
    rm -f "${backups[$i]}"
  done
}

backup_sshd() {
  mkdir -p "$BACKUP_DIR"
  local backup_file="$BACKUP_DIR/sshd_config.$TIMESTAMP"

  if [[ "$DRY_RUN" == "true" ]]; then
    log "[DRY-RUN] Would backup $SSHD to $backup_file"
    return 0
  fi

  cp "$SSHD" "$backup_file"
  [[ -f "$SSHD_DROPIN" ]] && cp "$SSHD_DROPIN" "$BACKUP_DIR/sshd_dropin.$TIMESTAMP"
  rotate_backups
  log "SSH config backed up to $backup_file"
}

rollback() {
  warn "ROLLBACK ACTIVATED"
  local latest
  latest=$(ls -1t "$BACKUP_DIR"/sshd_config.* 2>/dev/null | head -1 || true)

  if [[ -n "$latest" ]]; then
    cp "$latest" "$SSHD" || true
  fi

  local latest_dropin
  latest_dropin=$(ls -1t "$BACKUP_DIR"/sshd_dropin.* 2>/dev/null | head -1 || true)
  if [[ -n "$latest_dropin" ]]; then
    cp "$latest_dropin" "$SSHD_DROPIN" || true
  fi

  systemctl restart ssh 2>/dev/null || systemctl restart sshd 2>/dev/null || true
  warn "Rollback completed"
}

ssh_service_name() {
  if systemctl list-unit-files | grep -q '^ssh.service'; then
    echo "ssh"
  else
    echo "sshd"
  fi
}

restart_ssh_service() {
  local svc
  svc=$(ssh_service_name)
  run systemctl restart "$svc"
}

# Ubuntu 24.04+ uses ssh.socket which only binds port 22 and ignores
# extra Port directives in sshd_config until socket activation is disabled.
ensure_ssh_service_not_socket_activated() {
  if [[ "$DRY_RUN" == "true" ]]; then
    log "[DRY-RUN] Would disable ssh.socket if enabled"
    return 0
  fi

  if ! systemctl list-unit-files 2>/dev/null | grep -q '^ssh.socket'; then
    dbg "ssh.socket unit not present"
    return 0
  fi

  if systemctl is-enabled ssh.socket &>/dev/null; then
    log "Disabling ssh.socket (required for custom SSH ports)"
    systemctl stop ssh.socket
    systemctl disable ssh.socket
  fi

  local svc
  svc=$(ssh_service_name)
  systemctl enable "$svc" 2>/dev/null || true
  check_pass "ssh.socket disabled; ${svc}.service enabled"
}

verify_ssh_ports_listening() {
  if [[ "$DRY_RUN" == "true" ]]; then
    return 0
  fi

  local ports_block port
  ports_block=$(build_ssh_ports_block)

  while read -r line; do
    [[ "$line" =~ ^Port[[:space:]]+ ]] || continue
    port="${line#Port }"
    if ss -tln | grep -qE ":${port}[[:space:]]"; then
      check_pass "SSH listening on port ${port}"
    else
      err "sshd is not listening on port ${port}"
      check_fail "SSH not listening on port ${port}"
      return 1
    fi
  done <<< "$ports_block"
}

ensure_sshd_include() {
  if ! grep -qE '^Include /etc/ssh/sshd_config\.d/\*\.conf' "$SSHD" 2>/dev/null; then
    if [[ "$DRY_RUN" == "true" ]]; then
      log "[DRY-RUN] Would add Include directive to $SSHD"
    else
      echo "Include /etc/ssh/sshd_config.d/*.conf" >> "$SSHD"
    fi
  fi
}

########################################
# PREFLIGHT
########################################

echo "=== VPS Bootstrap v${VERSION} ==="
[[ "$DRY_RUN" == "true" ]] && warn "DRY-RUN mode: no changes will be applied"

load_env_file
validate_root

case "${ALLOW_SSH_FORWARDING:-false}" in
  true|yes|1|TRUE|YES) ALLOW_SSH_FORWARDING=true ;;
esac

if parse_bool_env "${SET_SUDO_PASSWORD:-false}"; then
  SET_SUDO_PASSWORD=true
fi
if parse_bool_env "${SKIP_SUDO_PASSWORD:-false}"; then
  SKIP_SUDO_PASSWORD=true
fi

if [[ "$SET_SUDO_PASSWORD" == "true" && "$SKIP_SUDO_PASSWORD" == "true" ]]; then
  err "Cannot use --set-sudo-password and --skip-sudo-password together"
  exit 1
fi

if [[ "$FINALIZE_SSH_PORT" == "true" ]]; then
  detect_ports_for_finalize
  validate_ssh_port
else
  ask_if_empty NEW_USER "Admin username"
  ask_if_empty PUB_KEY "SSH public key (ed25519 recommended)"
  ask_if_empty SSH_PORT "SSH port (default 22)"
  SSH_PORT=${SSH_PORT:-22}

  validate_username
  validate_ssh_port
  validate_pubkey
  detect_current_ssh_port
fi

########################################
# SYSTEM PACKAGES
########################################

setup_packages() {
  log "Ensuring base packages..."

  run apt-get update -y

  local required=(
    ufw fail2ban auditd
    unattended-upgrades sudo curl wget vim git ca-certificates
  )
  local optional=(apt-listchanges needrestart audispd-plugins)

  for pkg in "${required[@]}"; do
    if dpkg -s "$pkg" &>/dev/null; then
      dbg "$pkg already installed"
    else
      log "Installing $pkg"
      run apt-get install -y "$pkg"
    fi
  done

  if [[ "$DRY_RUN" != "true" ]]; then
    check_pass "APT repositories reachable"
  fi

  for pkg in "${optional[@]}"; do
    if dpkg -s "$pkg" &>/dev/null; then
      dbg "$pkg already installed"
    else
      log "Installing optional $pkg"
      apt-get install -y "$pkg" || warn "Optional package not available: $pkg"
    fi
  done

  check_pass "Base packages installed"
}

########################################
# USER + SSH KEYS
########################################

setup_user() {
  if [[ "$FINALIZE_SSH_PORT" == "true" ]]; then
    return 0
  fi

  if id "$NEW_USER" &>/dev/null; then
    warn "User $NEW_USER already exists"
  else
    log "Creating user $NEW_USER"
    run adduser --disabled-password --gecos "" "$NEW_USER"
    run usermod -aG sudo "$NEW_USER"
  fi

  local user_home
  user_home=$(get_user_home)
  [[ -n "$user_home" ]] || { err "Could not resolve home for $NEW_USER"; exit 1; }

  local ssh_dir="$user_home/.ssh"
  local auth_keys="$ssh_dir/authorized_keys"

  run mkdir -p "$ssh_dir"
  run chmod 700 "$ssh_dir"
  run touch "$auth_keys"

  if [[ "$DRY_RUN" != "true" ]]; then
    if ! grep -qxF "$PUB_KEY" "$auth_keys"; then
      echo "$PUB_KEY" >> "$auth_keys"
      log "SSH key added"
    else
      log "SSH key already present"
    fi
    chmod 600 "$auth_keys"
    chown -R "$NEW_USER:$NEW_USER" "$ssh_dir"
  else
    log "[DRY-RUN] Would configure authorized_keys for $NEW_USER"
  fi

  check_pass "Admin user and SSH key configured"
}

admin_password_is_set() {
  local hash
  hash=$(getent shadow "$NEW_USER" 2>/dev/null | cut -d: -f2)
  [[ "$hash" =~ ^\$[0-9A-Za-z]+\$ ]]
}

setup_admin_sudo_password() {
  if [[ "$FINALIZE_SSH_PORT" == "true" || "$DRY_RUN" == "true" ]]; then
    return 0
  fi

  if [[ "$SKIP_SUDO_PASSWORD" == "true" ]]; then
    warn "Skipping sudo password setup"
    check_warn "Admin sudo password not set (skipped)"
    return 0
  fi

  if admin_password_is_set; then
    log "Admin user already has a password configured"
    check_pass "Admin sudo password already set"
    return 0
  fi

  local should_set=false

  if [[ "$SET_SUDO_PASSWORD" == "true" ]]; then
    should_set=true
  elif [[ -t 0 ]]; then
    echo "" >&2
    warn "SSH uses keys only. This password is for sudo, not for SSH login."
    if ask_yes_no "Set sudo password for ${NEW_USER}?" "y"; then
      should_set=true
    fi
  else
    warn "No TTY — skipping sudo password. Run later: sudo passwd ${NEW_USER}"
    check_warn "Admin sudo password not set (no TTY)"
    return 0
  fi

  if [[ "$should_set" != "true" ]]; then
    warn "Skipped. Set later with: sudo passwd ${NEW_USER}"
    check_warn "Admin sudo password not set"
    return 0
  fi

  if [[ ! -t 0 ]]; then
    err "Cannot set password without an interactive terminal"
    check_warn "Admin sudo password not set (no TTY)"
    return 0
  fi

  log "Setting password for ${NEW_USER} (sudo only — SSH remains key-only)"
  if passwd "$NEW_USER"; then
    check_pass "Admin sudo password configured"
  else
    check_warn "Password setup failed or cancelled"
  fi
}

########################################
# SUDO HARDENING
########################################

sudoers_content_valid() {
  local content="$1"
  local tmp
  tmp=$(mktemp)
  printf '%s\n' "$content" > "$tmp"
  chmod 0440 "$tmp"
  visudo -cf "$tmp" &>/dev/null
  local rc=$?
  rm -f "$tmp"
  return $rc
}

build_sudoers_content() {
  local -n _out_ref="$1"

  local extended_content
  extended_content=$(cat <<EOF
# Managed by vps-bootstrap v${VERSION}
Defaults logfile=/var/log/sudo.log
Defaults log_input
Defaults log_output
Defaults use_pty
Defaults passwd_timeout=5
Defaults timestamp_timeout=15
${NEW_USER} ALL=(ALL:ALL) ALL
EOF
)

  local basic_content
  basic_content=$(cat <<EOF
# Managed by vps-bootstrap v${VERSION}
# Sudo events are logged via syslog (see /var/log/auth.log).
Defaults use_pty
Defaults passwd_timeout=5
Defaults timestamp_timeout=15
${NEW_USER} ALL=(ALL:ALL) ALL
EOF
)

  if [[ "$DRY_RUN" == "true" ]]; then
    _out_ref="$basic_content"
    return 0
  fi

  if sudoers_content_valid "$extended_content"; then
    dbg "Using extended sudo logging (logfile + I/O)"
    _out_ref="$extended_content"
  else
    warn "Sudo version does not support logfile/log_input/log_output; using syslog"
    _out_ref="$basic_content"
  fi
}

setup_sudo() {
  if [[ "$FINALIZE_SSH_PORT" == "true" ]]; then
    return 0
  fi

  local sudoers_file="/etc/sudoers.d/99-vps-bootstrap-${NEW_USER}"
  local sudoers_content=""
  build_sudoers_content sudoers_content

  write_file "$sudoers_file" "$sudoers_content" 440

  if [[ "$DRY_RUN" != "true" ]]; then
    visudo -cf "$sudoers_file" >/dev/null
  fi

  check_pass "Sudo hardened with logging"
}

########################################
# SSH BANNER
########################################

setup_banner() {
  write_file "/etc/issue.net" "$(cat <<'EOF'
***************************************************************************
                            AUTHORIZED ACCESS ONLY
 Unauthorized access or use is prohibited and may be subject to prosecution.
 All activity is monitored and logged.
***************************************************************************
EOF
)" 644

  check_pass "Legal SSH banner configured"
}

########################################
# SSH HARDENING (DROP-IN)
########################################

build_ssh_ports_block() {
  local ports=()

  if [[ "$FINALIZE_SSH_PORT" == "true" ]]; then
    ports+=("$SSH_PORT")
  elif [[ "$SSH_PORT" != "$OLD_SSH_PORT" ]] && { [[ "$KEEP_PORT_22" == "true" ]] || [[ "$OLD_SSH_PORT" == "22" ]]; }; then
    ports+=("$OLD_SSH_PORT" "$SSH_PORT")
  else
    ports+=("$SSH_PORT")
  fi

  local line
  for line in "${ports[@]}"; do
    echo "Port $line"
  done
}

write_ssh_dropin() {
  local ports_block
  ports_block=$(build_ssh_ports_block)

  local allow_users_line=""
  if [[ -n "${NEW_USER:-}" ]]; then
    allow_users_line="AllowUsers ${NEW_USER}"
  fi

  local tcp_forwarding="no"
  local agent_forwarding="no"
  if [[ "$ALLOW_SSH_FORWARDING" == "true" ]]; then
    tcp_forwarding="yes"
    agent_forwarding="yes"
  fi

  local content
  content=$(cat <<EOF
# Managed by vps-bootstrap v${VERSION}
# Do not edit manually — changes may be overwritten on re-run.

${ports_block}

PermitRootLogin no
PubkeyAuthentication yes
PasswordAuthentication no
KbdInteractiveAuthentication no
PermitEmptyPasswords no
AuthenticationMethods publickey

MaxAuthTries 3
MaxSessions 3
MaxStartups 10:30:60
LoginGraceTime 30
ClientAliveInterval 300
ClientAliveCountMax 2

X11Forwarding no
AllowTcpForwarding ${tcp_forwarding}
AllowAgentForwarding ${agent_forwarding}
PermitTunnel no
GatewayPorts no

UseDNS no
LogLevel VERBOSE
Banner /etc/issue.net

${allow_users_line}

# Modern algorithms only
KexAlgorithms curve25519-sha256,curve25519-sha256@libssh.org,diffie-hellman-group16-sha512,diffie-hellman-group18-sha512
Ciphers chacha20-poly1305@openssh.com,aes256-gcm@openssh.com,aes128-gcm@openssh.com
MACs hmac-sha2-512-etm@openssh.com,hmac-sha2-256-etm@openssh.com
HostKeyAlgorithms ssh-ed25519,rsa-sha2-512,rsa-sha2-256
EOF
)

  write_file "$SSHD_DROPIN" "$content" 644
  ensure_sshd_include
  backup_sshd

  if [[ "$SSH_PORT" != "$OLD_SSH_PORT" ]] && [[ "$FINALIZE_SSH_PORT" != "true" ]]; then
    warn "SSH port migration: listening on $OLD_SSH_PORT and $SSH_PORT"
    warn "Test login on port $SSH_PORT, then run: $0 --finalize-ssh-port"
  fi

  check_pass "SSH hardening drop-in applied"
}

validate_ssh_config() {
  log "Validating SSH configuration"
  if [[ "$DRY_RUN" == "true" ]]; then
    log "[DRY-RUN] Would run sshd -t"
    return 0
  fi

  mkdir -p /run/sshd
  chmod 0755 /run/sshd
  sshd -t
  check_pass "sshd -t validation passed"
}

safe_restart_ssh() {
  validate_ssh_config || { rollback; exit 1; }

  ensure_ssh_service_not_socket_activated

  log "Restarting SSH service"
  restart_ssh_service
  sleep 2

  local svc
  svc=$(ssh_service_name)

  if [[ "$DRY_RUN" != "true" ]] && ! systemctl is-active --quiet "$svc"; then
    err "SSH service failed after restart"
    rollback
    exit 1
  fi

  if [[ "$DRY_RUN" != "true" ]]; then
    verify_ssh_ports_listening || {
      warn "SSH port mismatch — check: systemctl status ssh.socket; ss -tlnp | grep ssh"
    }
  fi

  log "SSH service active"
  check_pass "SSH service running"
}

finalize_ssh_port() {
  if [[ "$FINALIZE_SSH_PORT" != "true" ]]; then
    return 0
  fi

  log "Finalizing SSH port migration to $SSH_PORT"

  if [[ -z "${NEW_USER:-}" ]]; then
    NEW_USER=$(grep -E '^AllowUsers ' "$SSHD_DROPIN" 2>/dev/null | awk '{print $2}' || true)
  fi

  write_ssh_dropin

  if [[ "$DRY_RUN" != "true" ]]; then
    remove_legacy_ssh_ufw_rules
  fi

  safe_restart_ssh
  check_pass "SSH port finalized on $SSH_PORT"
}

apply_ssh_hardening() {
  if [[ "$FINALIZE_SSH_PORT" == "true" ]]; then
    finalize_ssh_port
    return 0
  fi

  cleanup_legacy_configs
  sanitize_main_sshd_config
  write_ssh_dropin
  safe_restart_ssh
}

########################################
# FIREWALL (UFW)
########################################

ufw_port_rule_exists() {
  local port="$1"
  ufw status | grep -qE "${port}/tcp[[:space:]]+ALLOW"
}

remove_ufw_allow_port() {
  local port="$1"
  local removed=0

  if [[ "$DRY_RUN" == "true" ]]; then
    log "[DRY-RUN] Would remove UFW allow rules for port ${port}/tcp"
    return 0
  fi

  while ufw_port_rule_exists "$port"; do
    if ufw delete allow "${port}"/tcp >/dev/null 2>&1; then
      removed=$((removed + 1))
    else
      break
    fi
    if (( removed > 10 )); then
      warn "Stopped after removing 10 UFW rules for port ${port}"
      break
    fi
  done

  if (( removed > 0 )); then
    log "Removed ${removed} UFW rule(s) for port ${port}"
  fi
}

remove_legacy_ssh_ufw_rules() {
  local -a ports_to_remove=()

  if [[ "$OLD_SSH_PORT" != "$SSH_PORT" ]]; then
    ports_to_remove+=("$OLD_SSH_PORT")
  fi

  if [[ "$SSH_PORT" != "22" ]]; then
    ports_to_remove+=("22")
  fi

  local port seen=""
  for port in "${ports_to_remove[@]}"; do
    [[ "$port" == "$SSH_PORT" ]] && continue
    [[ " ${seen} " == *" ${port} "* ]] && continue
    seen+=" ${port}"
    remove_ufw_allow_port "$port"
  done
}

setup_firewall() {
  log "Configuring UFW"

  run ufw default deny incoming
  run ufw default allow outgoing

  # SSH: open target port always
  run ufw allow "${SSH_PORT}"/tcp comment 'vps-bootstrap SSH'

  # During migration, keep old port open
  if [[ "$SSH_PORT" != "$OLD_SSH_PORT" ]] && [[ "$FINALIZE_SSH_PORT" != "true" ]]; then
    run ufw allow "${OLD_SSH_PORT}"/tcp comment 'SSH legacy port (migration)'
  fi

  if [[ "$WEB_PORTS" == "true" ]]; then
    run ufw allow 80/tcp comment 'HTTP'
    run ufw allow 443/tcp comment 'HTTPS'
  fi

  if [[ "$DRY_RUN" != "true" ]]; then
    if ! ufw status | grep -q "Status: active"; then
      ufw --force enable
    else
      log "UFW already active"
    fi
  fi

  check_pass "UFW configured (default deny incoming)"
}

########################################
# FAIL2BAN
########################################

setup_fail2ban() {
  log "Configuring Fail2Ban"

  local jail="/etc/fail2ban/jail.local"
  local ignore_ip="127.0.0.1/8 ::1"
  local f2b_ports
  f2b_ports=$(get_fail2ban_ssh_ports)
  [[ -n "${ADMIN_IP:-}" ]] && ignore_ip="${ignore_ip} ${ADMIN_IP}"

  write_file "$jail" "$(cat <<EOF
[DEFAULT]
bantime  = 1h
findtime = 10m
maxretry = 3
backend  = systemd
banaction = ufw
ignoreip = ${ignore_ip}

[sshd]
enabled  = true
port     = ${f2b_ports}
filter   = sshd
maxretry = 3
bantime  = 1h

[recidive]
enabled  = true
logpath  = /var/log/fail2ban.log
filter   = recidive
maxretry = 3
findtime = 1d
bantime  = 1w
EOF
)"

  run systemctl enable fail2ban
  run systemctl restart fail2ban
  check_pass "Fail2Ban configured (sshd + recidive)"
}

########################################
# UNATTENDED UPGRADES
########################################

setup_unattended_upgrades() {
  log "Configuring automatic security updates"

  write_file "/etc/apt/apt.conf.d/20auto-upgrades" "$(cat <<'EOF'
APT::Periodic::Update-Package-Lists "1";
APT::Periodic::Unattended-Upgrade "1";
APT::Periodic::AutocleanInterval "7";
APT::Periodic::Download-Upgradeable-Packages "1";
EOF
)"

  write_file "/etc/apt/apt.conf.d/50unattended-upgrades" "$(cat <<'EOF'
Unattended-Upgrade::Allowed-Origins {
    "${distro_id}:${distro_codename}";
    "${distro_id}:${distro_codename}-security";
    "${distro_id}ESMApps:${distro_codename}-apps-security";
    "${distro_id}ESM:${distro_codename}-infra-security";
};
Unattended-Upgrade::Remove-Unused-Kernel-Packages "true";
Unattended-Upgrade::Remove-Unused-Dependencies "true";
Unattended-Upgrade::Automatic-Reboot "false";
Unattended-Upgrade::Automatic-Reboot-Time "03:30";
EOF
)"

  run systemctl enable unattended-upgrades 2>/dev/null || true
  check_pass "Unattended security upgrades enabled"
}

########################################
# AUDITD
########################################

setup_auditd() {
  log "Configuring auditd"

  local auth_keys_rule=""
  if [[ -n "${NEW_USER:-}" ]] && [[ "$FINALIZE_SSH_PORT" != "true" ]]; then
    local user_home
    user_home=$(get_user_home)
    if [[ -n "$user_home" ]]; then
      auth_keys_rule="-w ${user_home}/.ssh/authorized_keys -p wa -k admin_ssh_keys"
    fi
  fi

  write_file "/etc/audit/rules.d/99-vps-bootstrap.rules" "$(cat <<EOF
-D
-b 8192
-f 1

-w /etc/passwd -p wa -k identity
-w /etc/group -p wa -k identity
-w /etc/shadow -p wa -k identity
-w /etc/gshadow -p wa -k identity
-w /etc/sudoers -p wa -k scope
-w /etc/sudoers.d/ -p wa -k scope
-w /etc/ssh/sshd_config -p wa -k sshd_config
-w /etc/ssh/sshd_config.d/ -p wa -k sshd_config
-w /root/.ssh/ -p wa -k root_ssh
${auth_keys_rule}

-a always,exit -F arch=b64 -S adjtimex,settimeofday -k time_change
-a always,exit -F arch=b32 -S adjtimex,settimeofday -k time_change
-w /etc/localtime -p wa -k time_change

-e 2
EOF
)" 640

  if [[ "$DRY_RUN" != "true" ]]; then
    augenrules --load 2>/dev/null || true
  fi

  run systemctl enable auditd
  run systemctl restart auditd
  check_pass "Auditd rules loaded"
}

########################################
# SYSCTL HARDENING
########################################

setup_sysctl() {
  log "Applying kernel hardening (sysctl)"

  write_file "/etc/sysctl.d/99-vps-bootstrap.conf" "$(cat <<'EOF'
# Network
net.ipv4.conf.default.rp_filter = 1
net.ipv4.conf.all.rp_filter = 1
net.ipv4.conf.all.accept_redirects = 0
net.ipv4.conf.default.accept_redirects = 0
net.ipv6.conf.all.accept_redirects = 0
net.ipv6.conf.default.accept_redirects = 0
net.ipv4.conf.all.send_redirects = 0
net.ipv4.conf.default.send_redirects = 0
net.ipv4.icmp_echo_ignore_broadcasts = 1
net.ipv4.icmp_ignore_bogus_error_responses = 1
net.ipv4.tcp_syncookies = 1
net.ipv4.conf.all.accept_source_route = 0
net.ipv4.conf.default.accept_source_route = 0
net.ipv6.conf.all.accept_source_route = 0
net.ipv6.conf.default.accept_source_route = 0

# Kernel
kernel.randomize_va_space = 2
kernel.kptr_restrict = 2
kernel.dmesg_restrict = 1
kernel.yama.ptrace_scope = 1
fs.suid_dumpable = 0

# Filesystem links
fs.protected_hardlinks = 1
fs.protected_symlinks = 1
fs.protected_fifos = 2
fs.protected_regular = 2
EOF
)"

  if [[ "$DRY_RUN" != "true" ]]; then
    sysctl --system >/dev/null 2>&1 || sysctl -p /etc/sysctl.d/99-vps-bootstrap.conf
  fi

  check_pass "Kernel sysctl hardening applied"
}

########################################
# RESOURCE LIMITS
########################################

setup_limits() {
  log "Configuring resource limits"

  local limits_extra=""
  if [[ -n "${NEW_USER:-}" ]] && [[ "$FINALIZE_SSH_PORT" != "true" ]]; then
    limits_extra="${NEW_USER} soft nproc 512
${NEW_USER} hard nproc 512"
  fi

  write_file "/etc/security/limits.d/99-vps-bootstrap.conf" "$(cat <<EOF
# Managed by vps-bootstrap v${VERSION}
* soft nofile 65536
* hard nofile 65536
${limits_extra}
EOF
)"

  check_pass "Resource limits configured"
}

########################################
# JOURNALD
########################################

setup_journald() {
  log "Configuring journald log retention"

  write_file "/etc/systemd/journald.conf.d/99-vps-bootstrap.conf" "$(cat <<'EOF'
[Journal]
SystemMaxUse=100M
RuntimeMaxUse=50M
MaxRetentionSec=2week
EOF
)"

  run systemctl restart systemd-journald 2>/dev/null || true
  check_pass "Journald retention configured"
}

########################################
# LOGROTATE
########################################

setup_logrotate() {
  log "Configuring log rotation"

  write_file "/etc/logrotate.d/vps-bootstrap" "$(cat <<'EOF'
/var/log/sudo.log {
    weekly
    rotate 4
    compress
    delaycompress
    missingok
    notifempty
    create 0600 root root
}

/var/log/fail2ban.log {
    weekly
    rotate 4
    compress
    delaycompress
    missingok
    notifempty
}
EOF
)"

  check_pass "Log rotation configured"
}

########################################
# NEEDRESTART
########################################

setup_needrestart() {
  if ! command -v needrestart &>/dev/null; then
    dbg "needrestart not installed — skipping"
    return 0
  fi

  log "Configuring needrestart"

  write_file "/etc/needrestart/conf.d/vps-bootstrap.conf" "$(cat <<'EOF'
# List services needing restart after upgrades; do not auto-restart
$nrconf{restart} = 'l';
EOF
)"

  check_pass "needrestart configured (list-only mode)"
}

########################################
# DISABLE UNNECESSARY SERVICES
########################################

disable_unnecessary_services() {
  log "Disabling unnecessary services"

  local services=(avahi-daemon cups cups-browsed bluetooth)
  local svc

  for svc in "${services[@]}"; do
    if systemctl list-unit-files | grep -q "^${svc}.service"; then
      if systemctl is-enabled "$svc" &>/dev/null; then
        run systemctl disable --now "$svc" 2>/dev/null || true
        dbg "Disabled $svc"
      fi
    fi
  done

  check_pass "Unnecessary services reviewed"
}

########################################
# TIME SYNC
########################################

setup_time_sync() {
  log "Ensuring time synchronization"

  if systemctl list-unit-files | grep -q '^systemd-timesyncd.service'; then
    run systemctl enable systemd-timesyncd 2>/dev/null || true
    run systemctl start systemd-timesyncd 2>/dev/null || true
    check_pass "systemd-timesyncd enabled"
  elif command -v chronyc &>/dev/null; then
    run systemctl enable chrony 2>/dev/null || true
    run systemctl start chrony 2>/dev/null || true
    check_pass "chrony enabled"
  else
    check_warn "No time sync service detected — install chrony manually"
  fi
}

########################################
# LOCK ROOT PASSWORD LOGIN
########################################

lock_root_account() {
  if [[ "$FINALIZE_SSH_PORT" == "true" ]]; then
    return 0
  fi

  log "Locking root password login"
  run passwd -l root 2>/dev/null || true
  check_pass "Root password locked"
}

########################################
# FINAL REPORT
########################################

print_report() {
  echo ""
  echo "=========================================="
  echo "  BOOTSTRAP REPORT v${VERSION}"
  echo "=========================================="

  local entry status msg
  local pass=0 fail=0 warn_count=0

  for entry in "${CHECK_RESULTS[@]}"; do
    status="${entry%%|*}"
    msg="${entry#*|}"
    case "$status" in
      PASS) echo -e "  ${GREEN}[PASS]${RESET} $msg"; pass=$((pass + 1)) ;;
      FAIL) echo -e "  ${RED}[FAIL]${RESET} $msg"; fail=$((fail + 1)) ;;
      WARN) echo -e "  ${YELLOW}[WARN]${RESET} $msg"; warn_count=$((warn_count + 1)) ;;
    esac
  done

  echo ""
  echo "Summary: ${pass} passed, ${fail} failed, ${warn_count} warnings"
  echo ""

  if [[ "$FINALIZE_SSH_PORT" != "true" && -n "${NEW_USER:-}" ]]; then
    echo "Login command:"
    echo "  ssh -p ${SSH_PORT} ${NEW_USER}@YOUR_SERVER_IP"
    echo ""
    if [[ "$SSH_PORT" != "$OLD_SSH_PORT" ]]; then
      warn "Port migration active — test new port before running --finalize-ssh-port"
    fi
  fi

  if [[ "$DRY_RUN" == "true" ]]; then
    warn "DRY-RUN completed — no changes were applied"
  else
    warn "Safe to re-run this script (idempotent)"
  fi

  echo ""
  echo "Post-bootstrap checklist (manual):"
  echo "  [ ] Test SSH login on port ${SSH_PORT}"
  echo "  [ ] Confirm sudo works: sudo whoami"
  echo "  [ ] Configure off-site backups"
  echo "  [ ] Set up monitoring/alerts (disk, load, fail2ban)"
  echo "  [ ] Deploy application stack (nginx, docker, etc.)"
  echo "  [ ] Configure TLS certificates if serving web traffic"
  echo "=========================================="
}

########################################
# EXECUTION PIPELINE
########################################

main() {
  if [[ "$FINALIZE_SSH_PORT" == "true" ]]; then
    setup_packages
    apply_ssh_hardening
    setup_firewall
    setup_fail2ban
    print_report
    return 0
  fi

  validate_os
  validate_disk_space
  setup_packages
  setup_user
  verify_ssh_access_ready
  setup_admin_sudo_password
  setup_sudo
  setup_banner
  setup_firewall
  apply_ssh_hardening
  setup_fail2ban
  setup_unattended_upgrades
  setup_auditd
  setup_sysctl
  setup_limits
  setup_journald
  setup_logrotate
  setup_needrestart
  disable_unnecessary_services
  setup_time_sync
  lock_root_account
  print_report
}

main
