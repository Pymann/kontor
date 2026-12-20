#!/bin/bash
# FW-102: starts kontor on a scratch data dir with the admin "ops", a
# published project and a generic file, then runs tests/ui_logic.aiml (the
# UI's api/store layer, natively) against it.
#   AIML_BIN=/path/to/aiml tests/ui_logic.sh        (or KONTOR_BIN=./kontor)
set -u
cd "$(dirname "$0")/.."
AIML_BIN="${AIML_BIN:-aiml}"
if [ -n "${KONTOR_BIN:-}" ]; then KONTOR_RUN=("$KONTOR_BIN"); else KONTOR_RUN=("$AIML_BIN" kontor.aiml --); fi
PORT="${PORT:-18097}"
BASE="http://127.0.0.1:$PORT"
WORK="$(mktemp -d)"
SRV=""
trap 'kill $SRV 2>/dev/null; rm -rf "$WORK"' EXIT
ADMIN_TOKEN=$(head -c 32 /dev/urandom | sha256sum | cut -d' ' -f1)
adm() { curl -s -o /dev/null -w '%{http_code}' -H "Authorization: Bearer $ADMIN_TOKEN" "$@"; }

KONTOR_ADMIN_TOKEN="$ADMIN_TOKEN" "${KONTOR_RUN[@]}" "$PORT" "$WORK/data" > "$WORK/server.log" 2>&1 &
SRV=$!
for _ in $(seq $((${STARTUP_WAIT:-20} * 5))); do curl -s -o /dev/null "$BASE/api/health" && break; sleep 0.2; done
curl -s -o /dev/null "$BASE/api/health" || { echo "FAIL server did not start"; tail -20 "$WORK/server.log"; exit 1; }

setup() { [ "$2" = "$3" ] || { echo "FAIL setup $1: got $2 want $3"; exit 1; }; }
setup "admin ops" "$(adm -X POST -d '{"name":"ops","password":"ops-password-1","roles":["admin"]}' "$BASE/api/v1/users")" 201
for v in 1.0.0 1.10.0; do
    printf '{"$schema":"exodus.project.config-1.0","name":"lib-a","version":"%s","dependencies":[],"apt_packages":[]}' "$v" > "$WORK/m.json"
    setup "manifest $v" "$(adm -X PUT --data-binary @"$WORK/m.json" "$BASE/exodus/lib-a/$v/exodus.json")" 201
    setup "package $v" "$(adm -X PUT --data-binary "build $v" "$BASE/exodus/lib-a/$v/package")" 201
done
setup "generic file" "$(adm -X PUT --data-binary 'hello' "$BASE/generic/ci/a.txt")" 201
# one container image of two layers, tagged like CI does
sha() { sha256sum "$1" | cut -d' ' -f1; }
printf '{}' > "$WORK/config"; head -c 2048 /dev/zero > "$WORK/libs"; printf 'prog' > "$WORK/prog"
for b in config libs prog; do
    setup "blob $b" "$(adm -X POST -H 'Content-Type: application/octet-stream' --data-binary @"$WORK/$b" "$BASE/v2/tool/blobs/uploads/?digest=sha256:$(sha "$WORK/$b")")" 201
done
printf '{"schemaVersion":2,"config":{"mediaType":"application/vnd.oci.image.config.v1+json","digest":"sha256:%s","size":2},"layers":[{"digest":"sha256:%s","size":2048,"annotations":{"org.opencontainers.image.title":"libs"}},{"digest":"sha256:%s","size":4}]}' \
    "$(sha "$WORK/config")" "$(sha "$WORK/libs")" "$(sha "$WORK/prog")" > "$WORK/image.json"
for t in 0583b627dc8550dbb6e97623e1337f1d128b912d v1.9.0 v1.10.0; do
    setup "image $t" "$(adm -X PUT -H 'Content-Type: application/vnd.oci.image.manifest.v1+json' --data-binary @"$WORK/image.json" "$BASE/v2/tool/manifests/$t")" 201
done

echo "ui logic (FW-102)"
"$AIML_BIN" tests/ui_logic.aiml --asset-roots=ui/assets -- "$BASE" 2>&1 | grep -v WARNING
exit "${PIPESTATUS[0]}"
