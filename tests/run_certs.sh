#!/bin/bash
# Run certificates (doc/spec/run_certs.md): kontor issues short-lived client
# certificates from its own CA, and a request that comes with one is the
# caller cert:<serial> with writer@<scope>, nothing more.
#
#   AIML_BIN=/path/to/aiml tests/run_certs.sh
#   KONTOR_BIN=./kontor    tests/run_certs.sh
set -u
cd "$(dirname "$0")/.." || exit 1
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

# ── the server's TLS certificate (a private CA, IP SAN) ───────────────────────
CERTS="$WORK/certs"; mkdir -p "$CERTS"
openssl req -x509 -newkey rsa:2048 -nodes -subj "/CN=rc-test-ca" -days 2 \
    -keyout "$CERTS/server_ca.key" -out "$CERTS/server_ca.crt" 2>/dev/null
openssl req -newkey rsa:2048 -nodes -subj "/CN=rc-test-server" \
    -keyout "$CERTS/server.key" -out "$CERTS/server.csr" 2>/dev/null
printf 'subjectAltName=IP:127.0.0.1\nextendedKeyUsage=serverAuth\n' > "$CERTS/server.ext"
openssl x509 -req -in "$CERTS/server.csr" -CA "$CERTS/server_ca.crt" -CAkey "$CERTS/server_ca.key" \
    -CAcreateserial -days 2 -out "$CERTS/server.crt" -extfile "$CERTS/server.ext" 2>/dev/null
# a client certificate from a CA kontor does not know
openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -subj "/CN=stranger" -days 2 \
    -addext "extendedKeyUsage=clientAuth" -keyout "$CERTS/stranger.key" -out "$CERTS/stranger.crt" 2>/dev/null

ADMIN_TOKEN=$(head -c 32 /dev/urandom | sha256sum | cut -d' ' -f1)
DATA="$WORK/data"
PORT=18121
BASE="https://127.0.0.1:$PORT"
CA=(--cacert "$CERTS/server_ca.crt")

start_kontor() { # start_kontor <yaml>
    mkdir -p "$DATA/tls"
    cp "$CERTS/server.crt" "$CERTS/server.key" "$DATA/tls/"
    printf '%s\n' "$1" > "$DATA/kontor.yaml"
    LOG="$WORK/kontor.$(date +%s%N).log"
    KONTOR_ADMIN_TOKEN="$ADMIN_TOKEN" "${KONTOR_RUN[@]}" "$PORT" "$DATA" > "$LOG" 2>&1 &
    SRV=$!
    for _ in $(seq 150); do
        grep -q "kontor listening" "$LOG" 2>/dev/null && return 0
        kill -0 "$SRV" 2>/dev/null || { wait "$SRV"; EXIT_RC=$?; return 1; }
        sleep 0.2
    done
    return 1
}
stop_kontor() { [ -n "$SRV" ] && kill "$SRV" 2>/dev/null; wait "$SRV" 2>/dev/null; SRV=""; }

YAML_ON="tls:
  cert_file: tls/server.crt
  key_file: tls/server.key
run_certs:
  max_ttl_s: 1200"

code() { curl -s -o "$WORK/body" -w '%{http_code}' "${CA[@]}" "$@"; }
admin() { code -H "Authorization: Bearer $ADMIN_TOKEN" "$@"; }
json_field() { python3 -c 'import json,sys; print(json.load(open(sys.argv[1])).get(sys.argv[2], ""))' "$WORK/body" "$1"; }

# new_csr <name>: a P-256 key and a CSR for it, as the agent makes them
new_csr() {
    openssl req -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -subj "/CN=whatever-the-agent-says" \
        -keyout "$WORK/$1.key" -out "$WORK/$1.csr" 2>/dev/null
}
# ask <who-args> <csr-name> <scope> <ttl>: POST /api/v1/run-certs; the cert lands in $WORK/<csr-name>.crt
ask() {
    local auth="$1" name="$2" scope="$3" ttl="$4" rc
    python3 -c 'import json,sys; print(json.dumps({"csr": open(sys.argv[1]).read(), "scope": sys.argv[2], "ttl_s": int(sys.argv[3])}))' \
        "$WORK/$name.csr" "$scope" "$ttl" > "$WORK/req.json"
    rc=$(code -H "Authorization: Bearer $auth" -X POST --data-binary @"$WORK/req.json" "$BASE/api/v1/run-certs")
    [ "$rc" = "201" ] && json_field cert > "$WORK/$name.crt"
    echo "$rc"
}
with_cert() { local name="$1"; shift; code --cert "$WORK/$name.crt" --key "$WORK/$name.key" "$@"; }

echo "setup"
start_kontor "$YAML_ON" || { fail "kontor did not start"; cat "$LOG"; exit 1; }
check "log says run_certs are on" "$(grep -c 'run_certs: on' "$LOG")" "1"
check "the CA key is 0600" "$(stat -c %a "$DATA/run-ca/ca.key")" "600"
check "GET /api/v1/run-certs/ca is public" "$(code "$BASE/api/v1/run-certs/ca")" "200"
grep -q "BEGIN CERTIFICATE" "$WORK/body" && pass "the bundle is PEM" || fail "the bundle is not PEM"
cp "$WORK/body" "$WORK/run-ca.pem"
check "the run CA is a CA named kontor-run-ca-*" "$(openssl x509 -in "$WORK/run-ca.pem" -noout -subject | grep -c 'kontor-run-ca-')" "1"

# a token that may write generic/cosmos only (what cosmosd gets)
check "token writer@generic/cosmos" "$(admin -X POST -d '{"label":"cosmosd","roles":["writer@generic/cosmos"]}' "$BASE/api/v1/tokens")" "201"
ISSUER=$(json_field token)
check "token reader" "$(admin -X POST -d '{"label":"r","roles":["reader"]}' "$BASE/api/v1/tokens")" "201"
READER=$(json_field token)

echo "issuing (RC-04, RC-05)"
new_csr job1
check "issue for generic/cosmos/cat-x" "$(ask "$ISSUER" job1 generic/cosmos/cat-x 600)" "201"
SERIAL=$(json_field serial)
check "the answer has a serial" "$([ ${#SERIAL} -ge 16 ] && echo yes)" "yes"
check "verifies against the bundle as a client cert" "$(openssl verify -CAfile "$WORK/run-ca.pem" -purpose sslclient "$WORK/job1.crt" | grep -c ': OK')" "1"
check "subject set by kontor, not the CSR" "$(openssl x509 -in "$WORK/job1.crt" -noout -subject | grep -c 'run-cert')" "1"
check "the URI names the scope" "$(openssl x509 -in "$WORK/job1.crt" -noout -ext subjectAltName | grep -c 'URI:kontor:run-cert?scope=generic/cosmos/cat-x')" "1"
LIFE=$(( $(date -d "$(openssl x509 -in "$WORK/job1.crt" -noout -enddate | cut -d= -f2)" +%s) - $(date -d "$(openssl x509 -in "$WORK/job1.crt" -noout -startdate | cut -d= -f2)" +%s) ))
check "it lives ttl + 60 s" "$LIFE" "660"
new_csr wide
check "outside the issuer's rights -> 403" "$(ask "$ISSUER" wide generic/other 600)" "403"
check "wider than the issuer's rights -> 403" "$(ask "$ISSUER" wide generic 600)" "403"
check "a reader cannot ask -> 403" "$(ask "$READER" wide generic/cosmos/cat-x 600)" "403"
check "ttl above max_ttl_s -> 400" "$(ask "$ISSUER" wide generic/cosmos/cat-x 1201)" "400"
check "bad scope -> 400" "$(ask "$ISSUER" wide 'generic/../x' 600)" "400"
check "no credentials -> 401" "$(code -X POST -d '{}' "$BASE/api/v1/run-certs")" "401"
# a CSR whose signature does not match its key: the second key's request with the first key's public part swapped in
openssl req -new -key "$WORK/job1.key" -subj "/CN=x" -out "$WORK/forged.csr" 2>/dev/null
python3 - "$WORK/forged.csr" <<'PY'
import sys, base64
p = sys.argv[1]; t = open(p).read().splitlines()
body = base64.b64decode("".join(t[1:-1])); b = bytearray(body); b[-5] ^= 0x01
s = base64.b64encode(bytes(b)).decode()
open(p, "w").write(t[0] + "\n" + "\n".join(s[i:i+64] for i in range(0, len(s), 64)) + "\n" + t[-1] + "\n")
PY
cp "$WORK/job1.key" "$WORK/forged.key"
check "a CSR with a broken signature -> 400" "$(ask "$ISSUER" forged generic/cosmos/cat-x 600)" "400"

echo "using it (RC-06)"
head -c 70000 /dev/urandom > "$WORK/blob.bin"
SHA=$(sha256sum "$WORK/blob.bin" | cut -d' ' -f1)
check "upload in its scope -> 201" "$(with_cert job1 -X PUT -H "X-Checksum-Sha256: $SHA" --data-binary @"$WORK/blob.bin" "$BASE/generic/cosmos/cat-x/out.bin")" "201"
check "upload below its scope -> 201" "$(with_cert job1 -X PUT --data-binary @"$WORK/blob.bin" "$BASE/generic/cosmos/cat-x/deep/out.bin")" "201"
check "read it back in its scope -> 200" "$(with_cert job1 "$BASE/generic/cosmos/cat-x/out.bin")" "200"
check "upload outside its scope -> 403" "$(with_cert job1 -X PUT --data-binary @"$WORK/blob.bin" "$BASE/generic/cosmos/cat-y/out.bin")" "403"
check "upload beside its scope (prefix trick) -> 403" "$(with_cert job1 -X PUT --data-binary @"$WORK/blob.bin" "$BASE/generic/cosmos/cat-xy/out.bin")" "403"
check "delete in its scope -> 403" "$(with_cert job1 -X DELETE "$BASE/generic/cosmos/cat-x/out.bin")" "403"
check "whoami is cert:<serial>" "$(with_cert job1 "$BASE/api/v1/whoami" >/dev/null; json_field name)" "cert:$SERIAL"
new_csr next
python3 -c 'import json,sys; print(json.dumps({"csr": open(sys.argv[1]).read(), "scope": "generic/cosmos/cat-x", "ttl_s": 60}))' "$WORK/next.csr" > "$WORK/req.json"
check "a certificate cannot mint the next one -> 403" "$(with_cert job1 -X POST --data-binary @"$WORK/req.json" "$BASE/api/v1/run-certs")" "403"
check "cannot mint tokens -> 401/403" "$(with_cert job1 -X POST -d '{"label":"x","roles":["reader"]}' "$BASE/api/v1/tokens" | grep -cE '^(401|403)$')" "1"
check "a token in the same request wins" "$(with_cert job1 -H "Authorization: Bearer $READER" -X PUT --data-binary @"$WORK/blob.bin" "$BASE/generic/cosmos/cat-x/r.bin")" "403"
check "without certificate and token: anonymous as before" "$(code -X PUT --data-binary @"$WORK/blob.bin" "$BASE/generic/cosmos/cat-x/anon.bin")" "401"
check "a token without a certificate works as before" "$(admin -X PUT --data-binary @"$WORK/blob.bin" "$BASE/generic/cosmos/cat-x/admin.bin")" "201"
check "a client certificate of another CA fails the handshake" "$(curl -s -o /dev/null -w '%{http_code}' "${CA[@]}" --cert "$CERTS/stranger.crt" --key "$CERTS/stranger.key" "$BASE/api/v1/health")" "000"
cp "$WORK/next.key" "$WORK/selfmade.key"
openssl req -x509 -key "$WORK/selfmade.key" -subj "/CN=kontor-run-ca-1" -days 1 -addext "extendedKeyUsage=clientAuth" -out "$WORK/selfmade.crt" 2>/dev/null
check "a self-made cert that only borrows the CA's name fails the handshake" "$(with_cert selfmade "$BASE/api/v1/health")" "000"

echo "revoking (RC-07)"
check "a reader cannot revoke -> 403" "$(code -H "Authorization: Bearer $READER" -X DELETE "$BASE/api/v1/run-certs/$SERIAL")" "403"
check "unknown serial -> 404" "$(code -H "Authorization: Bearer $ISSUER" -X DELETE "$BASE/api/v1/run-certs/00ff")" "404"
check "the issuer revokes -> 204" "$(code -H "Authorization: Bearer $ISSUER" -X DELETE "$BASE/api/v1/run-certs/$SERIAL")" "204"
check "after revoking: upload -> 401" "$(with_cert job1 -X PUT --data-binary @"$WORK/blob.bin" "$BASE/generic/cosmos/cat-x/late.bin")" "401"
check "after revoking: not even anonymous reads (no caller) -> 401" "$(with_cert job1 "$BASE/api/v1/whoami")" "401"
new_csr job2
check "a second certificate for the same job" "$(ask "$ISSUER" job2 generic/cosmos/cat-x 600)" "201"
SERIAL2=$(json_field serial)

echo "restart keeps CA, record and revocations (RC-02, RC-06)"
CA_BEFORE=$(sha256sum "$DATA/run-ca/ca.crt" | cut -d' ' -f1)
stop_kontor
start_kontor "$YAML_ON" || fail "kontor did not start again"
check "same CA after a restart" "$(sha256sum "$DATA/run-ca/ca.crt" | cut -d' ' -f1)" "$CA_BEFORE"
check "the revoked one stays revoked" "$(with_cert job1 -X PUT --data-binary @"$WORK/blob.bin" "$BASE/generic/cosmos/cat-x/late.bin")" "401"
check "the live one still works" "$(with_cert job2 -X PUT --data-binary @"$WORK/blob.bin" "$BASE/generic/cosmos/cat-x/again.bin")" "201"
check "the record holds both serials" "$(grep -cE "^($SERIAL|$SERIAL2) " "$DATA/run-ca/issued")" "2"
stop_kontor

echo "switched off, and bounds (RC-01, RC-08)"
start_kontor "tls:
  cert_file: tls/server.crt
  key_file: tls/server.key
run_certs:
  enabled: false" || fail "kontor did not start with run_certs off"
check "off -> 409" "$(admin -X POST -d '{}' "$BASE/api/v1/run-certs")" "409"
check "off: the job2 certificate is no caller, the handshake ignores it" "$(with_cert job2 "$BASE/api/v1/health")" "200"
stop_kontor
start_kontor "tls:
  cert_file: tls/server.crt
  key_file: tls/server.key
run_certs:
  max_ttl_s: 5" && fail "started with max_ttl_s 5"
check "max_ttl_s 5 -> exit 2" "${EXIT_RC:-?}" "2"
stop_kontor

echo "── run_certs.sh: $PASSES ok, $FAILS failed ──"
[ "$FAILS" -eq 0 ]
