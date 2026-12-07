#!/usr/bin/env bash
# Runs the real Caddyfile with real TLS and checks how workflow.* treats requests
# with and without a client certificate, and that the internal n8n, Paperless and
# Bitwarden sites refuse public source addresses. Upstreams are mocked: n8n answers
# "n8n", Paperless "paperless", Bitwarden "bitwarden", Authelia 200 with the test cookie and 401 without.
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
CADDYFILE="${1:-$ROOT_DIR/caddy/Caddyfile}"
CADDY_IMAGE="$(awk '$1 == "image:" && $2 ~ /^caddy:/ {print $2; exit}' "$ROOT_DIR/docker-compose.yml")"
CURL_IMAGE="$(awk '$1 == "image:" && $2 ~ /^curlimages\/curl:/ {print $2; exit}' "$ROOT_DIR/docker-compose.yml")"
NAME="caddy-mtls-e2e-$$"
WORK="$(mktemp -d)"

cleanup() {
  docker rm -f "$NAME-caddy" "$NAME-mock" "$NAME-curl" "$NAME-public-curl" >/dev/null 2>&1 || true
  docker network rm "$NAME" "$NAME-public" >/dev/null 2>&1 || true
  rm -rf "$WORK"
}
trap cleanup EXIT

mkdir -p "$WORK/ca/certs" "$WORK/ca/private" "$WORK/mock" "$WORK/client"

new_key_and_csr() { # name subject
  openssl req -new -newkey rsa:2048 -nodes -keyout "$WORK/$1.key" -out "$WORK/$1.csr" -subj "$2" 2>/dev/null
}

sign() { # name ca extensions
  printf '%s\n' "$3" > "$WORK/$1.ext"
  openssl x509 -req -in "$WORK/$1.csr" -CA "$WORK/$2.crt" -CAkey "$WORK/$2.key" -CAcreateserial \
    -out "$WORK/$1.crt" -days 1 -extfile "$WORK/$1.ext" 2>/dev/null
}

openssl req -x509 -newkey rsa:2048 -nodes -days 1 -subj "/CN=Test Root CA" \
  -keyout "$WORK/root.key" -out "$WORK/root.crt" 2>/dev/null
new_key_and_csr intermediate "/CN=Test Intermediate"
sign intermediate root "basicConstraints=critical,CA:TRUE
keyUsage=critical,keyCertSign,cRLSign"
new_key_and_csr n8n "/CN=n8n"
sign n8n root "subjectAltName=DNS:n8n"
new_key_and_csr client "/CN=test-client"
sign client root "extendedKeyUsage=clientAuth"
openssl req -x509 -newkey rsa:2048 -nodes -days 1 -subj "/CN=foreign-client" \
  -addext "extendedKeyUsage=clientAuth" -keyout "$WORK/client/foreign.key" -out "$WORK/client/foreign.crt" 2>/dev/null

cp "$WORK/root.crt" "$WORK/ca/certs/blausee_ca.crt"
cp "$WORK/intermediate.crt" "$WORK/ca/certs/caddy-intermediate.crt"
cp "$WORK/intermediate.key" "$WORK/ca/private/caddy-intermediate.key"
cp "$WORK/n8n.crt" "$WORK/n8n.key" "$WORK/mock/"
cp "$WORK/client.crt" "$WORK/client.key" "$WORK/client/"

cat > "$WORK/mock/Caddyfile" <<'EOF'
{
	auto_https off
	admin off
}
https://:5678 {
	tls /mock/n8n.crt /mock/n8n.key
	respond "n8n" 200
}
http://:9091 {
	@loggedIn header Cookie session=ok
	respond @loggedIn 200
	respond 401
}
http://:8000 {
	respond "paperless" 200
}
http://:8889 {
	respond "bitwarden" 200
}
EOF

cat > "$WORK/client/checks.sh" <<'EOF'
failed=0

# check <anon|cert> <method> <path> <expected status> <n8n|blocked> [header]
check() {
  who="$1" method="$2" path="$3" want="$4" upstream="$5" header="${6:-X-Test: none}"
  set -- -sk -X "$method" -H "$header" -o /tmp/body -w '%{http_code}'
  [ "$who" = cert ] && set -- "$@" --cert /client/client.crt --key /client/client.key
  : > /tmp/body
  got="$(curl "$@" "https://workflow.internal$path")"
  reached=blocked
  [ "$(cat /tmp/body)" = n8n ] && reached=n8n
  result=OK
  if [ "$got" != "$want" ] || [ "$reached" != "$upstream" ]; then
    result=FAIL
    failed=1
  fi
  echo "$result: $who $method $path -> $got $reached (want $want $upstream)"
}

i=0
until curl -sk -o /dev/null https://workflow.internal/; do
  i=$((i + 1))
  [ "$i" -ge 30 ] && { echo "FAIL: Caddy did not start"; exit 1; }
  sleep 1
done

# Without a certificate, webhooks need Authelia.
for path in action preview decision; do
  check anon GET "/webhook/scanservjs/$path?token=x" 401 blocked
done
check anon POST /webhook/scanservjs/complete 401 blocked
check anon POST /webhook-test/anything 401 blocked
check anon GET /api/me 401 blocked
check anon GET /webhook/scanservjs/action 200 n8n "Cookie: session=ok"

# Without a certificate, editor, REST API and other n8n paths are not proxied.
for path in / /rest/workflows /webhook-waiting/1 /form/x /mcp/x/sse; do
  check anon GET "$path" 200 blocked
done
check anon GET /assets/index-test.js 404 blocked

# Explicit exceptions stay reachable without a certificate.
check anon POST /webhook/scanservjs/telegram/reissue 200 n8n "X-Telegram-Bot-Api-Secret-Token: test-secret"
check anon POST /webhook/scanservjs/telegram/reissue 401 blocked
check anon POST /webhook/sven/alexa-gemini 200 n8n
check anon POST /webhook/antannah/alexa-gemini 200 n8n
check anon GET /webhook/sven/alexa-gemini 401 blocked
check anon GET /rest/oauth2-credential/callback 200 n8n
check anon POST /rest/oauth2-credential 200 blocked
check anon POST /webhook/scanservjs/telegram/reissue 401 blocked "X-Telegram-Bot-Api-Secret-Token: wrong"

# With a certificate everything reaches n8n.
for path in "/webhook/scanservjs/action?token=x" /webhook-test/anything / /rest/workflows /assets/index-test.js /webhook-waiting/1; do
  check cert GET "$path" 200 n8n
done

# A certificate from another CA is rejected during the handshake.
got="$(curl -sk -o /dev/null -w '%{http_code}' --cert /client/foreign.crt --key /client/foreign.key https://workflow.internal/)"
if [ "$got" = 000 ]; then echo "OK: foreign certificate rejected"; else echo "FAIL: foreign certificate -> $got"; failed=1; fi

# The internal sites answer private source addresses.
# /admin stays usable on the internal Bitwarden site.
for target in n8n/ paperless/ bitwarden/ bitwarden/admin; do
  site="${target%%/*}" path="/${target#*/}"
  got="$(curl -sk "https://$site.three.internal$path")"
  if [ "$got" = "$site" ]; then echo "OK: private source reaches $site$path"; else echo "FAIL: private source -> $site$path: $got"; failed=1; fi
done

# The public Bitwarden site keeps redirecting /admin.
got="$(curl -sk -o /dev/null -w '%{http_code} %{redirect_url}' https://bitwarden.internal/admin)"
if [ "$got" = "302 https://bitwarden.internal/" ]; then echo "OK: public bitwarden site redirects /admin"; else echo "FAIL: public bitwarden site /admin -> $got"; failed=1; fi

exit "$failed"
EOF
# Connects from a public (documentation range) address; Caddy must drop the request.
cat > "$WORK/client/public.sh" <<'EOF'
failed=0
for target in n8n/webhook/scanservjs/action paperless/ bitwarden/ bitwarden/admin; do
  site="${target%%/*}" path="/${target#*/}"
  host="$site.three.internal"
  # The TLS handshake must succeed, otherwise a blocked request proves nothing.
  tls="$(curl -skv -o /dev/null "https://$host$path" 2>&1 | grep -c 'SSL connection using')"
  got="$(curl -sk -w ' %{http_code}' "https://$host$path")"
  if [ "$tls" -ge 1 ] && [ "$got" = " 000" ]; then
    echo "OK: public source is dropped by $site$path"
  else
    echo "FAIL: public source -> $site$path: tls=$tls response=$got"
    failed=1
  fi
done
exit "$failed"
EOF
chmod -R a+rX "$WORK/client" "$WORK/mock"

docker network create "$NAME" >/dev/null
docker network create --subnet 203.0.113.0/24 "$NAME-public" >/dev/null

docker create --name "$NAME-mock" --network "$NAME" \
  --network-alias authelia --network-alias n8n-n8n-1.network_backend_net \
  --network-alias paperless-ngx-webserver-1.network_backend_net \
  --network-alias bitwarden.network_backend_net \
  "$CADDY_IMAGE" caddy run --config /mock/Caddyfile --adapter caddyfile >/dev/null
docker cp "$WORK/mock/." "$NAME-mock:/mock"
docker start "$NAME-mock" >/dev/null

docker create --name "$NAME-caddy" --network "$NAME" --network-alias workflow.internal \
  --network-alias n8n.three.internal --network-alias paperless.three.internal \
  --network-alias bitwarden.internal --network-alias bitwarden.three.internal \
  -e CADDY_SUBDOMAIN=internal -e CADDY_SUBDOMAIN2=two.internal -e CADDY_SUBDOMAIN3=three.internal \
  -e CADDY_ADMIN_USER=admin -e CADDY_ADMIN_PASSWORD=unused -e TELEGRAM_WEBHOOK_SECRET=test-secret \
  "$CADDY_IMAGE" >/dev/null
docker cp "$CADDYFILE" "$NAME-caddy:/etc/caddy/Caddyfile"
docker cp "$WORK/ca/." "$NAME-caddy:/etc/ssl/ca"
docker network connect --alias n8n.three.internal --alias paperless.three.internal \
  --alias bitwarden.three.internal "$NAME-public" "$NAME-caddy"
docker start "$NAME-caddy" >/dev/null

docker create --name "$NAME-curl" --network "$NAME" --user 0 --entrypoint sh "$CURL_IMAGE" /client/checks.sh >/dev/null
docker cp "$WORK/client/." "$NAME-curl:/client"
if ! docker start -a "$NAME-curl"; then
  docker logs --tail 30 "$NAME-caddy" >&2
  exit 1
fi
docker create --name "$NAME-public-curl" --network "$NAME-public" --user 0 --entrypoint sh "$CURL_IMAGE" /client/public.sh >/dev/null
docker cp "$WORK/client/." "$NAME-public-curl:/client"
docker start -a "$NAME-public-curl"
echo "All workflow mTLS and internal site checks passed."
