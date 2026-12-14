#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=common.sh
source "$SCRIPT_DIR/common.sh"

usage() {
  cat <<'EOF'
Usage: ./manage.sh <up|down|restart|status|logs|build|clients|routing|version|config>
       ./manage.sh letsencrypt enable [IPv4-or-DNS-name]  (defaults to WG_HOST)
       ./manage.sh letsencrypt <status|logs|test|renew|disable>
Enabling public HTTPS accepts the Let's Encrypt Subscriber Agreement and
publishes TCP 80 and PORT. Use a server with both ports available.
EOF
}

start() {
  [[ -n ${PASSWORD_HASH:-} ]] || die 'Run ./set-password.sh before exposing the UI.'
  if [[ -n ${LETSENCRYPT_HOST:-} ]]; then
    [[ ${WEBUI_BIND_ADDRESS:-127.0.0.1} == 127.0.0.1 ]] || die 'Keep WEBUI_BIND_ADDRESS=127.0.0.1 for safe rollback.'
    compose config --quiet
    compose build awg-chain-easy
    # Validate in the new image before replacing the running VPN container.
    compose run --rm --no-deps -T --entrypoint node awg-chain-easy -e \
      'require("./letsencrypt").validateHost(process.env.LETSENCRYPT_HOST, Number(process.env.PORT))'
    if [[ ${1:-} == save ]]; then set_env_value LETSENCRYPT_HOST "$LETSENCRYPT_HOST"; fi
    compose up -d --no-build
    log "HTTPS requested for https://$LETSENCRYPT_HOST:${PORT:-51821}/"
    log "Check issuance with ./manage.sh letsencrypt status"
  else
    compose up -d --build
  fi
  compose ps
}

letsencrypt() {
  local action="${1:-status}"
  load_env
  ensure_docker
  if [[ $action == enable ]]; then
    [[ $# -le 2 ]] || die 'Expected a single IP address or DNS name.'
    export LETSENCRYPT_HOST="${2:-${WG_HOST:-}}"
    [[ -n $LETSENCRYPT_HOST && $LETSENCRYPT_HOST != vpn.example.com ]] || die 'Set a public IP address or DNS name.'
    start save
    return
  fi
  if [[ -z ${LETSENCRYPT_HOST:-} ]]; then
    [[ $action == status ]] || die 'Managed HTTPS is disabled.'
    log 'Managed HTTPS is disabled.'
    return
  fi
  case "$action" in
    status)
      compose ps letsencrypt
      compose exec -T awg-chain-easy node /app/letsencrypt.js
      ;;
    logs) compose logs --tail=100 -f letsencrypt ;;
    test|renew) compose exec -T letsencrypt /bin/sh /opt/letsencrypt.sh "$action" ;;
    disable)
      [[ ${WEBUI_BIND_ADDRESS:-127.0.0.1} == 127.0.0.1 ]] || die 'Set WEBUI_BIND_ADDRESS=127.0.0.1 before disabling HTTPS.'
      compose rm -s -f letsencrypt
      set_env_value LETSENCRYPT_HOST ''
      export LETSENCRYPT_HOST=''
      compose up -d --no-build awg-chain-easy
      log 'Managed HTTPS disabled. Certificate volumes retained.'
      ;;
    *) usage >&2; die "Unknown letsencrypt command: $action" ;;
  esac
}

main() {
  local command="${1:-}"
  case "$command" in
    up) load_env; ensure_docker; start ;;
    letsencrypt) shift; letsencrypt "$@" ;;
    down) load_env; ensure_docker; compose down ;;
    restart) load_env; ensure_docker; compose restart awg-chain-easy; compose ps ;;
    status)
      load_env; ensure_docker; compose ps
      if compose ps --status running --services | grep -Fxq awg-chain-easy; then
        compose exec -T awg-chain-easy sh -c 'awg show awg3; awg show awg2; wg show wg-native' | sed -E \
          -e 's/(private key: ).*/\1(hidden)/' \
          -e 's/(preshared key: ).*/\1(hidden)/' \
          -e 's/(header protection key: ).*/\1(hidden)/'
      fi
      ;;
    logs) load_env; ensure_docker; compose logs -f --tail=200 awg-chain-easy ;;
    build) load_env; ensure_docker; compose build --pull awg-chain-easy ;;
    clients)
      load_env; ensure_docker
      compose exec -T awg-chain-easy node /app/list-clients.js
      ;;
    routing)
      load_env; ensure_docker
      compose exec -T awg-chain-easy node /app/list-routing.js
      ;;
    version)
      load_env; ensure_docker
      printf 'Configured AWG image: %s\n' "${AWG_IMAGE:-amneziavpn/amneziawg-go:3.1.20260828@sha256:cbafc02b8373a83f428272db6d8001b37bc02e6211cbd8c0cb4e2e3759b12b72}"
      compose run --rm --no-deps --entrypoint sh awg-chain-easy -lc 'node --version; amneziawg-go --version 2>/dev/null || true; awg --version; wireguard-go --version 2>/dev/null || true; wg --version'
      ;;
    config) load_env; ensure_docker; compose config ;;
    -h|--help|help|'') usage ;;
    *) usage >&2; die "Unknown command: $command" ;;
  esac
}

main "$@"
