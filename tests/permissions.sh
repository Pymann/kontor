#!/bin/bash
# End-to-end test of rights per repo and group (doc/spec/permissions.md):
# repos bundling generic, OCI and exodus prefixes, groups (roles with scoped
# actions), role@scope on users and tokens, filtered listings.
#   AIML_BIN=/path/to/aiml tests/permissions.sh
set -u
cd "$(dirname "$0")/.."
AIML_BIN="${AIML_BIN:-aiml}"
if [ -n "${KONTOR_BIN:-}" ]; then KONTOR_RUN=("$KONTOR_BIN"); else KONTOR_RUN=("$AIML_BIN" kontor.aiml --); fi
PORT="${PORT:-18110}"
BASE="http://127.0.0.1:$PORT"
WORK="$(mktemp -d)"
DATA="$WORK/data"; mkdir -p "$DATA"
FAILS=0; PASSES=0
trap 'kill $SRV 2>/dev/null; rm -rf "$WORK"' EXIT
pass() { PASSES=$((PASSES + 1)); echo "  ok   $1"; }
fail() { FAILS=$((FAILS + 1)); echo "  FAIL $1"; }
check() { if [ "$2" = "$3" ]; then pass "$1"; else fail "$1: got '$2' want '$3'"; fi; }
json() { python3 -c "import json,sys; j=json.load(open(sys.argv[1])); print($2)" "$1"; }
sha() { sha256sum "$1" | cut -d' ' -f1; }
ADMIN_TOKEN=$(head -c 32 /dev/urandom | sha256sum | cut -d' ' -f1)
status() { curl -s -o "${OUT:-$WORK/body}" -w '%{http_code}' -H "Authorization: Bearer $ADMIN_TOKEN" "$@"; }
as() { local who="$1"; shift; curl -s -o "${OUT:-$WORK/body}" -w '%{http_code}' -u "$who" "$@"; }
bearer() { local tok="$1"; shift; curl -s -o "${OUT:-$WORK/body}" -w '%{http_code}' -H "Authorization: Bearer $tok" "$@"; }
anon() { curl -s -o "${OUT:-$WORK/body}" -w '%{http_code}' "$@"; }

cat > "$DATA/kontor.yaml" <<'YAML'
auth:
  anonymous: reader@public
roles:
  team-aiml: [read@aiml, write@aiml, delete@aiml]
repos:
  aiml: {}
  kunde-x: [generic/releases/x, oci/kunde/x]
YAML

KONTOR_ADMIN_TOKEN="$ADMIN_TOKEN" "${KONTOR_RUN[@]}" "$PORT" "$DATA" > "$WORK/server.log" 2>&1 &
SRV=$!
for _ in $(seq $((${STARTUP_WAIT:-20} * 5))); do curl -s -o /dev/null "$BASE/api/health" && break; sleep 0.2; done
check "health" "$(status "$BASE/api/health")" "200"

echo "seed (admin)"
for f in aiml/v1/a.tgz aiml/v2/b.tgz cosmos/c.tgz releases/x/1.0/x.zip releases/y/y.zip public/readme.txt aimlx/z.bin; do
  check "PUT generic/$f" "$(status -X PUT --data-binary "$f" "$BASE/generic/$f")" "201"
done
printf '{"name":"aiml","version":"1.0","dependencies":[],"apt_packages":[]}' > "$WORK/aiml.json"
printf '{"name":"cosmos","version":"1.0","dependencies":[],"apt_packages":[]}' > "$WORK/cosmos.json"
check "exodus aiml manifest" "$(status -X PUT --data-binary @"$WORK/aiml.json" "$BASE/exodus/aiml/1.0/exodus.json")" "201"
check "exodus cosmos manifest" "$(status -X PUT --data-binary @"$WORK/cosmos.json" "$BASE/exodus/cosmos/1.0/exodus.json")" "201"

echo "users and groups"
check "create dev (group team-aiml)" "$(status -X POST -d '{"name":"dev","password":"dev-pass-1","roles":["team-aiml"]}' "$BASE/api/v1/users")" "201"
check "create kunde (reader@kunde-x)" "$(status -X POST -d '{"name":"kunde","password":"kunde-pass","roles":["reader@kunde-x"]}' "$BASE/api/v1/users")" "201"
check "create nightly (writer@generic/aiml/nightly)" "$(status -X POST -d '{"name":"nightly","password":"night-pass","roles":["writer@generic/aiml/nightly"]}' "$BASE/api/v1/users")" "201"
check "unknown scope area -> 400" "$(status -X POST -d '{"name":"bad","password":"bad-pass-1","roles":["reader@etc/x"]}' "$BASE/api/v1/users")" "400"
check "whoami scoped" "$(as dev:dev-pass-1 "$BASE/api/v1/whoami" > /dev/null; json "$WORK/body" "(j['rights'], j['scoped'])")" "([], ['read@aiml', 'write@aiml', 'delete@aiml'])"

echo "generic"
check "dev reads generic/aiml" "$(OUT=/dev/null as dev:dev-pass-1 "$BASE/generic/aiml/v1/a.tgz")" "200"
check "dev writes generic/aiml" "$(as dev:dev-pass-1 -X PUT --data-binary new "$BASE/generic/aiml/v3/c.tgz")" "201"
check "dev cannot write generic/cosmos" "$(as dev:dev-pass-1 -X PUT --data-binary new "$BASE/generic/cosmos/d.tgz")" "403"
check "403 names the resource" "$(json "$WORK/body" "j['error']")" "requires the 'write' right on generic/cosmos/d.tgz"
check "dev cannot read generic/cosmos" "$(as dev:dev-pass-1 "$BASE/generic/cosmos/c.tgz")" "403"
check "path boundary: not generic/aimlx" "$(as dev:dev-pass-1 "$BASE/generic/aimlx/z.bin")" "403"
check "dev deletes in aiml" "$(as dev:dev-pass-1 -X DELETE "$BASE/generic/aiml/v3/c.tgz")" "204"
check "kunde reads releases/x" "$(OUT=/dev/null as kunde:kunde-pass "$BASE/generic/releases/x/1.0/x.zip")" "200"
check "kunde HEAD releases/x" "$(as kunde:kunde-pass -I "$BASE/generic/releases/x/1.0/x.zip")" "200"
check "kunde cannot read releases/y" "$(as kunde:kunde-pass "$BASE/generic/releases/y/y.zip")" "403"
check "kunde cannot write" "$(as kunde:kunde-pass -X PUT --data-binary no "$BASE/generic/releases/x/2.0/x.zip")" "403"
check "nightly writes below its prefix" "$(as nightly:night-pass -X PUT --data-binary n "$BASE/generic/aiml/nightly/n1.tgz")" "201"
check "nightly not above it" "$(as nightly:night-pass -X PUT --data-binary n "$BASE/generic/aiml/v9/n.tgz")" "403"

echo "listings"
check "kunde lists root" "$(as kunde:kunde-pass "$BASE/api/v1/list/generic" > /dev/null; json "$WORK/body" "(j['items'], j['dirs'])")" "([], ['releases'])"
check "kunde lists releases" "$(as kunde:kunde-pass "$BASE/api/v1/list/generic?prefix=releases" > /dev/null; json "$WORK/body" "j['dirs']")" "['releases/x']"
check "kunde lists recursively" "$(as kunde:kunde-pass "$BASE/api/v1/list/generic?recursive=1" > /dev/null; json "$WORK/body" "[i['path'] for i in j['items']]")" "['releases/x/1.0/x.zip']"
check "kunde dir URL" "$(as kunde:kunde-pass "$BASE/generic/releases/" > /dev/null; json "$WORK/body" "j['dirs']")" "['releases/x']"
check "kunde catalog (web UI)" "$(as kunde:kunde-pass "$BASE/api/v1/catalog/generic?prefix=releases" > /dev/null; json "$WORK/body" "j['dirs']")" "['x']"
check "dev lists aiml fully" "$(as dev:dev-pass-1 "$BASE/api/v1/list/generic?prefix=aiml&recursive=1" > /dev/null; json "$WORK/body" "[i['path'] for i in j['items']]")" "['aiml/nightly/n1.tgz', 'aiml/v1/a.tgz', 'aiml/v2/b.tgz']"
check "admin lists everything" "$(status "$BASE/api/v1/list/generic" > /dev/null; json "$WORK/body" "j['dirs']")" "['aiml', 'aimlx', 'cosmos', 'public', 'releases']"
check "global overview needs global read" "$(as kunde:kunde-pass "$BASE/api/v1/graph")" "403"

echo "anonymous: reader@public"
check "anonymous reads public" "$(OUT=/dev/null anon "$BASE/generic/public/readme.txt")" "200"
check "anonymous not elsewhere" "$(anon "$BASE/generic/aiml/v1/a.tgz")" "401"

echo "exodus"
check "dev reads exodus/aiml" "$(OUT=/dev/null as dev:dev-pass-1 "$BASE/exodus/aiml/1.0/exodus.json")" "200"
check "dev cannot read exodus/cosmos" "$(as dev:dev-pass-1 "$BASE/exodus/cosmos/1.0/exodus.json")" "403"
check "dev lists aiml versions" "$(OUT=/dev/null as dev:dev-pass-1 "$BASE/api/v1/list/exodus/aiml")" "200"
check "dev cannot list cosmos versions" "$(as dev:dev-pass-1 "$BASE/api/v1/list/exodus/cosmos")" "403"
printf '{"name":"aiml","version":"1.1","dependencies":[],"apt_packages":[]}' > "$WORK/aiml11.json"
check "dev publishes aiml 1.1" "$(as dev:dev-pass-1 -X PUT --data-binary @"$WORK/aiml11.json" "$BASE/exodus/aiml/1.1/exodus.json")" "201"
check "dev package aiml 1.1" "$(as dev:dev-pass-1 -X PUT --data-binary pkg "$BASE/exodus/aiml/1.1/package")" "201"
check "overwrite still needs global admin" "$(as dev:dev-pass-1 -X PUT --data-binary pkg2 "$BASE/exodus/aiml/1.1/package")" "409"

echo "oci"
printf 'layer\n' > "$WORK/l1"; DL="sha256:$(sha "$WORK/l1")"
printf '{}' > "$WORK/cfg"; DC="sha256:$(sha "$WORK/cfg")"
MT="application/vnd.oci.image.manifest.v1+json"
python3 - "$WORK/m.json" "$DC" "$DL" <<'PY'
import json, sys
m = {"schemaVersion": 2, "mediaType": "application/vnd.oci.image.manifest.v1+json",
     "config": {"mediaType": "application/vnd.oci.image.config.v1+json", "digest": sys.argv[2], "size": 2},
     "layers": [{"mediaType": "application/vnd.oci.image.layer.v1.tar", "digest": sys.argv[3], "size": 6}]}
open(sys.argv[1], "w").write(json.dumps(m))
PY
check "dev pushes layer to oci aiml" "$(as dev:dev-pass-1 -X POST --data-binary @"$WORK/l1" "$BASE/v2/aiml/tools/blobs/uploads/?digest=$DL")" "201"
check "dev pushes config" "$(as dev:dev-pass-1 -X POST --data-binary @"$WORK/cfg" "$BASE/v2/aiml/tools/blobs/uploads/?digest=$DC")" "201"
check "dev pushes manifest" "$(as dev:dev-pass-1 -X PUT -H "Content-Type: $MT" --data-binary @"$WORK/m.json" "$BASE/v2/aiml/tools/manifests/1.0")" "201"
check "dev cannot push to oci cosmos" "$(as dev:dev-pass-1 -X POST "$BASE/v2/cosmos/img/blobs/uploads/")" "403"
check "dev pulls manifest" "$(OUT=/dev/null as dev:dev-pass-1 "$BASE/v2/aiml/tools/manifests/1.0")" "200"
check "dev pulls layer" "$(OUT=/dev/null as dev:dev-pass-1 "$BASE/v2/aiml/tools/blobs/$DL")" "200"
printf 'secret layer\n' > "$WORK/s1"; DS="sha256:$(sha "$WORK/s1")"
check "admin pushes to cosmos" "$(status -X POST --data-binary @"$WORK/s1" "$BASE/v2/cosmos/img/blobs/uploads/?digest=$DS")" "201"
check "foreign blob through own repo -> 404" "$(as dev:dev-pass-1 "$BASE/v2/aiml/tools/blobs/$DS")" "404"
check "generic blob through oci -> 404" "$(as dev:dev-pass-1 "$BASE/v2/aiml/tools/blobs/sha256:$(printf 'cosmos/c.tgz' | sha256sum | cut -d' ' -f1)")" "404"
check "oci catalog needs global read" "$(as dev:dev-pass-1 "$BASE/v2/_catalog")" "403"
check "kunde pulls nothing from oci aiml" "$(as kunde:kunde-pass "$BASE/v2/aiml/tools/manifests/1.0")" "403"

echo "tokens"
check "dev mints writer@generic/aiml" "$(as dev:dev-pass-1 -X POST -d '{"label":"ci","roles":["writer@generic/aiml"]}' "$BASE/api/v1/tokens")" "201"
TOK=$(json "$WORK/body" "j['token']")
check "token writes generic/aiml" "$(bearer "$TOK" -X PUT --data-binary t "$BASE/generic/aiml/ci/t.bin")" "201"
check "token not oci/aiml" "$(bearer "$TOK" -X POST "$BASE/v2/aiml/tools/blobs/uploads/")" "403"
check "dev cannot mint writer@cosmos" "$(as dev:dev-pass-1 -X POST -d '{"label":"x","roles":["writer@cosmos"]}' "$BASE/api/v1/tokens")" "403"
check "dev cannot mint global reader" "$(as dev:dev-pass-1 -X POST -d '{"label":"x","roles":["reader"]}' "$BASE/api/v1/tokens")" "403"
check "dev mints maintainer@aiml (holds all three)" "$(as dev:dev-pass-1 -X POST -d '{"label":"x","roles":["maintainer@aiml"]}' "$BASE/api/v1/tokens")" "201"
check "global writer token unchanged" "$(status -X POST -d '{"label":"cosmos-ci","roles":["writer"]}' "$BASE/api/v1/tokens")" "201"
GTOK=$(json "$WORK/body" "j['token']")
check "global writer writes anywhere" "$(bearer "$GTOK" -X PUT --data-binary g "$BASE/generic/cosmos/e.tgz")" "201"
check "global writer reads foreign blobs" "$(OUT=/dev/null bearer "$GTOK" "$BASE/v2/cosmos/img/blobs/$DS")" "200"

echo "settings: repos and groups at run time"
check "settings shows repos" "$(status "$BASE/api/v1/settings" > /dev/null; json "$WORK/body" "sorted(j['repos'])")" "['aiml', 'kunde-x']"
check "add repo cosmos + group" "$(status -X PUT -d '{"repos":{"cosmos":["generic/cosmos","oci/cosmos"]},"roles":{"team-cosmos":["read@cosmos","write@cosmos"]}}' "$BASE/api/v1/settings")" "200"
check "bad repo prefix -> 400" "$(status -X PUT -d '{"repos":{"x":["etc/x"]}}' "$BASE/api/v1/settings")" "400"
check "bad scoped action -> 400" "$(status -X PUT -d '{"roles":{"y":["admin@cosmos"]}}' "$BASE/api/v1/settings")" "400"
check "create ops (team-cosmos)" "$(status -X POST -d '{"name":"ops","password":"ops-pass-1","roles":["team-cosmos"]}' "$BASE/api/v1/users")" "201"
check "ops writes generic/cosmos" "$(as ops:ops-pass-1 -X PUT --data-binary o "$BASE/generic/cosmos/o.tgz")" "201"
check "ops not exodus/cosmos (not in repo)" "$(as ops:ops-pass-1 "$BASE/exodus/cosmos/1.0/exodus.json")" "403"
check "group in use cannot go" "$(status -X PUT -d '{"roles":{}}' "$BASE/api/v1/settings")" "409"

echo "permissions: $PASSES passed, $FAILS failed"
exit $FAILS
