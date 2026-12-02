#!/usr/bin/env bash
set -Eeuo pipefail
export LC_ALL=C
umask 077

VERSION=1.3.0
BASE=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=lib/config.sh
source "$BASE/lib/config.sh"
# shellcheck source=lib/access.sh
source "$BASE/lib/access.sh"
# shellcheck source=lib/system.sh
source "$BASE/lib/system.sh"

main() {
  parse_cli "$@"
  load_config
  log "VPS Bootstrap $VERSION"
  if [[ $DRY_RUN == true ]]; then
    print_plan
    return
  fi
  (( EUID == 0 )) || die "Run this operation as root."
  validate_host
  init_state
  recover_interrupted
  trap on_exit EXIT
  trap 'exit 130' INT
  trap 'exit 143' TERM HUP

  case $ACTION in
    rollback) restore_last; return ;;
    finalize) finalize_access ;;
    prepare)
      collect_inputs
      setup_packages
      validate_pubkey
      prepare_access
      if [[ $PHASE == pending ]]; then
        print_pending
        return
      fi
      ;;
  esac

  log "SSH and firewall verified. Reconciling system controls."
  apply_system_controls
  log "Bootstrap complete for $NEW_USER on port $SSH_PORT."
}

if [[ ${BASH_SOURCE[0]} == "$0" ]]; then
  main "$@"
fi
