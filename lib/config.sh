#!/usr/bin/env bash

log() { printf '[INFO] %s\n' "$*" >&2; }
warn() { printf '[WARN] %s\n' "$*" >&2; }
die() { printf '[ERROR] %s\n' "$*" >&2; exit 1; }
dbg() { if [[ $VERBOSE == true ]]; then log "$*"; fi; }

usage() {
  cat <<'EOF'
VPS Bootstrap

Usage: bootstrap.sh [OPTIONS]
  --env-file FILE        Read configuration as literal KEY=VALUE data
  --dry-run              Print a plan without applying changes
  --web-ports            Allow HTTP/HTTPS after confirmation
  --no-web-ports         Remove HTTP/HTTPS rules managed by this script
  --keep-port-22         Keep port 22 during preparation (all active SSH ports are preserved)
  --finalize-ssh-port    Confirm access from a new SSH session as the prepared admin
  --rollback-ssh         Restore the most recent access transaction from a root console
  --allow-ssh-forwarding Enable TCP and agent forwarding
  --set-sudo-password    Set the admin's sudo password interactively
  --skip-sudo-password   Keep the current sudo password configuration
  --verbose              Show operational details
  -h, --help             Show help

Configuration keys: NEW_USER, PUB_KEY, SSH_PORT, ADMIN_IP, WEB_PORTS,
ALLOW_SSH_FORWARDING, SET_SUDO_PASSWORD, SKIP_SUDO_PASSWORD.
Precedence: CLI > environment > file > defaults.
EOF
}

parse_cli() {
  ACTION=prepare DRY_RUN=false VERBOSE=false ENV_FILE='' KEEP_PORT_22=false
  declare -gA FILE_CONFIG=() CLI_CONFIG=()
  while (( $# )); do
    case $1 in
      --env-file)
        (( $# >= 2 )) && [[ -n $2 && $2 != -* ]] || die "--env-file requires a file path."
        ENV_FILE=$2
        shift
        ;;
      --dry-run) DRY_RUN=true ;;
      --web-ports) CLI_CONFIG[WEB_PORTS]=true ;;
      --no-web-ports) CLI_CONFIG[WEB_PORTS]=false ;;
      --keep-port-22) KEEP_PORT_22=true ;;
      --allow-ssh-forwarding) CLI_CONFIG[ALLOW_SSH_FORWARDING]=true ;;
      --set-sudo-password) CLI_CONFIG[SET_SUDO_PASSWORD]=true ;;
      --skip-sudo-password) CLI_CONFIG[SKIP_SUDO_PASSWORD]=true ;;
      --finalize-ssh-port|--rollback-ssh)
        [[ $ACTION == prepare ]] || die "Choose one access operation."
        if [[ $1 == --finalize-ssh-port ]]; then ACTION=finalize; else ACTION=rollback; fi
        ;;
      --verbose) VERBOSE=true ;;
      -h|--help) usage; exit 0 ;;
      *) die "Unknown option: $1" ;;
    esac
    shift
  done
}

valid_config_key() {
  case $1 in
    NEW_USER|PUB_KEY|SSH_PORT|ADMIN_IP|WEB_PORTS|ALLOW_SSH_FORWARDING|SET_SUDO_PASSWORD|SKIP_SUDO_PASSWORD)
      return 0 ;;
    *) return 1 ;;
  esac
}

read_config_file() {
  local line key value number=0
  local pattern='^[[:blank:]]*([A-Z_]+)[[:blank:]]*=[[:blank:]]*(.*)$'
  [[ -f $ENV_FILE && -r $ENV_FILE ]] || die "Cannot read config file: $ENV_FILE"
  while IFS= read -r line || [[ -n $line ]]; do
    number=$((number + 1))
    line=${line%$'\r'}
    [[ $line =~ ^[[:blank:]]*(#|$) ]] && continue
    [[ $line =~ $pattern ]] || die "Invalid assignment at $ENV_FILE:$number."
    key=${BASH_REMATCH[1]} value=${BASH_REMATCH[2]}
    valid_config_key "$key" || die "Unknown key at $ENV_FILE:$number: $key"
    [[ ! -v 'FILE_CONFIG[$key]' ]] || die "Duplicate key at $ENV_FILE:$number: $key"
    value=${value%"${value##*[!$' \t']}"}
    case $value in
      \"*\") value=${value:1:${#value}-2} ;;
      \'*\') value=${value:1:${#value}-2} ;;
      \"*|\'*) die "Unclosed quote at $ENV_FILE:$number." ;;
    esac
    FILE_CONFIG[$key]=$value
  done < "$ENV_FILE"
}

load_config() {
  local key default
  if [[ -n $ENV_FILE ]]; then read_config_file; fi
  for key in NEW_USER PUB_KEY SSH_PORT ADMIN_IP WEB_PORTS ALLOW_SSH_FORWARDING SET_SUDO_PASSWORD SKIP_SUDO_PASSWORD; do
    default=''
    case $key in
      WEB_PORTS|ALLOW_SSH_FORWARDING|SET_SUDO_PASSWORD|SKIP_SUDO_PASSWORD) default=false ;;
    esac
    printf -v "$key" '%s' "${CLI_CONFIG[$key]-${!key-${FILE_CONFIG[$key]-$default}}}"
  done

  for key in WEB_PORTS ALLOW_SSH_FORWARDING SET_SUDO_PASSWORD SKIP_SUDO_PASSWORD; do
    local value=${!key}
    case ${value,,} in
      true|yes|1) printf -v "$key" true ;;
      false|no|0) printf -v "$key" false ;;
      *) die "$key expects true or false." ;;
    esac
  done
  [[ $SET_SUDO_PASSWORD:$SKIP_SUDO_PASSWORD != true:true ]] ||
    die "Choose either --set-sudo-password or --skip-sudo-password."
}

validate_username() {
  [[ $1 =~ ^[a-z_][a-z0-9_-]{0,31}$ && $1 != root ]] ||
    die "Specify a valid non-root admin username."
}

valid_port() {
  [[ $1 =~ ^[0-9]{1,5}$ ]] && (( 10#$1 >= 1 && 10#$1 <= 65535 ))
}

validate_input_fields() {
  if [[ -n $NEW_USER ]]; then validate_username "$NEW_USER"; fi
  if [[ -n $SSH_PORT ]]; then
    valid_port "$SSH_PORT" || die "SSH_PORT expects a port from 1 to 65535."
    SSH_PORT=$((10#$SSH_PORT))
  fi
  if [[ -n $ADMIN_IP ]]; then
    # Reject configuration syntax here. Fail2ban validates the final address separately.
    [[ $ADMIN_IP =~ ^[[:xdigit:].:]+(/[0-9]{1,3})?$ &&
       ( $ADMIN_IP == *.* || $ADMIN_IP == *:* ) ]] ||
      die "ADMIN_IP expects a single IPv4/IPv6 address or CIDR."
  fi
  [[ $PUB_KEY != *$'\n'* && $PUB_KEY != *$'\r'* ]] || die "PUB_KEY must be a single line."
}

collect_inputs() {
  if [[ -t 0 ]]; then
    if [[ -z $NEW_USER ]]; then read -r -p 'Admin username: ' NEW_USER || die "NEW_USER is required."; fi
    if [[ -z $PUB_KEY ]]; then read -r -p 'SSH public key: ' PUB_KEY || die "PUB_KEY is required."; fi
    if [[ -z $SSH_PORT ]]; then read -r -p 'SSH port [22]: ' SSH_PORT || die "Input closed."; fi
  fi
  [[ -n $NEW_USER && -n $PUB_KEY ]] || die "NEW_USER and PUB_KEY are required."
  SSH_PORT=${SSH_PORT:-22}
  validate_input_fields
}

validate_pubkey() {
  local line='^(ssh-|ecdsa-|sk-)[^[:space:]]+[[:blank:]]+[A-Za-z0-9+/=]+([[:blank:]].*)?$'
  [[ $PUB_KEY =~ $line ]] && ssh-keygen -l -f /dev/stdin <<< "$PUB_KEY" >/dev/null ||
    die "PUB_KEY must be a valid OpenSSH public key without authorized_keys options."
}

print_plan() {
  validate_input_fields
  log "DRY RUN — access operation: $ACTION"
  case $ACTION in
    prepare)
      log "Validate OS, inputs and admin access for ${NEW_USER:-<admin>}."
      log "Prepare account and public key, then open target SSH port ${SSH_PORT:-22} while keeping current access."
      log "Leave SSH lock-down and firewall policy pending until confirmed from the target port."
      ;;
    finalize)
      log "Check the saved migration and the admin's SSH session, then snapshot SSH, UFW and Fail2ban."
      log "Apply access policy, verify the target port and reconcile system controls."
      ;;
    rollback) log "Restore the files and services recorded in the most recent access snapshot." ;;
  esac
}

validate_host() {
  [[ -r /etc/os-release && -d /run/systemd/system ]] ||
    die "A Debian or Ubuntu host with systemd is required."
  local os
  os=$(sed -n 's/^ID=//p' /etc/os-release)
  case $os in
    ubuntu|debian|\"ubuntu\"|\"debian\") ;;
    *) die "Only Debian and Ubuntu are supported." ;;
  esac
}
