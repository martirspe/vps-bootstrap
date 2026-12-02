#!/usr/bin/env bash
set -Eeuo pipefail
cd -- "$(dirname -- "$0")/.."
# shellcheck source=bootstrap.sh
source ./bootstrap.sh

tmp=$(mktemp -d)
trap 'rm -rf -- "$tmp"' EXIT
fail() { printf 'FAIL: %s\n' "$*" >&2; exit 1; }

if bash bootstrap.sh --env-file 2> "$tmp/error"; then fail 'missing argument accepted'; fi
grep -Fq -- '--env-file requires a file path' "$tmp/error"
if SSH_PORT=65536 bash bootstrap.sh --dry-run 2> "$tmp/error"; then fail 'invalid port accepted'; fi
grep -Fq 'SSH_PORT expects' "$tmp/error"

cat > "$tmp/bootstrap.env" <<EOF
# Literal data, including metacharacters
NEW_USER=deploy
SSH_PORT=00222
WEB_PORTS=yes
PUB_KEY="\$(touch $tmp/executed)"
EOF
(
  unset NEW_USER SSH_PORT WEB_PORTS PUB_KEY
  parse_cli --env-file "$tmp/bootstrap.env" --no-web-ports
  load_config
  validate_input_fields
  [[ $NEW_USER:$SSH_PORT:$WEB_PORTS == deploy:222:false ]] || fail 'option precedence'
  [[ $PUB_KEY == "\$(touch $tmp/executed)" ]] || fail 'literal file content'
)
[[ ! -e $tmp/executed ]] || fail 'configuration executed shell'
SSH_PORT=2222 bash bootstrap.sh --env-file "$tmp/bootstrap.env" --dry-run 2> "$tmp/plan"
grep -Fq 'port 2222' "$tmp/plan"
[[ ! -e $tmp/executed ]] || fail 'dry run executed shell'
printf '%s\n' 'NEW_USER=deploy' 'NEW_USER=other' > "$tmp/duplicate"
if bash bootstrap.sh --env-file "$tmp/duplicate" --dry-run; then fail 'duplicate config key accepted'; fi

mkdir "$tmp/bin"
for command in apt-get adduser runuser systemctl ufw chmod passwd; do
  printf '#!/usr/bin/env bash\nprintf "called\\n" >> "%s"\nexit 1\n' "$tmp/mutation" > "$tmp/bin/$command"
done
chmod +x "$tmp/bin/"*
PATH="$tmp/bin:$PATH" NEW_USER=newadmin SSH_PORT=22 bash bootstrap.sh --dry-run 2> "$tmp/plan"
grep -Fq 'newadmin' "$tmp/plan"
[[ ! -e $tmp/mutation ]] || fail 'dry run invoked a mutating command'

(
  NEW_USER=deploy SSH_PORT=2222 ALLOW_SSH_FORWARDING=false
  effective_ssh() { return 32; }
  if (verify_access_policy); then fail 'failed sshd validation reported success'; fi
)

(
  ss() {
    printf '%s\n' 'LISTEN 0 128 [::]:2222 [::]:* users:(("sshd",pid=123,fd=4))' \
      'LISTEN 0 128 0.0.0.0:2222 0.0.0.0:* users:(("python3",pid=124,fd=4))'
  }
  if (verify_listener 2222); then fail 'partial SSH binding reported success'; fi
)

(
  SSH_PORT=2222 NEW_USER=deploy
  SSH_CONNECTION='192.0.2.10 50022 192.0.2.20 22'
  SUDO_USER=deploy SUDO_UID=1000
  if (confirm_session); then fail 'finalize accepted the old port'; fi
  SSH_CONNECTION='192.0.2.10 50022 192.0.2.20 2222'
  id() { printf '1000\n'; }
  ss() {
    [[ $# == 5 && $5 == '( src 192.0.2.20 and sport = :2222 and dst 192.0.2.10 and dport = :50022 )' ]] || return 1
    printf 'open SSH session\n'
  }
  session_started_after_prepare() { [[ $1 == 'open SSH session' ]]; }
  verify_listener() { [[ $1 == 2222 ]]; }
  confirm_session
)

(
  STAGED_PORTS=$tmp/staged STAGED_PORTS_LOG=$tmp/ports
  NEW_USER=deploy SSH_PORT=2222 ALLOW_SSH_FORWARDING=false WEB_PORTS=false ADMIN_IP='' KEEP_PORT_22=true
  PHASE=''
  read_access_state() {
    [[ -e $STAGED_PORTS_LOG ]] || return 1
    PHASE=pending SAVED_USER=deploy SAVED_PORT=2222 SAVED_FORWARDING=false SAVED_WEB=false SAVED_ADMIN_IP=''
    OLD_PORTS=(22)
  }
  setup_admin() { :; }
  ssh_ports() {
    if [[ -e $STAGED_PORTS ]]; then awk '{print $2}' "$STAGED_PORTS"; else printf '22\n'; fi
  }
  begin_transaction() { :; }
  ensure_global_include() { :; }
  write_file() { printf '%s\n' "$2" > "$1"; }
  allow_managed_port() { :; }
  apply_ssh_listener() { :; }
  verify_listener() { grep -Fxq "$1" < <(ssh_ports); }
  save_access_state() { cp -- "$STAGED_PORTS" "$STAGED_PORTS_LOG"; }
  commit_transaction() { :; }
  prepare_access
  prepare_access
  [[ $(< "$STAGED_PORTS") == $'Port 2222\nPort 22' ]] || fail 'retry lost an existing port'
  cmp -s -- "$STAGED_PORTS" "$STAGED_PORTS_LOG"
)

(
  STATUS_FILE=$tmp/rules
  printf '%s\n' 'ufw allow 22/tcp comment "operator"' > "$STATUS_FILE"
  ufw() {
    case $1 in
      show) cat "$STATUS_FILE" ;;
      allow) printf "ufw allow %s comment '%s'\n" "$2" "$4" >> "$STATUS_FILE" ;;
      --force) sed -i "\|ufw allow $4 |d" "$STATUS_FILE" ;;
      *) return 1 ;;
    esac
  }
  allow_managed_port 22
  allow_managed_port 2222
  delete_managed_port 22
  delete_managed_port 2222
  [[ $(< "$STATUS_FILE") == 'ufw allow 22/tcp comment "operator"' ]] ||
    fail 'UFW reconcile altered an unrelated rule'
)

printf 'PASS unit checks\n'
