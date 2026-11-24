#!/bin/bash
# TLS and the limits block (README "TLS and limits"): kontor serves HTTPS from a
# `tls:` block, refuses to start when a named cert/key/CA is unusable, speaks
# mutual TLS when asked to, and honours the caps in `limits:`.
#
#   AIML_BIN=/path/to/aiml tests/tls.sh
#   KONTOR_BIN=./kontor    tests/tls.sh      # against the built binary
#
# The certificates are made here, with an IP SAN and no domain name, because that
# is the deployment this was written for: a host reachable only as IP:port.
set -u
cd "$(dirname "$0")/.."
AIML_BIN="${AIML_BIN:-aiml}"
if [ -n "${KONTOR_BIN:-}" ]; then KONTOR_RUN=("$KONTOR_BIN"); else KONTOR_RUN=("$AIML_BIN" kontor.aiml --); fi
WORK="$(mktemp -d)"
FAILS=0
PASSES=0
SRV=""
trap 'kill $SRV 2>/dev/null; rm -rf "$WORK"' EXIT

pass() { PASSES=$((PASSES + 1)); echo "  ok   $1"; }
fail() { FAILS=$((FAILS + 1)); echo "  FAIL $1"; }
check() { if [ "$2" = "$3" ]; then pass "$1"; else fail "$1: got '$2' want '$3'"; fi; }

# ── certificates: one CA for the server, a second one for client certs ────────
CERTS="$WORK/certs"; mkdir -p "$CERTS"
mkcert() { # mkcert <name> <subject> <ca-name|"">  [extfile-contents]
    local name="$1" subj="$2" ca="$3" ext="${4:-}"
    openssl req -newkey rsa:2048 -nodes -subj "$subj" -keyout "$CERTS/$name.key" -out "$CERTS/$name.csr" 2>/dev/null
    if [ -z "$ca" ]; then
        openssl req -x509 -key "$CERTS/$name.key" -subj "$subj" -days 2 -out "$CERTS/$name.crt" 2>/dev/null
    else
        printf '%s' "$ext" > "$CERTS/$name.ext"
        openssl x509 -req -in "$CERTS/$name.csr" -CA "$CERTS/$ca.crt" -CAkey "$CERTS/$ca.key" \
            -CAcreateserial -days 2 -out "$CERTS/$name.crt" -extfile "$CERTS/$name.ext" 2>/dev/null
    fi
    rm -f "$CERTS/$name.csr"
}
mkcert server_ca "/CN=kontor-test-ca" ""
mkcert client_ca "/CN=kontor-test-client-ca" ""
mkcert server "/CN=kontor-test-server" server_ca \
    'subjectAltName=DNS:localhost,IP:127.0.0.1
basicConstraints=critical,CA:FALSE
keyUsage=critical,digitalSignature,keyEncipherment
extendedKeyUsage=serverAuth
'
mkcert client "/CN=kontor-test-client" client_ca \
    'basicConstraints=critical,CA:FALSE
keyUsage=critical,digitalSignature
extendedKeyUsage=clientAuth
'
check "server cert carries the IP SAN" \
    "$(openssl x509 -in "$CERTS/server.crt" -noout -ext subjectAltName | grep -c '127.0.0.1')" "1"

ADMIN_TOKEN=$(head -c 32 /dev/urandom | sha256sum | cut -d' ' -f1)

# start_kontor <instance> <port> <yaml-body>; waits for the listen line.
# Returns 0 when it is up, 1 when the process died (then EXIT_RC holds its code).
start_kontor() {
    local name="$1" port="$2" yaml="$3"
    local data="$WORK/$name"
    mkdir -p "$data/tls"
    cp "$CERTS/server.crt" "$CERTS/server.key" "$CERTS/client_ca.crt" "$data/tls/" 2>/dev/null
    printf '%s\n' "$yaml" > "$data/kontor.yaml"
    LOG="$WORK/$name.log"
    DATA="$data"
    KONTOR_ADMIN_TOKEN="$ADMIN_TOKEN" "${KONTOR_RUN[@]}" "$port" "$data" > "$LOG" 2>&1 &
    SRV=$!
    for _ in $(seq 100); do
        grep -q "kontor listening" "$LOG" 2>/dev/null && return 0
        kill -0 "$SRV" 2>/dev/null || { wait "$SRV"; EXIT_RC=$?; return 1; }
        sleep 0.2
    done
    EXIT_RC=timeout
    return 1
}
stop_kontor() { [ -n "$SRV" ] && kill "$SRV" 2>/dev/null; wait "$SRV" 2>/dev/null; SRV=""; }

# ── 1. HTTPS with a private CA, addressed by IP ───────────────────────────────
echo "https"
PORT=18101
start_kontor https $PORT "tls:
  cert_file: tls/server.crt
  key_file: tls/server.key" || fail "kontor did not start (rc=$EXIT_RC)"
BASE="https://127.0.0.1:$PORT"
CA=("--cacert" "$CERTS/server_ca.crt")
hget() { curl -s -o "$WORK/body" -w '%{http_code}' "${CA[@]}" "$@"; }

check "listen line says https" "$(grep -c 'kontor listening on :'$PORT' (https)' "$LOG")" "1"
check "public_url defaults to https" "$(grep -c "public_url=https://localhost:$PORT" "$LOG")" "1"
check "health over https" "$(hget "$BASE/api/v1/health")" "200"
check "cert verifies by IP, no domain" "$(curl -s "${CA[@]}" -o /dev/null -w '%{http_code}' "$BASE/api/v1/whoami")" "200"
# curl reports 000 when it never got a status line — that is what a refused
# TLS handshake looks like from the outside.
check "unknown CA is refused" "$(curl -s --cacert "$CERTS/client_ca.crt" -o /dev/null -w '%{http_code}' "$BASE/api/v1/health")" "000"
check "plain http on the TLS port fails" "$(curl -s -o /dev/null -w '%{http_code}' "http://127.0.0.1:$PORT/api/v1/health")" "000"
# a real upload and download over TLS
head -c 262144 /dev/urandom > "$WORK/blob.bin"
SHA=$(sha256sum "$WORK/blob.bin" | cut -d' ' -f1)
check "upload over https" "$(curl -s -o "$WORK/body" -w '%{http_code}' "${CA[@]}" -H "Authorization: Bearer $ADMIN_TOKEN" \
    -X PUT --data-binary @"$WORK/blob.bin" -H "X-Checksum-Sha256: $SHA" "$BASE/generic/tls/blob.bin")" "201"
check "download over https is byte-equal" "$(curl -s "${CA[@]}" -o "$WORK/back.bin" "$BASE/generic/tls/blob.bin"; sha256sum "$WORK/back.bin" | cut -d' ' -f1)" "$SHA"
check "registry /v2/ challenges over https" "$(curl -s -o /dev/null -w '%{http_code}' "${CA[@]}" "$BASE/v2/")" "401"
# docker login / skopeo --creds send HTTP Basic; over TLS that is the normal way in
check "registry /v2/ accepts user:token over https" "$(curl -s -o /dev/null -w '%{http_code}' "${CA[@]}" -u "admin:$ADMIN_TOKEN" "$BASE/v2/")" "200"
check "catalog with the same credentials" "$(curl -s -o /dev/null -w '%{http_code}' "${CA[@]}" -u "admin:$ADMIN_TOKEN" "$BASE/v2/_catalog")" "200"
stop_kontor

# ── 2. the limits block ───────────────────────────────────────────────────────
echo "limits"
PORT=18102
start_kontor limits $PORT "tls:
  cert_file: tls/server.crt
  key_file: tls/server.key
limits:
  max_body_mb: 1
  rate_limit: { max: 6, window_secs: 60 }" || fail "kontor did not start (rc=$EXIT_RC)"
BASE="https://127.0.0.1:$PORT"
AUTH=("-H" "Authorization: Bearer $ADMIN_TOKEN")
head -c 2097152 /dev/urandom > "$WORK/big.bin"
head -c 524288  /dev/urandom > "$WORK/small.bin"
check "body under the cap" "$(curl -s -o /dev/null -w '%{http_code}' "${CA[@]}" "${AUTH[@]}" -X PUT --data-binary @"$WORK/small.bin" "$BASE/generic/cap/small.bin")" "201"
check "body over the cap -> 413" "$(curl -s -o /dev/null -w '%{http_code}' "${CA[@]}" "${AUTH[@]}" -X PUT --data-binary @"$WORK/big.bin" "$BASE/generic/cap/big.bin")" "413"
check "spool cap in the log" "$(grep -c 'spool max 1 MiB' "$LOG")" "1"
# Three requests are already spent above, so the 6-per-window limit bites here.
# On a TLS listener an over-limit connection is CLOSED, not answered with 429
# (aiml spec/32_2 §3.12) — from curl that is 000.
RATE_CODES=""
for _ in 1 2 3 4 5 6; do
    RATE_CODES="$RATE_CODES$(curl -s -o /dev/null -w '%{http_code} ' "${CA[@]}" "$BASE/api/v1/health")"
done
case "$RATE_CODES" in
    *000*) pass "rate limit closes the connection once the window is spent ($RATE_CODES)" ;;
    *)     fail "rate limit never bit: $RATE_CODES" ;;
esac
stop_kontor

# ── 3. mutual TLS ─────────────────────────────────────────────────────────────
echo "mutual tls"
PORT=18103
start_kontor mtls $PORT "tls:
  cert_file: tls/server.crt
  key_file: tls/server.key
  client_ca_file: tls/client_ca.crt" || fail "kontor did not start (rc=$EXIT_RC)"
BASE="https://127.0.0.1:$PORT"
check "client with a cert gets through" "$(curl -s -o /dev/null -w '%{http_code}' "${CA[@]}" \
    --cert "$CERTS/client.crt" --key "$CERTS/client.key" "$BASE/api/v1/health")" "200"
check "client without a cert is refused" "$(curl -s -o /dev/null -w '%{http_code}' "${CA[@]}" "$BASE/api/v1/health")" "000"
stop_kontor

# ── 4. fail closed ────────────────────────────────────────────────────────────
echo "fail closed"
start_kontor nocert 18104 "tls:
  cert_file: tls/does-not-exist.crt
  key_file: tls/server.key" && fail "started with a missing cert file"
[ "${EXIT_RC:-}" = "2" ] && pass "missing cert file -> exit 2" || fail "missing cert file -> exit ${EXIT_RC:-?}"
grep -q "does-not-exist.crt" "$WORK/nocert.log" && pass "the message names the file" || fail "the message does not name the file"

start_kontor keyonly 18105 "tls:
  key_file: tls/server.key" && fail "started with a key but no cert"
[ "${EXIT_RC:-}" = "2" ] && pass "key without cert -> exit 2" || fail "key without cert -> exit ${EXIT_RC:-?}"

start_kontor zerocap 18109 "limits:
  max_body_mb: 0" && fail "started with a 0 MiB body cap"
[ "${EXIT_RC:-}" = "2" ] && pass "max_body_mb 0 -> exit 2" || fail "max_body_mb 0 -> exit ${EXIT_RC:-?}"

start_kontor bigspool 18110 "limits:
  max_body_mb: 4
  spool_max_mb: 64" && fail "started with a spool cap above the body cap"
[ "${EXIT_RC:-}" = "2" ] && pass "spool cap above body cap -> exit 2" || fail "spool above body -> exit ${EXIT_RC:-?}"

start_kontor badca 18106 "tls:
  cert_file: tls/server.crt
  key_file: tls/server.key
  client_ca_file: tls/nope.pem" && fail "started with an unusable client CA"
[ "${EXIT_RC:-}" = "2" ] && pass "unusable client CA -> exit 2" || fail "unusable client CA -> exit ${EXIT_RC:-?}"

# ── 4b. absolute cert paths (what deploy.sh writes) ───────────────────────────
echo "absolute paths"
PORT=18108
start_kontor abspath $PORT "tls:
  cert_file: $WORK/abspath/tls/server.crt
  key_file: $WORK/abspath/tls/server.key" || fail "kontor did not start with absolute cert paths (rc=$EXIT_RC)"
check "absolute cert paths serve https" "$(curl -s "${CA[@]}" -o /dev/null -w '%{http_code}' "https://127.0.0.1:$PORT/api/v1/health")" "200"
stop_kontor

# ── 5. without a tls block it stays plain HTTP ─────────────────────────────────
echo "plain"
PORT=18107
start_kontor plain $PORT "public_url: http://example.invalid" || fail "kontor did not start (rc=$EXIT_RC)"
check "listen line says http" "$(grep -c 'kontor listening on :'$PORT' (http)' "$WORK/plain.log")" "1"
check "plain health" "$(curl -s -o /dev/null -w '%{http_code}' "http://127.0.0.1:$PORT/api/v1/health")" "200"
check "configured public_url wins" "$(grep -c 'public_url=http://example.invalid' "$WORK/plain.log")" "1"
stop_kontor

echo "── tls.sh: $PASSES ok, $FAILS failed ──"
[ "$FAILS" -eq 0 ]
