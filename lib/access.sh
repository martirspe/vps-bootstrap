#!/usr/bin/env bash

STATE_DIR=/var/lib/vps-bootstrap
SSHD=/etc/ssh/sshd_config
SSHD_DROPIN=/etc/ssh/sshd_config.d/00-vps-bootstrap.conf
OLD_DROPIN=/etc/ssh/sshd_config.d/99-vps-bootstrap.conf
STAGED_PORTS=/etc/ssh/sshd_config.d/00-vps-bootstrap-ports.conf
SSH_BANNER=/etc/ssh/vps-bootstrap.banner
FAIL2BAN_JAIL=/etc/fail2ban/jail.d/99-vps-bootstrap.local
SSH_SERVICE=ssh.service
FIREWALL_COMMENT='vps-bootstrap managed'
TRANSACTION=''
PHASE=''
ACCESS_FILES=()
OLD_PORTS=()

write_file() {
  local path=$1 content=$2 mode=${3:-644} tmp
  if [[ -f $path && ! -L $path ]] &&
     [[ $(stat -c '%a:%u:%g' -- "$path") == "${mode#0}:0:0" ]] &&
     cmp -s -- "$path" <(printf '%s\n' "$content"); then
    return
  fi
  install -d -- "$(dirname -- "$path")"
  tmp=$(mktemp -- "${path}.XXXXXX")
  if ! printf '%s\n' "$content" > "$tmp" ||
     ! chmod "$mode" "$tmp" || ! mv -fT -- "$tmp" "$path"; then
    rm -f -- "$tmp"
    return 1
  fi
}

unit_exists() { [[ $(systemctl show -p LoadState --value "$1") == loaded ]]; }

init_state() {
  [[ ! -L $STATE_DIR ]] || die "State directory must be a real directory: $STATE_DIR"
  install -d -m 0700 -- "$STATE_DIR" "$STATE_DIR/backups"
  [[ $(stat -c '%u:%a' -- "$STATE_DIR") == 0:700 ]] ||
    die "State directory must be owned by root with mode 0700."
  exec {LOCK_FD}>"$STATE_DIR/lock"
  flock -n "$LOCK_FD" || die "Another bootstrap is running."
  ACCESS_FILES=("$SSHD" "$SSHD_DROPIN" "$OLD_DROPIN" "$STAGED_PORTS" "$SSH_BANNER" "$FAIL2BAN_JAIL"
    "$STATE_DIR/access")
}

snapshot_path() {
  local id
  IFS= read -r id < "$1" || return 1
  [[ $id =~ ^access\.[A-Za-z0-9]+$ && -d $STATE_DIR/backups/$id ]] || return 1
  printf '%s\n' "$STATE_DIR/backups/$id"
}

begin_transaction() {
  local dir path unit enabled active
  dir=$(mktemp -d "$STATE_DIR/backups/access.XXXXXXXX")
  for path in "${ACCESS_FILES[@]}"; do
    if [[ -e $path || -L $path ]]; then
      install -d -- "$dir/files$(dirname -- "$path")"
      cp -a -- "$path" "$dir/files$path"
    fi
  done
  : > "$dir/units"
  for unit in "$SSH_SERVICE" ssh.socket fail2ban.service; do
    unit_exists "$unit" || continue
    enabled=$(systemctl is-enabled "$unit" 2>/dev/null) || :
    active=$(systemctl is-active "$unit" 2>/dev/null) || :
    printf '%s %s %s\n' "$unit" "$enabled" "$active" >> "$dir/units"
  done
  ufw status > "$dir/ufw"
  managed_firewall_ports > "$dir/ufw-ports"
  cp -a -- /etc/default/ufw "$dir/ufw-defaults"
  if [[ -f $STATE_DIR/last ]]; then cp -- "$STATE_DIR/last" "$dir/previous"; fi
  write_file "$STATE_DIR/inflight" "${dir##*/}" 600
  TRANSACTION=$dir
  sync -f "$STATE_DIR"
  dbg "Access snapshot saved at $dir"
}

restore_snapshot() {
  local dir=$1 path unit enabled active current rc=0
  for path in "${ACCESS_FILES[@]}"; do
    if [[ -e $dir/files$path || -L $dir/files$path ]]; then
      cp -a --remove-destination -- "$dir/files$path" "$path" || rc=1
    else
      rm -f -- "$path" || rc=1
    fi
  done
  # Stop both activation paths before restoring the original listener.
  if unit_exists ssh.socket; then systemctl stop ssh.socket || rc=1; fi
  systemctl stop "$SSH_SERVICE" || rc=1
  while read -r unit enabled active; do
    current=$(systemctl is-enabled "$unit" 2>/dev/null) || :
    [[ $enabled != "$current" ]] || continue
    case $enabled in
      enabled) systemctl enable "$unit" >/dev/null || rc=1 ;;
      enabled-runtime) systemctl disable "$unit" >/dev/null && systemctl enable --runtime "$unit" >/dev/null || rc=1 ;;
      disabled) systemctl disable "$unit" >/dev/null || rc=1 ;;
    esac
  done < "$dir/units"
  systemctl daemon-reload || rc=1
  while read -r unit enabled active; do
    [[ $unit != fail2ban.service ]] || continue
    if [[ $active == active ]]; then systemctl start "$unit" || rc=1; fi
  # Start the listener socket before its service, if both were active.
  done < <(awk '$1=="ssh.socket"{print} $1!="ssh.socket"{rest=rest $0 "\n"} END{printf "%s",rest}' "$dir/units")
  restore_firewall "$dir" || rc=1
  while read -r unit enabled active; do
    [[ $unit == fail2ban.service ]] || continue
    if [[ $active == active ]]; then
      systemctl restart "$unit" || rc=1
    else
      systemctl stop "$unit" || rc=1
    fi
  done < "$dir/units"
  return "$rc"
}

on_exit() {
  local rc=$?
  trap - EXIT
  if [[ -n $TRANSACTION && -f $STATE_DIR/inflight ]]; then
    warn "Access operation interrupted. Restoring $TRANSACTION."
    if restore_snapshot "$TRANSACTION"; then
      rm -f -- "$STATE_DIR/inflight"
      warn "Previous access configuration restored."
    else
      warn "Recovery incomplete. Keep this session open and retry --rollback-ssh from the provider console."
    fi
    (( rc != 0 )) || rc=1
  fi
  if (( rc != 0 )); then warn "Bootstrap stopped (exit $rc)."; fi
  exit "$rc"
}

recover_interrupted() {
  [[ -f $STATE_DIR/inflight ]] || return 0
  local dir
  dir=$(snapshot_path "$STATE_DIR/inflight") || die "Invalid interrupted access snapshot."
  warn "Restoring an interrupted access operation."
  restore_snapshot "$dir" || die "Recovery incomplete. Inspect $dir from the provider console."
  rm -f -- "$STATE_DIR/inflight"
  if [[ $ACTION == rollback ]]; then
    log "Interrupted operation rolled back."
    exit 0
  fi
}

commit_transaction() {
  sync -f /etc/ssh /etc/ufw /etc/fail2ban "$STATE_DIR"
  mv -fT -- "$STATE_DIR/inflight" "$STATE_DIR/last"
  TRANSACTION=''
  sync -f "$STATE_DIR"
  rotate_snapshots
}

rotate_snapshots() {
  local path count=0
  while IFS= read -r path; do
    count=$((count + 1))
    if (( count > 10 )); then
      rm -rf -- "$STATE_DIR/backups/$path" || warn "Unable to rotate snapshot $path"
    fi
  done < <(find "$STATE_DIR/backups" -mindepth 1 -maxdepth 1 -type d -name 'access.*' -printf '%T@ %f\n' |
    sort -nr | cut -d ' ' -f2)
}

restore_last() {
  local dir
  [[ -f $STATE_DIR/last ]] || die "No access snapshot is available."
  dir=$(snapshot_path "$STATE_DIR/last") || die "Invalid access snapshot pointer."
  restore_snapshot "$dir" || die "Recovery incomplete. Inspect $dir from the provider console."
  if [[ -f $dir/previous ]] && snapshot_path "$dir/previous" >/dev/null; then
    write_file "$STATE_DIR/last" "$(< "$dir/previous")" 600
  else
    rm -f -- "$STATE_DIR/last"
  fi
  log "Previous SSH, firewall and Fail2ban state restored."
}

read_access_state() {
  local file=$STATE_DIR/access
  [[ -f $file ]] || return 1
  {
    IFS= read -r PHASE &&
    IFS= read -r SAVED_USER &&
    IFS= read -r SAVED_PORT &&
    IFS= read -r SAVED_FORWARDING &&
    IFS= read -r SAVED_WEB &&
    IFS= read -r SAVED_ADMIN_IP &&
    read -r SAVED_BOOT SAVED_TICK &&
    read -r -a OLD_PORTS
  } < "$file" || die "Invalid access state at $file."
  [[ $PHASE == pending || $PHASE == complete ]] || die "Invalid access phase."
  validate_username "$SAVED_USER"
  valid_port "$SAVED_PORT" || die "Invalid saved SSH port."
  [[ $SAVED_BOOT =~ ^[0-9a-f-]+$ && $SAVED_TICK =~ ^[0-9]+$ ]] || die "Invalid saved SSH session timestamp."
}

save_access_state() {
  local ports="${OLD_PORTS[*]}" boot tick
  boot=$(< /proc/sys/kernel/random/boot_id)
  tick=$(awk -v hz="$(getconf CLK_TCK)" '{printf "%.0f", $1 * hz}' /proc/uptime)
  write_file "$STATE_DIR/access" "$(printf '%s\n' "$1" "$NEW_USER" "$SSH_PORT" \
    "$ALLOW_SSH_FORWARDING" "$WEB_PORTS" "$ADMIN_IP" "$boot $tick" "$ports")" 600
  PHASE=$1
}

effective_ssh() {
  install -d -m 0755 /run/sshd
  sshd -T "$@"
}

ssh_ports() {
  local config
  config=$(effective_ssh) || return 1
  awk '$1=="port" && !seen[$2]++ {print $2}' <<< "$config"
}

ensure_global_include() {
  local config includes
  [[ -f $SSHD && ! -L $SSHD ]] || die "The main OpenSSH config must be a regular file."
  config=$(< "$SSHD")
  includes=$(awk -v policy="$SSHD_DROPIN" -v stage="$STAGED_PORTS" '
    tolower($1)=="match" {exit}
    tolower($1)=="include" {
      for (i=2; i<=NF; i++) {
        if ($i=="/etc/ssh/sshd_config.d/*.conf") wildcard=1
        if ($i==policy) policy_included=1
        if ($i==stage) stage_included=1
      }
    }
    END {
      if (!wildcard && !stage_included) print "Include " stage
      if (!wildcard && !policy_included) print "Include " policy
    }
  ' <<< "$config")
  [[ -n $includes ]] || return 0
  write_file "$SSHD" "$includes"$'\n'"$config" "$(stat -c '%a' -- "$SSHD")"
}

apply_ssh_listener() {
  sshd -t || die "OpenSSH rejected the configuration."
  if systemctl is-active --quiet ssh.socket; then
    if [[ -x /usr/lib/systemd/system-generators/sshd-socket-generator ]]; then
      systemctl stop "$SSH_SERVICE"
      systemctl daemon-reload
      systemctl restart ssh.socket
      return
    fi
    # Older socket units may have a fixed ListenStream.
    systemctl stop ssh.socket
    systemctl disable ssh.socket
  elif unit_exists ssh.socket && systemctl is-enabled --quiet ssh.socket; then
    systemctl disable ssh.socket
  fi
  if ! systemctl is-enabled --quiet "$SSH_SERVICE"; then systemctl enable "$SSH_SERVICE"; fi
  systemctl restart "$SSH_SERVICE"
  systemctl is-active --quiet "$SSH_SERVICE"
}

verify_listener() {
  local port=$1 sockets attempt socket streams
  for ((attempt=0; attempt<20; attempt++)); do
    sockets=$(ss -H -ltnp "sport = :$port") || return 1
    if [[ -n $sockets ]]; then
      while IFS= read -r socket; do
        if [[ $socket == *'"sshd"'* ]]; then continue; fi
        if [[ $socket == *'"systemd"'* ]] && systemctl is-active --quiet ssh.socket; then
          streams=$(systemctl show ssh.socket -p Listen --value) || return 1
          if [[ $streams =~ :$port[[:space:]] ]]; then continue; fi
        fi
        die "Port $port is also occupied by a process other than OpenSSH."
      done <<< "$sockets"
      return 0
    fi
    sleep 0.25
  done
  die "OpenSSH did not listen on port $port."
}

firewall_rule_exists() {
  local port=$1 owned_only=$2 rules
  rules=$(ufw show added) || die "Could not inspect UFW rules."
  if [[ $owned_only == true ]]; then
    grep -Fxq "ufw allow $port/tcp comment '$FIREWALL_COMMENT'" <<< "$rules" ||
      grep -Fxq "ufw allow $port/tcp comment \"$FIREWALL_COMMENT\"" <<< "$rules"
  else
    grep -Eq "^ufw allow $port/tcp([[:blank:]]+comment[[:blank:]].*)?$" <<< "$rules"
  fi
}

managed_firewall_ports() {
  local rules
  rules=$(ufw show added) || return 1
  awk -v mark="$FIREWALL_COMMENT" '
    $1=="ufw" && $2=="allow" && $3 ~ /^[0-9]+\/tcp$/ && $4=="comment" {
      comment=$0
      sub(/^ufw allow [0-9]+\/tcp comment /,"",comment)
      if (substr(comment,2,length(comment)-2)==mark) {
        split($3, parts, "/")
        if (!seen[parts[1]]++) print parts[1]
      }
    }
  ' <<< "$rules"
}

firewall_default() {
  local value
  value=$(sed -n "s/^DEFAULT_${2}_POLICY=\"\([A-Z]*\)\"$/\1/p" "$1")
  case $value in
    ACCEPT) printf 'allow\n' ;;
    DROP) printf 'deny\n' ;;
    REJECT) printf 'reject\n' ;;
    *) return 1 ;;
  esac
}

restore_firewall() {
  local dir=$1 port live kind direction previous current status rc=0
  status=$(ufw status) || return 1
  if ! grep -Fxq 'Status: active' "$dir/ufw" && grep -Fxq 'Status: active' <<< "$status"; then
    ufw --force disable || rc=1
  fi
  live=$(managed_firewall_ports) || return 1
  while IFS= read -r port; do
    if [[ -n $port ]] && ! grep -Fxq "$port" <<< "$live"; then allow_managed_port "$port" || rc=1; fi
  done < "$dir/ufw-ports"
  while IFS= read -r port; do
    if [[ -n $port ]] && ! grep -Fxq "$port" "$dir/ufw-ports"; then delete_managed_port "$port" || rc=1; fi
  done <<< "$live"
  for kind in INPUT OUTPUT; do
    if [[ $kind == INPUT ]]; then direction=incoming; else direction=outgoing; fi
    previous=$(firewall_default "$dir/ufw-defaults" "$kind") || return 1
    current=$(firewall_default /etc/default/ufw "$kind") || return 1
    if [[ $previous != "$current" ]]; then ufw default "$previous" "$direction" || rc=1; fi
  done
  if grep -Fxq 'Status: active' "$dir/ufw" && ! grep -Fxq 'Status: active' <<< "$status"; then
    ufw --force enable || rc=1
  fi
  return "$rc"
}

allow_managed_port() {
  local port=$1
  if ! firewall_rule_exists "$port" false; then
    ufw allow "$port/tcp" comment "$FIREWALL_COMMENT" || return 1
    firewall_rule_exists "$port" true || { warn "Could not identify the managed UFW rule for $port/tcp."; return 1; }
  fi
}

delete_managed_port() {
  local port=$1
  if firewall_rule_exists "$port" true; then
    ufw --force delete allow "$port/tcp" || return 1
    if firewall_rule_exists "$port" true; then warn "Could not remove managed UFW rule for $port/tcp."; return 1; fi
  fi
}

prepare_access() {
  local ports port staged_ports contents
  if read_access_state; then
    if [[ $PHASE == pending ]]; then
      [[ $NEW_USER == "$SAVED_USER" && $SSH_PORT == "$SAVED_PORT" &&
         $ALLOW_SSH_FORWARDING == "$SAVED_FORWARDING" && $WEB_PORTS == "$SAVED_WEB" &&
         $ADMIN_IP == "$SAVED_ADMIN_IP" ]] ||
        die "A different access change is pending. Confirm it or roll it back first."
      setup_admin
      for port in "${OLD_PORTS[@]}" "$SSH_PORT"; do verify_listener "$port"; done
      return
    fi
    if [[ $NEW_USER == "$SAVED_USER" && $SSH_PORT == "$SAVED_PORT" &&
          $ALLOW_SSH_FORWARDING == "$SAVED_FORWARDING" && $WEB_PORTS == "$SAVED_WEB" &&
          $ADMIN_IP == "$SAVED_ADMIN_IP" ]]; then
      setup_admin
      verify_access_policy
      verify_listener "$SSH_PORT"
      return
    fi
  fi

  setup_admin
  ports=$(ssh_ports) || die "Cannot determine active OpenSSH configuration."
  [[ -n $ports ]] || die "No existing SSH port was detected."
  mapfile -t OLD_PORTS <<< "$ports"
  begin_transaction
  if ! grep -Fxq -- "$SSH_PORT" <<< "$ports"; then
    ensure_global_include
    contents="Port $SSH_PORT"
    write_file "$STAGED_PORTS" "$contents"
    staged_ports=$(ssh_ports) || die "Cannot inspect staged OpenSSH configuration."
    for port in "${OLD_PORTS[@]}"; do
      if ! grep -Fxq -- "$port" <<< "$staged_ports"; then
        # Adding an explicit Port can suppress the implicit default port.
        contents+=$'\n'"Port $port"
      fi
    done
    write_file "$STAGED_PORTS" "$contents"
  fi
  if [[ $KEEP_PORT_22 == true ]] && ! grep -Fxq 22 <<< "$ports" && [[ $SSH_PORT != 22 ]]; then
    warn "Port 22 was not an existing SSH port, so preparation leaves it closed."
  fi
  allow_managed_port "$SSH_PORT"
  if [[ -f $STAGED_PORTS ]]; then apply_ssh_listener; fi
  for port in "${OLD_PORTS[@]}" "$SSH_PORT"; do verify_listener "$port"; done
  save_access_state pending
  commit_transaction
}

print_pending() {
  log "Access prepared. Current SSH ports are retained."
  log "Open a second terminal and sign in with your key (PreferredAuthentications=publickey) as $NEW_USER on port $SSH_PORT, then run:"
  log "  sudo whoami"
  log '  sudo --preserve-env=SSH_CONNECTION ./bootstrap.sh --finalize-ssh-port'
}

session_started_after_prepare() {
  local sockets=$1 process=$PPID boot stats ancestor start
  local fields
  boot=$(< /proc/sys/kernel/random/boot_id)
  while [[ $process =~ ^[0-9]+$ ]] && (( process > 1 )); do
    stats=$(< "/proc/$process/stat") || return 1
    read -r -a fields <<< "${stats##*) }"
    ancestor=${fields[1]}
    start=${fields[19]}
    if [[ $sockets == *"pid=$process,"* && $stats =~ ^[0-9]+\ \(sshd(-session|-auth)?\)\  ]]; then
      if [[ $PHASE == complete || $boot != "$SAVED_BOOT" ]] || (( start > SAVED_TICK )); then
        return 0
      fi
      return 1
    fi
    process=$ancestor
  done
  return 1
}

confirm_session() {
  local address client_port local_address local_port extra
  read -r address client_port local_address local_port extra <<< "${SSH_CONNECTION:-}"
  [[ ${SUDO_USER:-} == "$NEW_USER" && $address =~ ^[[:xdigit:].:]+$ &&
      $local_address =~ ^[[:xdigit:].:]+$ &&
      $local_port == "$SSH_PORT" && -z $extra ]] && valid_port "$client_port" ||
    die "Run sudo --preserve-env=SSH_CONNECTION ./bootstrap.sh --finalize-ssh-port from a new SSH session as $NEW_USER on port $SSH_PORT."
  local account uid
  account=$(id -u -- "$NEW_USER")
  uid=${SUDO_UID:-}
  [[ $uid == "$account" && $uid != 0 ]] || die "Confirmation must come from the prepared admin."
  local connections
  local filter="( src $local_address and sport = :$local_port and dst $address and dport = :$client_port )"
  connections=$(ss -H -tnp state established "$filter") || die "Could not inspect the active SSH connection."
  session_started_after_prepare "$connections" ||
    die "Open a fresh SSH connection after preparation, without connection multiplexing."
  verify_listener "$SSH_PORT"
}

remove_main_legacy_ports() {
  local config
  config=$(awk '
    tolower($1)=="match" {in_match=1}
    !in_match && tolower($1)=="port" {next}
    {print}
  ' "$SSHD")
  write_file "$SSHD" "$config" "$(stat -c '%a' -- "$SSHD")"
}

write_ssh_policy() {
  local forwarding=no
  if [[ $ALLOW_SSH_FORWARDING == true ]]; then forwarding=yes; fi
  write_file "$SSH_BANNER" 'Authorized access only.'
  write_file "$SSHD_DROPIN" "$(cat <<EOF
# Managed by vps-bootstrap.
Port $SSH_PORT
PermitRootLogin no
PubkeyAuthentication yes
PasswordAuthentication no
KbdInteractiveAuthentication no
PermitEmptyPasswords no
AuthenticationMethods publickey
AllowUsers $NEW_USER
MaxAuthTries 3
MaxSessions 3
LoginGraceTime 30
X11Forwarding no
AllowTcpForwarding $forwarding
AllowAgentForwarding $forwarding
AllowStreamLocalForwarding $forwarding
PermitTunnel no
GatewayPorts no
LogLevel VERBOSE
Banner $SSH_BANNER
EOF
)"
}

verify_access_policy() {
  local config root_config ports source_ip remote_port local_ip local_port
  read -r source_ip remote_port local_ip local_port <<< "${SSH_CONNECTION:-}"
  : "${remote_port:-}" "${local_port:-}"
  source_ip=${source_ip:-127.0.0.1}
  local_ip=${local_ip:-127.0.0.1}
  config=$(effective_ssh -C "user=$NEW_USER,host=$source_ip,addr=$source_ip,laddr=$local_ip,lport=$SSH_PORT") ||
    die "OpenSSH rejected the admin configuration."
  root_config=$(effective_ssh -C "user=root,host=$source_ip,addr=$source_ip,laddr=$local_ip,lport=$SSH_PORT") ||
    die "OpenSSH rejected the root configuration."
  local setting forwarding=no allow_users
  if [[ $ALLOW_SSH_FORWARDING == true ]]; then forwarding=yes; fi
  for setting in 'passwordauthentication no' 'kbdinteractiveauthentication no' \
      'pubkeyauthentication yes' 'authenticationmethods publickey' \
      "allowtcpforwarding $forwarding" "allowagentforwarding $forwarding" \
      "allowstreamlocalforwarding $forwarding"; do
    grep -Fxq -- "$setting" <<< "$config" || die "Effective SSH policy differs from: $setting"
  done
  allow_users=$(awk '$1=="allowusers" {for (i=2;i<=NF;i++) if (!seen[$i]++) print $i}' <<< "$config")
  [[ $allow_users == "$NEW_USER" ]] || die "Other AllowUsers entries conflict with the requested administrator."
  grep -Fxq 'permitrootlogin no' <<< "$root_config" || die "Effective SSH policy allows root access."
  ports=$(ssh_ports) || die "Could not determine configuration ports."
  [[ $ports == "$SSH_PORT" ]] || die "Conflicting SSH ports remain in another configuration file: $ports"
}

finalize_access() {
  read_access_state || die "No access change prepared. Run the bootstrap first."
  NEW_USER=$SAVED_USER SSH_PORT=$SAVED_PORT ALLOW_SSH_FORWARDING=$SAVED_FORWARDING
  WEB_PORTS=$SAVED_WEB ADMIN_IP=$SAVED_ADMIN_IP
  confirm_session
  if [[ $PHASE == complete ]]; then
    verify_access_policy
    return
  fi
  begin_transaction
  ensure_global_include
  remove_main_legacy_ports
  rm -f -- "$STAGED_PORTS"
  if [[ -f $OLD_DROPIN ]] && grep -Fq '# Managed by vps-bootstrap v' "$OLD_DROPIN"; then
    rm -f -- "$OLD_DROPIN"
  fi
  write_ssh_policy
  verify_access_policy
  apply_ssh_listener
  verify_listener "$SSH_PORT"
  setup_firewall
  setup_fail2ban
  save_access_state complete
  commit_transaction
}

setup_firewall() {
  local port status
  allow_managed_port "$SSH_PORT"
  if [[ $WEB_PORTS == true ]]; then
    allow_managed_port 80
    allow_managed_port 443
  fi
  for port in "${OLD_PORTS[@]}" 80 443; do
    [[ $port == "$SSH_PORT" ]] && continue
    if [[ $WEB_PORTS == true && ( $port == 80 || $port == 443 ) ]]; then continue; fi
    delete_managed_port "$port"
    if firewall_rule_exists "$port" false; then warn "Keeping existing UFW allow for $port/tcp."; fi
  done
  ufw default deny incoming
  ufw default allow outgoing
  ufw --force enable
  status=$(ufw status verbose)
  grep -Fxq 'Status: active' <<< "$status" || die "UFW did not activate."
  grep -Eq '^Default: deny \(incoming\), allow \(outgoing\)' <<< "$status" ||
    die "UFW default policy differs from the requested policy."
}
