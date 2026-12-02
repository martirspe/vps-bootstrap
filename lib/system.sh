#!/usr/bin/env bash

package_installed() {
  [[ $(dpkg-query -W -f='${Status}' "$1" 2>/dev/null) == 'install ok installed' ]]
}

setup_packages() {
  local pkg
  local missing=()
  local required=(openssh-server iproute2 ufw fail2ban python3-systemd auditd unattended-upgrades
    sudo logrotate curl wget vim git ca-certificates)
  for pkg in "${required[@]}"; do
    if ! package_installed "$pkg"; then missing+=("$pkg"); fi
  done
  if (( ${#missing[@]} )); then
    apt-get -o DPkg::Lock::Timeout=120 update
    DEBIAN_FRONTEND=noninteractive NEEDRESTART_MODE=l \
      apt-get -o DPkg::Lock::Timeout=120 install -y -- "${missing[@]}"
  fi
}

setup_admin() {
  local account uid gid home shell
  if ! getent passwd "$NEW_USER" >/dev/null; then
    adduser --disabled-password --gecos '' "$NEW_USER"
  fi
  account=$(getent passwd "$NEW_USER")
  IFS=: read -r _ _ uid gid _ home shell <<< "$account"
  [[ $uid =~ ^[0-9]+$ && $uid != 0 && $gid =~ ^[0-9]+$ && $home == /* && -d $home &&
      -x $shell && $shell != */nologin && $shell != */false ]] ||
    die "Admin account has an invalid UID, home or login shell."

  # Key paths under an existing user's home must never be written as root.
  runuser -u "$NEW_USER" -- bash -eu -c '
    umask 077
    dir=$1/.ssh
    file=$dir/authorized_keys
    [[ ! -L $dir && ! -L $file ]] || exit 1
    mkdir -p -- "$dir"
    chmod 0700 -- "$dir"
    touch -- "$file"
    chmod 0600 -- "$file"
    if ! grep -Fxq -- "$2" "$file"; then
      printf "\n%s\n" "$2" >> "$file"
    fi
  ' bash "$home" "$PUB_KEY" || die "Unable to install the SSH key as $NEW_USER."

  if [[ $SET_SUDO_PASSWORD == true ]]; then
    [[ -t 0 ]] || die "--set-sudo-password requires an interactive terminal."
    passwd "$NEW_USER"
  elif [[ $SKIP_SUDO_PASSWORD != true && -t 0 ]]; then
    local shadow answer
    shadow=$(getent shadow "$NEW_USER" | cut -d: -f2)
    if [[ $shadow != \$* ]]; then
      read -r -p "Set a sudo password for $NEW_USER now? [Y/n] " answer || answer=n
      case $answer in
        ''|y|Y) passwd "$NEW_USER" ;;
      esac
    fi
  fi

  local policy="/etc/sudoers.d/99-vps-bootstrap-$NEW_USER"
  local content old_mode='' old_content=''
  content=$(cat <<EOF
# Managed by vps-bootstrap.
Defaults:$NEW_USER use_pty,passwd_timeout=5,timestamp_timeout=15,logfile=/var/log/sudo.log
$NEW_USER ALL=(ALL:ALL) ALL
EOF
)
  [[ ! -L $policy ]] || die "Managed sudoers file is a symlink."
  if [[ -f $policy ]]; then
    old_mode=$(stat -c '%a' "$policy")
    old_content=$(< "$policy")
  fi
  local tmp
  tmp=$(mktemp)
  printf '%s\n' "$content" > "$tmp"
  chmod 0440 "$tmp"
  if ! visudo -cf "$tmp"; then
    rm -f -- "$tmp"
    die "Generated sudo policy is invalid."
  fi
  rm -f -- "$tmp"
  write_file "$policy" "$content" 440
  if ! visudo -c; then
    if [[ -n $old_mode ]]; then
      write_file "$policy" "$old_content" "$old_mode"
    else
      rm -f -- "$policy"
    fi
    die "Effective sudoers configuration is invalid."
  fi
  sudo -l -U "$NEW_USER" >/dev/null || die "Sudo policy does not grant access to $NEW_USER."
}

setup_fail2ban() {
  local ignore_ip='127.0.0.1/8 ::1'
  if [[ -n $ADMIN_IP ]]; then ignore_ip+=" $ADMIN_IP"; fi
  write_file "$FAIL2BAN_JAIL" "$(cat <<EOF
# Managed by vps-bootstrap.
[sshd]
enabled = true
backend = systemd
port = $SSH_PORT
banaction = ufw
ignoreip = $ignore_ip
maxretry = 3
bantime = 1h
findtime = 10m

[recidive]
enabled = true
backend = auto
logpath = /var/log/fail2ban.log
banaction = ufw
ignoreip = $ignore_ip
maxretry = 3
findtime = 1d
bantime = 1w
EOF
)"
  fail2ban-client -t
  if ! systemctl is-enabled --quiet fail2ban.service; then systemctl enable fail2ban.service; fi
  systemctl restart fail2ban.service
  local attempt
  for ((attempt=0; attempt<20; attempt++)); do
    if fail2ban-client status sshd >/dev/null 2>&1 &&
       fail2ban-client status recidive >/dev/null 2>&1; then
      log "PASS Fail2ban sshd and recidive are active."
      return
    fi
    sleep 0.25
  done
  die "Fail2ban did not activate both jails."
}

setup_updates() {
  write_file /etc/apt/apt.conf.d/99-z-vps-bootstrap-periodic \
    'APT::Periodic::Update-Package-Lists "1";
APT::Periodic::Unattended-Upgrade "1";
Unattended-Upgrade::Automatic-Reboot "false";'
  apt-config dump >/dev/null
  systemctl enable --now apt-daily.timer apt-daily-upgrade.timer
  systemctl is-active --quiet apt-daily-upgrade.timer
  if package_installed needrestart; then
    write_file /etc/needrestart/conf.d/vps-bootstrap.conf "\$nrconf{restart} = 'l';"
  fi
  log "PASS Automatic updates timer active."
}

setup_audit() {
  local home current rules
  home=$(getent passwd "$NEW_USER" | cut -d: -f6)
  [[ $home == /* && $home != *[[:space:]]* ]] || die "Admin home cannot be represented in auditd."
  rules=$(cat <<EOF
-w /etc/passwd -p wa -k identity
-w /etc/group -p wa -k identity
-w /etc/shadow -p wa -k identity
-w /etc/gshadow -p wa -k identity
-w /etc/sudoers -p wa -k scope
-w /etc/sudoers.d/ -p wa -k scope
-w $SSHD -p wa -k sshd_config
-w /etc/ssh/sshd_config.d/ -p wa -k sshd_config
-w $home/.ssh/ -p wa -k admin_ssh_keys
EOF
)
  write_file /etc/audit/rules.d/49-vps-bootstrap.rules "$rules" 640
  systemctl enable --now auditd.service
  current=$(auditctl -l)
  if ! audit_rules_present "$rules" "$current"; then
    if auditctl -s | grep -Fx 'enabled 2' >/dev/null; then
      die "Audit rules are immutable until reboot. Review the installed rules before rebooting."
    fi
    augenrules --load
    current=$(auditctl -l)
  fi
  audit_rules_present "$rules" "$current" || die "One or more managed audit rules were not loaded."
  log "PASS Managed audit rules loaded."
}

audit_rules_present() {
  local expected=$1 live=$2 watch path permissions flags key label
  while read -r watch path permissions flags key label; do
    path=${path%/}
    if ! grep -Fxq -- "$watch $path $permissions $flags $key $label" <<< "$live" &&
       ! grep -Fxq -- "$watch $path/ $permissions $flags $key $label" <<< "$live"; then
      return 1
    fi
  done <<< "$expected"
}

setup_sysctl() {
  write_file /etc/sysctl.d/99-vps-bootstrap.conf \
'net.ipv4.conf.default.rp_filter = 1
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
kernel.randomize_va_space = 2
kernel.kptr_restrict = 2
kernel.dmesg_restrict = 1
kernel.yama.ptrace_scope = 1
fs.suid_dumpable = 0
fs.protected_hardlinks = 1
fs.protected_symlinks = 1
fs.protected_fifos = 2
fs.protected_regular = 2'
  sysctl -p /etc/sysctl.d/99-vps-bootstrap.conf >/dev/null
  log "PASS Managed kernel settings applied."
}

setup_logs_and_limits() {
  write_file /etc/systemd/journald.conf.d/99-vps-bootstrap.conf \
'[Journal]
SystemMaxUse=100M
RuntimeMaxUse=50M
MaxRetentionSec=2week'
  systemctl restart systemd-journald.service
  systemctl is-active --quiet systemd-journald.service

  write_file /etc/logrotate.d/vps-bootstrap \
'/var/log/sudo.log {
    weekly
    rotate 4
    compress
    delaycompress
    missingok
    notifempty
    create 0600 root root
}'
  logrotate -d /etc/logrotate.conf >/dev/null 2>&1

  write_file /etc/security/limits.d/99-vps-bootstrap.conf \
"* soft nofile 65536
* hard nofile 65536
$NEW_USER soft nproc 512
$NEW_USER hard nproc 512"
  log "PASS Journald active, logrotate valid and resource limits installed."
}

setup_services() {
  local service
  for service in avahi-daemon cups cups-browsed bluetooth; do
    if unit_exists "$service.service" && systemctl is-enabled --quiet "$service.service"; then
      if ! systemctl disable --now "$service.service"; then
        warn "Could not disable $service.service."
      fi
    fi
  done
  for service in chrony systemd-timesyncd ntpsec; do
    if systemctl is-active --quiet "$service.service"; then
      log "PASS Time synchronization service active ($service)."
      return
    fi
  done
  if unit_exists systemd-timesyncd.service; then
    systemctl enable --now systemd-timesyncd.service
    systemctl is-active --quiet systemd-timesyncd.service
    log "PASS systemd-timesyncd active."
  else
    warn "No active time synchronization service found."
  fi
}

apply_system_controls() {
  log "Checking automatic updates."
  setup_updates
  log "Checking audit rules."
  setup_audit
  log "Applying kernel settings."
  setup_sysctl
  log "Checking logs and resource limits."
  setup_logs_and_limits
  log "Checking optional services and time synchronization."
  setup_services
}
