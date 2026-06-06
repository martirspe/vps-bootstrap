#!/usr/bin/env bash
set -euo pipefail
IFS=$'\n\t'

########################################
# IDEMPOTENT VPS HARDENING (ENTERPRISE)
########################################

# ---------- COLORS ----------
GREEN="\e[32m"; RED="\e[31m"; YELLOW="\e[33m"; RESET="\e[0m"

log(){ echo -e "${GREEN}[INFO]${RESET} $1"; }
warn(){ echo -e "${YELLOW}[WARN]${RESET} $1"; }
err(){ echo -e "${RED}[ERROR]${RESET} $1"; }

trap 'err "Script failed at line $LINENO"' ERR

# ---------- GLOBALS ----------
BACKUP_DIR="/root/ssh-backups"
mkdir -p "$BACKUP_DIR"

SSHD="/etc/ssh/sshd_config"
TIMESTAMP=$(date +%Y%m%d-%H%M%S)

########################################
# INPUT SAFE READ (IDEMPOTENT FRIENDLY)
########################################

ask_if_empty() {
  local var_name="$1"
  local prompt="$2"

  local current_value="${!var_name:-}"

  if [[ -z "$current_value" ]]; then
    read -rp "$prompt: " value
    printf -v "$var_name" "%s" "$value"
  fi
}

echo "=== IDEMPOTENT VPS BOOTSTRAP ==="

ask_if_empty NEW_USER "Nuevo usuario admin"
ask_if_empty PUB_KEY "Public SSH key (ssh-rsa/ed25519)"
ask_if_empty SSH_PORT "SSH port (default 22)"

SSH_PORT=${SSH_PORT:-22}

########################################
# SYSTEM UPDATE (SAFE)
########################################

log "Ensuring base packages..."

apt update -y >/dev/null 2>&1 || true

PACKAGES=(
  ufw fail2ban auditd unattended-upgrades sudo curl wget vim git
)

for pkg in "${PACKAGES[@]}"; do
  if dpkg -s "$pkg" &>/dev/null; then
    log "$pkg already installed"
  else
    log "Installing $pkg"
    apt install -y "$pkg"
  fi
done

########################################
# USER CREATION (IDEMPOTENT)
########################################

if id "$NEW_USER" &>/dev/null; then
  warn "User $NEW_USER already exists"
else
  log "Creating user $NEW_USER"
  adduser --disabled-password --gecos "" "$NEW_USER"
  usermod -aG sudo "$NEW_USER"
fi

########################################
# SSH KEYS (IDEMPOTENT WRITE)
########################################

USER_HOME=$(eval echo "~$NEW_USER")
SSH_DIR="$USER_HOME/.ssh"
AUTH_KEYS="$SSH_DIR/authorized_keys"

log "Configuring SSH key (idempotent)"

mkdir -p "$SSH_DIR"
chmod 700 "$SSH_DIR"

touch "$AUTH_KEYS"

# Add key only if not exists
if ! grep -qxF "$PUB_KEY" "$AUTH_KEYS"; then
  echo "$PUB_KEY" >> "$AUTH_KEYS"
  log "SSH key added"
else
  log "SSH key already present"
fi

chmod 600 "$AUTH_KEYS"
chown -R "$NEW_USER:$NEW_USER" "$SSH_DIR"

########################################
# BACKUP SSH CONFIG (ONCE PER RUN)
########################################

BACKUP_FILE="$BACKUP_DIR/sshd_config.$TIMESTAMP"

log "Backing up SSH config"
cp "$SSHD" "$BACKUP_FILE"

########################################
# SSH CONFIG APPLY (IDEMPOTENT PATCHING)
########################################

set_sshd_value() {
  local key="$1"
  local value="$2"

  if grep -qE "^[# ]*${key}" "$SSHD"; then
    sed -i "s|^[# ]*${key}.*|${key} ${value}|" "$SSHD"
  else
    echo "${key} ${value}" >> "$SSHD"
  fi
}

apply_ssh_hardening() {

  log "Applying SSH hardening safely"

  set_sshd_value "Port" "$SSH_PORT"
  set_sshd_value "MaxAuthTries" "3"
  set_sshd_value "LoginGraceTime" "30"
  set_sshd_value "X11Forwarding" "no"
  set_sshd_value "AllowTcpForwarding" "no"
  set_sshd_value "PermitRootLogin" "no"

  if ! grep -q "PubkeyAuthentication yes" "$SSHD"; then
    echo "PubkeyAuthentication yes" >> "$SSHD"
  fi
}

########################################
# SAFE SSH VALIDATION
########################################

validate_ssh() {
  log "Validating SSH config"
  mkdir -p /run/sshd
  chmod 0755 /run/sshd

  sshd -t
}

########################################
# ROLLBACK SYSTEM
########################################

rollback() {
  warn "ROLLBACK ACTIVATED"

  cp "$BACKUP_FILE" "$SSHD" || true
  systemctl restart ssh || true

  warn "Rollback completed"
}

########################################
# SAFE RESTART (IDEMPOTENT + GUARD)
########################################

safe_restart() {

  validate_ssh || { rollback; exit 1; }

  log "Restarting SSH safely"
  systemctl restart ssh

  sleep 2

  if ! systemctl is-active --quiet ssh; then
    err "SSH failed after restart"
    rollback
    exit 1
  fi

  log "SSH active OK"
}

########################################
# FIREWALL (IDEMPOTENT)
########################################

setup_firewall() {

  log "Configuring UFW safely"

  ufw allow "$SSH_PORT"/tcp >/dev/null || true
  ufw allow 80/tcp >/dev/null || true
  ufw allow 443/tcp >/dev/null || true

  if ! ufw status | grep -q "Status: active"; then
    ufw --force enable
  else
    log "UFW already active"
  fi
}

########################################
# FAIL2BAN (IDEMPOTENT)
########################################

setup_fail2ban() {

  log "Configuring Fail2Ban"

  local jail="/etc/fail2ban/jail.local"

  if [[ ! -f "$jail" ]]; then
    cat > "$jail" <<EOF
[sshd]
enabled = true
port = $SSH_PORT
maxretry = 3
findtime = 10m
bantime = 1h
EOF
  else
    if ! grep -q "port = $SSH_PORT" "$jail"; then
      sed -i "s|port = .*|port = $SSH_PORT|" "$jail" || true
    fi
  fi

  systemctl enable fail2ban >/dev/null || true
  systemctl restart fail2ban || true
}

########################################
# EXECUTION PIPELINE
########################################

apply_ssh_hardening
setup_firewall
setup_fail2ban

safe_restart

########################################
# OUTPUT
########################################

echo ""
warn "=== COMPLETED (IDEMPOTENT RUN SAFE) ==="
echo "User: $NEW_USER"
echo "SSH Port: $SSH_PORT"
echo ""
echo "Login:"
echo "ssh -p $SSH_PORT $NEW_USER@SERVER_IP"
echo ""
warn "Safe to re-run this script anytime"