#!/bin/sh
# Runs only in the Certbot container. The VPN service cannot read ACME account keys.
set -eu
umask 077
host=${LETSENCRYPT_HOST:?Missing certificate host}
shared=/run/panel-tls
lineage=/etc/letsencrypt/live/$host

# Reject paths and option-like arguments before using the identifier in filenames.
case "$host" in
  *[!a-z0-9.-]*|[-.]*|*..*|*[-.]|localhost) echo "Invalid certificate host" >&2; exit 1 ;;
esac

request() {
  set -- certonly --non-interactive --agree-tos --webroot -w "$shared" \
    --cert-name "$host" --keep-until-expiring --key-type ecdsa "$@"
  case "$host" in
    *[!0-9.]*) set -- "$@" --domain "$host" ;;
    *) set -- "$@" --ip-address "$host" --preferred-profile shortlived ;;
  esac
  if [ -n "${LETSENCRYPT_EMAIL:-}" ]; then set -- "$@" --email "$LETSENCRYPT_EMAIL"; fi
  certbot "$@"
}

publish() {
  # Rename one complete PEM bundle so readers cannot mix generations.
  tmp=$(mktemp "$shared/.bundle.XXXXXX") || return 1
  if ! cat "$lineage/fullchain.pem" "$lineage/privkey.pem" > "$tmp"; then
    rm -f "$tmp"
    return 1
  fi
  if cmp -s "$tmp" "$shared/$host.pem"; then
    rm -f "$tmp"
  else
    mv -f "$tmp" "$shared/$host.pem"
  fi
}

check() {
  if [ -f "/etc/letsencrypt/renewal/$host.conf" ]; then
    certbot renew --non-interactive --cert-name "$host" --no-random-sleep-on-renew || return 1
  else
    request || return 1
  fi
  publish
}

case "${1:-run}" in
  test) request --dry-run; exit ;;
  renew) check; exit ;;
  run) ;;
  *) echo "Expected run, renew or test" >&2; exit 1 ;;
esac

# Restore a missing shared copy immediately, including while the CA is offline.
if [ -s "$lineage/fullchain.pem" ] && [ -s "$lineage/privkey.pem" ]; then publish; fi
delay=300
while :; do
  if check; then
    delay=300
    sleep 28800 &
  else
    echo "Certificate check failed. Retrying in $delay seconds." >&2
    sleep "$delay" &
    if [ "$delay" -lt 3600 ]; then delay=$((delay * 2)); fi
    if [ "$delay" -gt 3600 ]; then delay=3600; fi
  fi
  wait "$!"
done
