#!/usr/bin/env bash
# Real HTTP-01 issuance in an isolated network namespace. No public CA or host ports.
set -euo pipefail
root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
image="${1:-awg-chain-easy:ci}"
pebble=ghcr.io/letsencrypt/pebble@sha256:0c81f05db371f436c97fb894bd6d2ab8fc9c8e2ce40f8bef8a8e15941bcd75ef
certbot="$(awk '/image: certbot\/certbot:/{print $2}' "$root/docker-compose.letsencrypt.yml")"
tmp=$(mktemp -d)
volume=$(docker volume create)
app='' ca='' worker=''
cleanup() {
  for id in "$worker" "$ca" "$app"; do
    if [[ -n $id ]]; then docker rm -fv "$id" >/dev/null || true; fi
  done
  docker volume rm "$volume" >/dev/null
  rm -rf "$tmp"
}
trap cleanup EXIT
address=192.0.2.10
host=$address
if [[ ${2:-} == dns ]]; then host=panel.test; fi
password=$(openssl rand -hex 24)
PASSWORD_HASH=$(printf %s "$password" | docker run --rm -i --network none --entrypoint node "$image" /app/hash-password.js)
export PASSWORD_HASH
app=$(docker run -d --network none --add-host "panel.test:$address" --init --cap-add NET_ADMIN --cap-add SYS_ADMIN --device /dev/net/tun \
  --sysctl net.ipv4.ip_forward=1 --sysctl net.ipv4.conf.all.src_valid_mark=1 --sysctl net.ipv4.conf.all.rp_filter=0 \
  -e PASSWORD_HASH -e WG_HOST="$host" -e LETSENCRYPT_HOST="$host" -e PORT=51821 -v "$volume:/run/panel-tls:ro" "$image")
unset PASSWORD_HASH
docker exec "$app" ip addr add "$address/32" dev lo
docker inspect --format 'Test: {{.Name}} PID {{.State.Pid}} started {{.State.StartedAt}} {{.Path}} {{join .Args " "}} network {{.HostConfig.NetworkMode}}' "$app"
for _ in {1..30}; do
  if docker exec "$app" wget -qO /dev/null http://127.0.0.1/api/health 2>/dev/null; then break; fi
  sleep 1
done
docker exec "$app" wget -qO /dev/null http://127.0.0.1/api/health
docker exec "$app" node -e "require('net').connect(51821, '127.0.0.1', () => process.exit(1)).on('error', e => process.exit(e.code === 'ECONNREFUSED' ? 0 : 1))"

ca=$(docker create --network "container:$app" -e PEBBLE_VA_NOSLEEP=1 "$pebble")
docker cp "$ca:/test/config/pebble-config.json" "$tmp/ca.json"
docker cp "$ca:/test/certs/pebble.minica.pem" "$tmp/ca.pem"
sed -i 's/"httpPort": 5002/"httpPort": 80/' "$tmp/ca.json"
docker cp "$tmp/ca.json" "$ca:/test/config/pebble-config.json"
docker start "$ca" >/dev/null
echo 'server = https://127.0.0.1:14000/dir' > "$tmp/cli.ini"
# Trust only Pebble's directory certificate when calling the isolated ACME API.
worker=$(docker run -d --init --network "container:$app" --cap-drop ALL --security-opt no-new-privileges:true \
  -e LETSENCRYPT_HOST="$host" -e REQUESTS_CA_BUNDLE=/ca.pem -v "$tmp/ca.pem:/ca.pem:ro" \
  -v "$tmp/cli.ini:/etc/letsencrypt/cli.ini:ro" -v "$volume:/run/panel-tls" \
  -v "$root/letsencrypt.sh:/opt/letsencrypt.sh:ro" --entrypoint /bin/sh "$certbot" /opt/letsencrypt.sh)
for _ in {1..60}; do
  if docker exec "$app" test -s "/run/panel-tls/$host.pem"; then break; fi
  if docker logs "$worker" 2>&1 | grep -q 'Certificate check failed'; then break; fi
  sleep 1
done
if ! docker exec "$app" test -s "/run/panel-tls/$host.pem"; then
  docker logs "$worker" 2>&1 | grep -E 'error|failed|invalid|unrecognized|Error|Problem|denied' | head -10 >&2 || true
  exit 1
fi
echo "HTTP-01 issuance passed for $host"
docker exec "$app" node -e '
  const assert = require("node:assert/strict");
  const { readCertificate } = require("./letsencrypt");
  const host = process.env.LETSENCRYPT_HOST;
  const file = "/run/panel-tls/" + host + ".pem";
  assert.throws(() => readCertificate(file, "other.test"), /Invalid certificate/);
  const cert = new (require("node:crypto").X509Certificate)(readCertificate(file, host).cert);
  const days = (Date.parse(cert.validTo) - Date.parse(cert.validFrom)) / 86400000;
  assert.equal(days < 8, host === "192.0.2.10");
'
docker exec "$worker" python3 -c 'import requests; r=requests.get("https://127.0.0.1:15000/roots/0",timeout=5); r.raise_for_status();print(r.text)' > "$tmp/root.pem"
docker cp "$tmp/root.pem" "$app:/tmp/ca.pem"
for _ in {1..40}; do
  if docker exec -e NODE_EXTRA_CA_CERTS=/tmp/ca.pem "$app" node /app/letsencrypt.js 2>/dev/null; then break; fi
  sleep 1
done
docker exec -e NODE_EXTRA_CA_CERTS=/tmp/ca.pem "$app" node /app/letsencrypt.js
printf %s "$password" | docker exec -i -e NODE_EXTRA_CA_CERTS=/tmp/ca.pem "$app" node -e '
  const assert = require("node:assert/strict");
  const password = require("node:fs").readFileSync(0, "utf8");
  (async () => {
    const origin = "https://" + process.env.LETSENCRYPT_HOST + ":51821";
    const r = await fetch(origin + "/api/session", {method:"POST", headers:{Origin:origin}, body:JSON.stringify({password})});
    assert.equal(r.status, 200);
    assert.ok(r.headers.get("set-cookie").includes("; Secure"));
    assert.ok(r.headers.has("strict-transport-security"));
    const session = await fetch(origin + "/api/routing");
    assert.equal(session.status, 401);
    console.log("HTTPS login, cookie, HSTS and route authentication passed");
  })().catch(() => { console.error("HTTPS session check failed"); process.exit(1); });
'

# Only the isolated Pebble server is reachable. Force a new serial there, then
# exercise the normal publish path and check what a new HTTPS connection sees.
serial() {
  docker exec -e NODE_EXTRA_CA_CERTS=/tmp/ca.pem "$app" node -e '
    const tls = require("node:tls");
    const s = tls.connect({host:process.env.LETSENCRYPT_HOST,port:51821}, () => {
      console.log(s.getPeerCertificate().serialNumber); s.end();
    });'
}
first=$(serial)
[[ -n "$first" ]]
# A broken replacement must not take down a working HTTPS listener.
docker exec "$worker" sh -ec 'echo invalid > /run/panel-tls/broken; mv /run/panel-tls/broken "/run/panel-tls/$LETSENCRYPT_HOST.pem"'
for _ in {1..40}; do
  if docker logs "$app" 2>&1 | grep -q 'Cannot load Web UI certificate'; then break; fi
  sleep 1
done
docker logs "$app" 2>&1 | grep -q 'Cannot load Web UI certificate'
[[ $(serial) == "$first" ]]
echo 'Invalid replacement preserved the live TLS certificate'
docker exec "$worker" certbot renew --cert-name "$host" --force-renewal --non-interactive --no-random-sleep-on-renew
docker exec "$worker" sh /opt/letsencrypt.sh renew
for _ in {1..40}; do
  current=$(serial)
  if [[ -n "$current" && "$current" != "$first" ]]; then break; fi
  sleep 1
done
[[ -n "$current" && "$current" != "$first" ]]
docker exec "$app" wget -qO /dev/null http://127.0.0.1/api/health
echo 'Live certificate rotation passed without restarting the VPN'
