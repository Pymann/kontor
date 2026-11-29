#!/bin/bash
# End-to-end test of kontor as license server and of the package
# lib/license (doc/spec/licensing.md): the example tool
# examples/license-demo imports @kontor/lib/license/license.aiml and is run
# against a kontor — with a valid key, from its cached lease while kontor is
# down, revoked, over the machine limit, with the clock set back, without a key.
#   AIML_BIN=/path/to/aiml tests/license.sh        (or KONTOR_BIN=./kontor)
# DEMO_BIN=<built license-demo> runs that binary instead of the JIT.
set -u
cd "$(dirname "$0")/.."
ROOT="$(pwd)"
AIML_BIN="${AIML_BIN:-aiml}"
if [ -n "${KONTOR_BIN:-}" ]; then KONTOR_RUN=("$KONTOR_BIN"); else KONTOR_RUN=("$AIML_BIN" kontor.aiml --); fi
PORT="${PORT:-18099}"
BASE="http://127.0.0.1:$PORT"
WORK="$(mktemp -d)"
FAILS=0
PASSES=0
SRV=""
trap 'kill $SRV 2>/dev/null; rm -rf "$WORK"' EXIT

pass() { PASSES=$((PASSES + 1)); echo "  ok   $1"; }
fail() { FAILS=$((FAILS + 1)); echo "  FAIL $1"; }
check() { if [ "$2" = "$3" ]; then pass "$1"; else fail "$1: got '$2' want '$3'"; fi; }
json() { python3 -c "import json,sys; j=json.load(open(sys.argv[1])); print($2)" "$1" 2>/dev/null; }
ADMIN_TOKEN=$(head -c 32 /dev/urandom | sha256sum | cut -d' ' -f1)
status() { curl -s -o "${OUT:-$WORK/body}" -w '%{http_code}' -H "Authorization: Bearer $ADMIN_TOKEN" "$@"; }

start_kontor() {
    KONTOR_ADMIN_TOKEN="$ADMIN_TOKEN" "${KONTOR_RUN[@]}" "$PORT" "$WORK/data" >> "$WORK/server.log" 2>&1 &
    SRV=$!
    for _ in $(seq $((${STARTUP_WAIT:-20} * 5))); do curl -s -o /dev/null "$BASE/api/health" && break; sleep 0.2; done
    curl -s -o /dev/null "$BASE/api/health" || { echo "FAIL server did not start"; tail -20 "$WORK/server.log"; exit 1; }
}
stop_kontor() { kill "$SRV" 2>/dev/null; wait "$SRV" 2>/dev/null; SRV=""; }

# The demo finds @kontor through a package table that points at this checkout
# (aiml spec/21 §3.1) -- what `aiml venv install kontor` writes into a venv.
printf '{ "packages": { "kontor": { "path": "%s", "version": "0.1.0" } } }\n' "$ROOT" > "$WORK/aiml.packages.json"
demo() {
    if [ -n "${DEMO_BIN:-}" ]; then
        "$DEMO_BIN" > "$WORK/demo.out" 2> "$WORK/demo.err"
    else
        AIML_PACKAGES="$WORK/aiml.packages.json" "$AIML_BIN" examples/license-demo/license_demo.aiml \
            > "$WORK/demo.out" 2> "$WORK/demo.err"
    fi
    echo $?
}
reason() { grep -o '\[[a-z_]*\]' "$WORK/demo.err" | tail -1; }

# LIC-30: what only licenses may download.
mkdir -p "$WORK/data"
cat > "$WORK/data/kontor.yaml" <<'YAML'
licensing:
  products:
    license-demo: ["generic/releases/license-demo/**", "exodus/license-demo/*"]
YAML
start_kontor

echo "LIC-10: public key and administration"
check "public key open" "$(curl -s -o "$WORK/pub.json" -w '%{http_code}' "$BASE/api/v1/license/public-key")" "200"
PUB=$(json "$WORK/pub.json" "j['public_key']")
check "public key is 32 bytes base64url" "${#PUB}" "43"
check "same key again" "$(curl -s "$BASE/api/v1/license/public-key" | python3 -c "import json,sys; print(json.load(sys.stdin)['public_key'])")" "$PUB"
check "create needs admin" "$(curl -s -o /dev/null -w '%{http_code}' -X POST -d '{}' "$BASE/api/v1/licenses")" "401"
check "bad plan" "$(status -X POST -d '{"customer":"X","plan":"lifetime","products":["license-demo"]}' "$BASE/api/v1/licenses")" "400"
check "no products" "$(status -X POST -d '{"customer":"X","plan":"trial"}' "$BASE/api/v1/licenses")" "400"
OUT="$WORK/trial.json" status -X POST -d '{"customer":"Beispiel GmbH","contact":"it@beispiel.example","plan":"trial","products":["license-demo"],"max_machines":1}' "$BASE/api/v1/licenses" > "$WORK/code"
check "create trial" "$(cat "$WORK/code")" "201"
LIC=$(json "$WORK/trial.json" "j['license']['id']")
KEY=$(json "$WORK/trial.json" "j['key']")
check "trial: 30 days" "$(json "$WORK/trial.json" "j['license']['days_left']")" "30"
check "trial: leases of 1 day" "$(json "$WORK/trial.json" "j['license']['lease_days']")" "1"
check "trial: active" "$(json "$WORK/trial.json" "j['license']['state']")" "active"
check "key format" "${KEY:0:3}${#KEY}" "kl_67"
check "key not on disk" "$(grep -rl -- "$KEY" "$WORK/data" | wc -l)" "0"
check "list" "$(status "$BASE/api/v1/licenses")" "200"
check "list: one license" "$(json "$WORK/body" "len(j['licenses'])")" "1"
check "get" "$(status "$BASE/api/v1/licenses/$LIC")" "200"
check "get unknown" "$(status "$BASE/api/v1/licenses/lic-nothere")" "404"

echo "LIC-20: the check endpoint"
MACHINE=$(printf 'm1' | sha256sum | cut -d' ' -f1)
check "unknown key" "$(curl -s -o "$WORK/c.json" -w '%{http_code}' -X POST -H "Authorization: Bearer kl_$(printf 'x%.0s' $(seq 64))" -d "{\"product\":\"license-demo\",\"machine\":\"$MACHINE\"}" "$BASE/api/v1/license/check")" "401"
check "unknown key: code" "$(json "$WORK/c.json" "j['code']")" "license_missing"
check "other product" "$(curl -s -o "$WORK/c.json" -w '%{http_code}' -X POST -H "Authorization: Bearer $KEY" -d "{\"product\":\"cosmos\",\"machine\":\"$MACHINE\"}" "$BASE/api/v1/license/check")" "403"
check "other product: code" "$(json "$WORK/c.json" "j['code']")" "wrong_product"
check "bad machine" "$(curl -s -o /dev/null -w '%{http_code}' -X POST -H "Authorization: Bearer $KEY" -d '{"product":"license-demo","machine":"../x"}' "$BASE/api/v1/license/check")" "400"

echo "LIC-30: the demo tool with a valid key"
export LICENSE_DEMO_SERVER="$BASE" LICENSE_DEMO_PUBLIC_KEY="$PUB" KONTOR_LICENSE_DIR="$WORK/cache"
export LICENSE_DEMO_MACHINE="$MACHINE"
unset KONTOR_LICENSE_KEY
check "no key: exit 3" "$(demo)" "3"
check "no key: reason" "$(reason)" "[no_key]"
export KONTOR_LICENSE_KEY="$KEY"
check "licensed: exit 0" "$(demo)" "0"
check "licensed: customer shown" "$(grep -c 'licensed to Beispiel GmbH (trial' "$WORK/demo.out")" "1"
check "licensed: from the server" "$(grep -c '(server)' "$WORK/demo.out")" "1"
check "lease cached" "$(test -s "$WORK/cache/license-demo.lease" && echo yes)" "yes"
status "$BASE/api/v1/licenses/$LIC" > /dev/null
check "machine counted" "$(json "$WORK/body" "j['machines']")" "1"

echo "LIC-40: a forged lease is refused"
cp "$WORK/cache/license-demo.lease" "$WORK/lease.good"
python3 - "$WORK/cache/license-demo.lease" <<'EOF'
import base64, json, sys
path = sys.argv[1]
payload_b64, sig = open(path).read().strip().split(".")
pad = "=" * (-len(payload_b64) % 4)
payload = json.loads(base64.urlsafe_b64decode(payload_b64 + pad))
payload["valid_until_ms"] += 10 * 365 * 86400000
forged = base64.urlsafe_b64encode(json.dumps(payload, separators=(",", ":")).encode()).decode().rstrip("=")
open(path, "w").write(forged + "." + sig)
EOF
stop_kontor
check "forged lease, server down: exit 3" "$(demo)" "3"
check "forged lease: unreachable" "$(reason)" "[unreachable]"

echo "LIC-50: kontor down -- the cached lease carries on"
cp "$WORK/lease.good" "$WORK/cache/license-demo.lease"
check "offline: exit 0" "$(demo)" "0"
check "offline: from the cache" "$(grep -c '(cache)' "$WORK/demo.out")" "1"
python3 -c "import time; print(int(time.time()*1000) + 3*86400000)" > "$WORK/cache/license-demo.seen"
check "clock set back: exit 3" "$(demo)" "3"
check "clock set back: reason" "$(reason)" "[clock]"
rm -f "$WORK/cache/license-demo.seen"
check "other machine, offline: exit 3" "$(LICENSE_DEMO_MACHINE=$(printf 'm2' | sha256sum | cut -d' ' -f1) demo)" "3"
start_kontor

echo "LIC-60: machine limit"
check "second machine: exit 3" "$(KONTOR_LICENSE_DIR="$WORK/cache2" LICENSE_DEMO_MACHINE=$(printf 'm2' | sha256sum | cut -d' ' -f1) demo)" "3"
check "second machine: reason" "$(reason)" "[limit_reached]"

echo "LIC-70: revoke and extend"
check "extend" "$(status -X POST -d '{"days":335}' "$BASE/api/v1/licenses/$LIC/extend")" "200"
check "extended to 365 days" "$(json "$WORK/body" "j['days_left']")" "365"
check "revoke" "$(status -X POST "$BASE/api/v1/licenses/$LIC/revoke")" "200"
check "revoked state" "$(json "$WORK/body" "j['state']")" "revoked"
check "revoked: cached lease still young, exit 0" "$(demo)" "0"
rm -f "$WORK/cache/license-demo.lease"
check "revoked, asks the server: exit 3" "$(demo)" "3"
check "revoked: reason" "$(reason)" "[license_revoked]"

echo "LIC-80: an annual license for a second customer"
OUT="$WORK/annual.json" status -X POST -d '{"customer":"Zweite AG","plan":"annual","products":["license-demo","cosmos"]}' "$BASE/api/v1/licenses" > "$WORK/code"
check "create annual" "$(cat "$WORK/code")" "201"
check "annual: 365 days" "$(json "$WORK/annual.json" "j['license']['days_left']")" "365"
check "annual: leases of 7 days" "$(json "$WORK/annual.json" "j['license']['lease_days']")" "7"
export KONTOR_LICENSE_KEY="$(json "$WORK/annual.json" "j['key']")"
check "annual: exit 0" "$(demo)" "0"
check "annual: customer shown" "$(grep -c 'licensed to Zweite AG (annual' "$WORK/demo.out")" "1"

echo "LIC-90: downloads only with a license"
ANNUAL_KEY="$KONTOR_LICENSE_KEY"
code() { curl -s -o "$WORK/dl" -w '%{http_code}' "$@"; }
printf 'release bytes' > "$WORK/rel.bin"
check "publish (admin)" "$(status -X PUT --data-binary @"$WORK/rel.bin" "$BASE/generic/releases/license-demo/1.0.0/demo.tar")" "201"
check "publish free file" "$(status -X PUT --data-binary @"$WORK/rel.bin" "$BASE/generic/free/readme.txt")" "201"
check "anonymous: 401" "$(code "$BASE/generic/releases/license-demo/1.0.0/demo.tar")" "401"
check "anonymous: license_required" "$(json "$WORK/dl" "j['code']")" "license_required"
check "annual key: 200" "$(code -H "Authorization: Bearer $ANNUAL_KEY" "$BASE/generic/releases/license-demo/1.0.0/demo.tar")" "200"
check "annual key: the bytes" "$(cat "$WORK/dl")" "release bytes"
check "revoked key: 403" "$(code -H "Authorization: Bearer $KEY" "$BASE/generic/releases/license-demo/1.0.0/demo.tar")" "403"
check "revoked key: code" "$(json "$WORK/dl" "j['code']")" "license_revoked"
check "unknown key: 401" "$(code -H "Authorization: Bearer kl_$(printf '0%.0s' $(seq 64))" "$BASE/generic/releases/license-demo/1.0.0/demo.tar")" "401"
check "admin: 200" "$(status "$BASE/generic/releases/license-demo/1.0.0/demo.tar")" "200"
check "free file, anonymous: 200" "$(code "$BASE/generic/free/readme.txt")" "200"
check "free file, license key: 200" "$(code -H "Authorization: Bearer $ANNUAL_KEY" "$BASE/generic/free/readme.txt")" "200"
check "key reads the catalog" "$(code -H "Authorization: Bearer $ANNUAL_KEY" "$BASE/api/v1/graph")" "200"
printf '{"name":"license-demo","version":"1.0.0"}' > "$WORK/manifest.json"
check "exodus manifest (admin)" "$(status -X PUT --data-binary @"$WORK/manifest.json" "$BASE/exodus/license-demo/1.0.0/exodus.json")" "201"
check "exodus package (admin)" "$(status -X PUT --data-binary @"$WORK/rel.bin" "$BASE/exodus/license-demo/1.0.0/package")" "201"
check "package, anonymous: 401" "$(code "$BASE/exodus/license-demo/1.0.0/package")" "401"
check "package, annual key: 200" "$(code -H "Authorization: Bearer $ANNUAL_KEY" "$BASE/exodus/license-demo/1.0.0/package")" "200"
check "manifest, anonymous: 200" "$(code "$BASE/exodus/license-demo/1.0.0/exodus.json")" "200"
OUT="$WORK/other.json" status -X POST -d '{"customer":"Dritte KG","plan":"trial","products":["cosmos"]}' "$BASE/api/v1/licenses" > /dev/null
check "key for another product: 403" "$(code -H "Authorization: Bearer $(json "$WORK/other.json" "j['key']")" "$BASE/exodus/license-demo/1.0.0/package")" "403"
check "another product: code" "$(json "$WORK/dl" "j['code']")" "wrong_product"

echo "license: $PASSES passed, $FAILS failed"
[ "$FAILS" -eq 0 ] || { tail -20 "$WORK/server.log"; cat "$WORK/demo.err"; }
exit "$FAILS"
