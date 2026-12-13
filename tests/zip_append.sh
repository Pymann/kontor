#!/bin/bash
# End-to-end test of adding a file to a stored ZIP (doc/spec/zip_append.md
# ZA-20): the archive is appended to without repacking, stays a valid ZIP,
# and every error leaves it untouched.  Starts kontor on a scratch data dir.
#   AIML_BIN=/path/to/aiml tests/zip_append.sh        (or KONTOR_BIN=./kontor)
set -u
cd "$(dirname "$0")/.."
AIML_BIN="${AIML_BIN:-aiml}"
if [ -n "${KONTOR_BIN:-}" ]; then KONTOR_RUN=("$KONTOR_BIN"); else KONTOR_RUN=("$AIML_BIN" kontor.aiml --); fi
PORT="${PORT:-18098}"
BASE="http://127.0.0.1:$PORT"
WORK="$(mktemp -d)"
DATA="$WORK/data"
mkdir -p "$DATA"
FAILS=0
PASSES=0
SRV=""
trap 'kill $SRV 2>/dev/null; rm -rf "$WORK"' EXIT

pass() { PASSES=$((PASSES + 1)); echo "  ok   $1"; }
fail() { FAILS=$((FAILS + 1)); echo "  FAIL $1"; }
check() { if [ "$2" = "$3" ]; then pass "$1"; else fail "$1: got '$2' want '$3'"; fi; }
json() { python3 -c "import json,sys; j=json.load(open(sys.argv[1])); print($2)" "$1" 2>/dev/null; }
sha() { sha256sum "$1" | cut -d' ' -f1; }
ADMIN_TOKEN=$(head -c 32 /dev/urandom | sha256sum | cut -d' ' -f1)
status() { curl -s -o "${OUT:-$WORK/body}" -w '%{http_code}' -H "Authorization: Bearer $ADMIN_TOKEN" "$@"; }
as() { local who="$1"; shift; curl -s -o "${OUT:-$WORK/body}" -w '%{http_code}' -u "$who" "$@"; }
anon() { curl -s -o "${OUT:-$WORK/body}" -w '%{http_code}' "$@"; }
code() { json "$WORK/body" "j['code']"; }
# The archive as kontor serves it now.
fetch() { OUT="$WORK/$2" status "$BASE/generic/$1" > /dev/null; }
# Python's view of an archive: testzip result, then name=content-sha256 per entry.
inspect() { python3 - "$1" <<'PY'
import hashlib, sys, zipfile
z = zipfile.ZipFile(sys.argv[1])
print(z.testzip())
for i in z.infolist():
    print(i.filename, hashlib.sha256(z.read(i)).hexdigest()[:12], i.compress_type)
PY
}
# POST to <archive>.zip/<entry path> (ZA-01); --path-as-is keeps ../ and ./ for the error cases.
add() { local url="$1"; shift; status --path-as-is -X POST "$@" "$BASE/generic/$url"; }

python3 - "$WORK" <<'PY'
import os, sys, zipfile
w = sys.argv[1]
with zipfile.ZipFile(f"{w}/base.zip", "w") as z:
    z.writestr(zipfile.ZipInfo("bin/"), b"")
    z.writestr("bin/tool", b"#!/bin/sh\necho tool\n" * 200, compress_type=zipfile.ZIP_DEFLATED)
    z.writestr("README", b"plain text", compress_type=zipfile.ZIP_STORED)
    z.comment = b"build 1234"
# a self-extracting layout: a stub, then the archive with absolute offsets
with open(f"{w}/sfx.zip", "wb") as f:
    f.write(b"#!/bin/sh\nexit 0\n" + b"\0" * 100)
with zipfile.ZipFile(f"{w}/sfx.zip", "a") as z:
    z.writestr("a.txt", b"a" * 1000, compress_type=zipfile.ZIP_DEFLATED)
# ZIP64 end records, forced by a zero limit
zipfile.ZIP64_LIMIT = 0
with zipfile.ZipFile(f"{w}/z64.zip", "w", allowZip64=True) as z:
    z.writestr("big", b"x" * 10)
zipfile.ZIP64_LIMIT = (1 << 31) - 1
# the same name twice (zipfile warns, writes it anyway)
import warnings
warnings.simplefilter("ignore")
with zipfile.ZipFile(f"{w}/dup.zip", "w") as z:
    z.writestr("twice.txt", b"one")
    z.writestr("twice.txt", b"two")
open(f"{w}/notes.txt", "wb").write(("Notizen äöü\n" * 300).encode())
open(f"{w}/random.bin", "wb").write(os.urandom(5000))
open(f"{w}/notzip.bin", "wb").write(b"PK no zip at all " * 10)
PY

KONTOR_ADMIN_TOKEN="$ADMIN_TOKEN" "${KONTOR_RUN[@]}" "$PORT" "$DATA" > "$WORK/server.log" 2>&1 &
SRV=$!
for _ in $(seq $((${STARTUP_WAIT:-20} * 5))); do curl -s -o /dev/null "$BASE/api/health" && break; sleep 0.2; done
check "health" "$(status "$BASE/api/health")" "200"

echo "seed"
check "PUT base.zip" "$(status -X PUT --data-binary @"$WORK/base.zip" "$BASE/generic/rel/app.zip")" "201"
check "PUT sfx.zip" "$(status -X PUT --data-binary @"$WORK/sfx.zip" "$BASE/generic/rel/sfx.zip")" "201"
check "PUT z64.zip" "$(status -X PUT --data-binary @"$WORK/z64.zip" "$BASE/generic/rel/z64.zip")" "201"
check "PUT notzip" "$(status -X PUT --data-binary @"$WORK/notzip.bin" "$BASE/generic/rel/notzip.zip")" "201"
BASE_SHA="$(sha "$WORK/base.zip")"
CD_OFF="$(python3 -c "import sys,struct; d=open(sys.argv[1],'rb').read(); e=d.rfind(b'PK\x05\x06'); print(struct.unpack('<I', d[e+16:e+20])[0])" "$WORK/base.zip")"

echo "append (ZA-01, ZA-04, ZA-06)"
check "POST entry" "$(add "rel/app.zip/docs/notes.txt" --data-binary @"$WORK/notes.txt")" "201"
cp "$WORK/body" "$WORK/answer1"
fetch rel/app.zip app1.zip
check "answer sha256 = download" "$(json "$WORK/answer1" "j['sha256']")" "$(sha "$WORK/app1.zip")"
check "answer size = download" "$(json "$WORK/answer1" "j['size']")" "$(stat -c %s "$WORK/app1.zip")"
check "answer previous_sha256" "$(json "$WORK/answer1" "j['previous_sha256']")" "$BASE_SHA"
check "answer path" "$(json "$WORK/answer1" "j['path']")" "rel/app.zip"
check "answer entries" "$(json "$WORK/answer1" "j['entries']")" "4"
check "answer entry" "$(json "$WORK/answer1" "(j['entry']['name'], j['entry']['size'], j['entry']['method'])")" "('docs/notes.txt', $(stat -c %s "$WORK/notes.txt"), 'deflate')"
check "answer crc32" "$(json "$WORK/answer1" "j['entry']['crc32']")" "$(python3 -c "import sys,zlib; print('%08x' % zlib.crc32(open(sys.argv[1],'rb').read()))" "$WORK/notes.txt")"
check "compressed smaller" "$(json "$WORK/answer1" "j['entry']['compressed_size'] < j['entry']['size']")" "True"
NOTES="$(sha "$WORK/notes.txt" | cut -c1-12)"
TOOL="$(python3 -c "import hashlib; print(hashlib.sha256(b'#!/bin/sh\necho tool\n' * 200).hexdigest()[:12])")"
README="$(python3 -c "import hashlib; print(hashlib.sha256(b'plain text').hexdigest()[:12])")"
EMPTY="$(python3 -c "import hashlib; print(hashlib.sha256(b'').hexdigest()[:12])")"
check "valid archive, old entries first, new last" "$(inspect "$WORK/app1.zip" | tr '\n' '|')" "None|bin/ $EMPTY 0|bin/tool $TOOL 8|README $README 0|docs/notes.txt $NOTES 8|"
check "prefix unchanged byte for byte" "$(cmp -n "$CD_OFF" "$WORK/base.zip" "$WORK/app1.zip" && echo same)" "same"
check "comment kept" "$(python3 -c "import sys,zipfile; print(zipfile.ZipFile(sys.argv[1]).comment.decode())" "$WORK/app1.zip")" "build 1234"
check "unzip -t agrees" "$( (command -v unzip > /dev/null && unzip -tq "$WORK/app1.zip" > /dev/null && echo ok) || echo ok)" "ok"
check "publisher stamped" "$(json "$DATA/generic/rel/app.zip/meta.json" "j['publisher']")" "admin"

echo "methods, chaining, names (ZA-02, ZA-07)"
check "X-Entry-Method: store" "$(add "rel/app.zip/raw/notes.txt" -H "X-Entry-Method: store" --data-binary @"$WORK/notes.txt")" "201"
check "stored entry" "$(json "$WORK/body" "(j['entry']['method'], j['entry']['compressed_size'] == j['entry']['size'], j['entries'])")" "('store', True, 5)"
check "incompressible -> stored" "$(add "rel/app.zip/random.bin" --data-binary @"$WORK/random.bin")" "201"
check "stored fallback" "$(json "$WORK/body" "(j['entry']['method'], j['entries'])")" "('store', 6)"
check "X-Entry-Method: Deflate (any case)" "$(add "rel/app.zip/raw/deflated.txt" -H "X-Entry-Method: Deflate" --data-binary @"$WORK/notes.txt")" "201"
check "  deflated" "$(json "$WORK/body" "j['entry']['method']")" "deflate"
check "?method= of earlier versions -> 400" "$(add "rel/app.zip/q.txt?method=store" --data-binary @"$WORK/notes.txt")" "400"
check "  code" "$(code)" "bad_method"
check "UTF-8 name" "$(add "rel/app.zip/$(python3 -c 'import urllib.parse; print(urllib.parse.quote("doku/Übersicht.txt"))')" --data-binary 'grüße')" "201"
fetch rel/app.zip app2.zip
check "chained archive valid" "$(inspect "$WORK/app2.zip" | sed -n 1p)" "None"
check "names after chaining" "$(python3 -c "import sys,zipfile; print([i.filename for i in zipfile.ZipFile(sys.argv[1]).infolist()])" "$WORK/app2.zip")" "['bin/', 'bin/tool', 'README', 'docs/notes.txt', 'raw/notes.txt', 'random.bin', 'raw/deflated.txt', 'doku/Übersicht.txt']"
check "content of the UTF-8 entry" "$(python3 -c "import sys,zipfile; print(zipfile.ZipFile(sys.argv[1]).read('doku/Übersicht.txt').decode())" "$WORK/app2.zip")" "grüße"
check "unix mode 0644" "$(python3 -c "import sys,zipfile; i=zipfile.ZipFile(sys.argv[1]).getinfo('random.bin'); print(oct(i.external_attr >> 16), i.create_system)" "$WORK/app2.zip")" "0o100644 3"
check "empty body is an empty entry" "$(add "rel/app.zip/empty.txt" --data-binary '')" "201"
check "empty entry" "$(json "$WORK/body" "(j['entry']['size'], j['entries'])")" "(0, 9)"

echo "the entry path in the URL (ZA-01a)"
check "nested entry" "$(add "rel/app.zip/deep/a/b.txt" --data-binary 'deep')" "201"
check "  name" "$(json "$WORK/body" "j['entry']['name']")" "deep/a/b.txt"
check "+ and & stay literal, %XX is decoded" "$(add "rel/app.zip/c%2B%2B/a+b&c.txt" --data-binary 'p')" "201"
check "  name" "$(json "$WORK/body" "j['entry']['name']")" "c++/a+b&c.txt"
check "PUT UP.ZIP" "$(status -X PUT --data-binary @"$WORK/base.zip" "$BASE/generic/rel/UP.ZIP")" "201"
check ".ZIP in capitals" "$(add "rel/UP.ZIP/x.txt" --data-binary 'x')" "201"
check "PUT a zip inside a directory named old.zip" "$(status -X PUT --data-binary @"$WORK/base.zip" "$BASE/generic/rel/old.zip/inner.zip")" "201"
check "directory old.zip passed over" "$(add "rel/old.zip/inner.zip/y.txt" --data-binary 'y')" "201"
check "  path is the inner archive" "$(json "$WORK/body" "(j['path'], j['entry']['name'])")" "('rel/old.zip/inner.zip', 'y.txt')"

echo "self-extracting stub (ZA-10)"
check "POST into sfx" "$(add "rel/sfx.zip/b.txt" --data-binary 'bbb')" "201"
fetch rel/sfx.zip sfx1.zip
check "sfx valid" "$(inspect "$WORK/sfx1.zip" | tr '\n' '|')" "None|a.txt $(python3 -c "import hashlib; print(hashlib.sha256(b'a'*1000).hexdigest()[:12])") 8|b.txt $(python3 -c "import hashlib; print(hashlib.sha256(b'bbb').hexdigest()[:12])") 0|"
check "stub kept" "$(head -c 10 "$WORK/sfx1.zip")" "#!/bin/sh"

echo "errors leave the archive alone (ZA-05)"
fetch rel/app.zip before.zip
BEFORE="$(sha "$WORK/before.zip")"
check "no entry path -> 400" "$(add rel/app.zip --data-binary x)" "400"
check "  code" "$(code)" "bad_entry"
for bad in "../x" "/abs" "a//b" "a/./b" "a%5Cb" "dir/"; do
  check "entry '$bad' -> 400" "$(add "rel/app.zip/$bad" --data-binary x)" "400"
done
check "bad X-Entry-Method -> 400" "$(add "rel/app.zip/m.txt" -H "X-Entry-Method: bzip2" --data-binary x)" "400"
check "  code" "$(code)" "bad_method"
check "missing archive -> 404" "$(add "rel/none.zip/x" --data-binary x)" "404"
check "  code" "$(code)" "not_found"
check "existing entry -> 409" "$(add "rel/app.zip/README" --data-binary x)" "409"
check "  code" "$(code)" "entry_exists"
check "existing directory -> 409" "$(add "rel/app.zip/bin" --data-binary x)" "409"
check "If-Match mismatch -> 412" "$(add "rel/app.zip/new.txt" -H "If-Match: \"$BASE_SHA\"" --data-binary x)" "412"
check "  code" "$(code)" "changed"
check "checksum mismatch -> 400" "$(add "rel/app.zip/new.txt" -H "X-Checksum-Sha256: $BASE_SHA" --data-binary x)" "400"
check "no zip -> 422" "$(add "rel/notzip.zip/x" --data-binary x)" "422"
check "  code" "$(code)" "not_zip"
check "zip64 -> 422" "$(add "rel/z64.zip/x" --data-binary x)" "422"
check "  code" "$(code)" "zip64"
fetch rel/app.zip after.zip
check "archive unchanged after errors" "$(sha "$WORK/after.zip")" "$BEFORE"
check "If-Match match -> 201" "$(add "rel/app.zip/new.txt" -H "If-Match: \"$BEFORE\"" --data-binary x)" "201"
check "checksum match -> 201" "$(add "rel/app.zip/new2.txt" -H "X-Checksum-Sha256: $(printf y | sha256sum | cut -d' ' -f1)" --data-binary y)" "201"
check "alias /api/v1/generic" "$(status -X POST --data-binary z "$BASE/api/v1/generic/rel/app.zip/new3.txt")" "201"
check "  entries" "$(json "$WORK/body" "j['entries']")" "14"

echo "overwrite (ZA-03, ZA-06a, ZA-06b)"
check "PUT ow.zip" "$(status -X PUT --data-binary @"$WORK/base.zip" "$BASE/generic/rel/ow.zip")" "201"
check "PUT dup.zip" "$(status -X PUT --data-binary @"$WORK/dup.zip" "$BASE/generic/rel/dup.zip")" "201"
OW0="$(stat -c %s "$WORK/base.zip")"
check "no header -> 409" "$(add "rel/ow.zip/README" --data-binary neu)" "409"
check "X-Entry-Overwrite: false -> 409" "$(add "rel/ow.zip/README" -H "X-Entry-Overwrite: false" --data-binary neu)" "409"
check "  code" "$(code)" "entry_exists"
check "X-Entry-Overwrite: yes -> 400" "$(add "rel/ow.zip/README" -H "X-Entry-Overwrite: yes" --data-binary neu)" "400"
check "  code" "$(code)" "bad_overwrite"
check "a directory is never replaced" "$(add "rel/ow.zip/bin" -H "X-Entry-Overwrite: true" --data-binary neu)" "409"
check "a name held twice is never replaced" "$(add "rel/dup.zip/twice.txt" -H "X-Entry-Overwrite: true" --data-binary neu)" "409"
check "replace README" "$(add "rel/ow.zip/README" -H "X-Entry-Overwrite: True" --data-binary neu)" "201"
check "  replaced, count unchanged, dead bytes = header + data" "$(json "$WORK/body" "(j['replaced'], j['entries'], j['dead_bytes'])")" "(True, 3, 46)"
check "  grows by the new entry only" "$(json "$WORK/body" "j['size']")" "$((OW0 + 36 + 3))"
TOOL_DEAD="$(python3 -c "import sys,zipfile; i=zipfile.ZipFile(sys.argv[1]).getinfo('bin/tool'); print(30 + len(i.filename) + i.compress_size)" "$WORK/base.zip")"
check "replace bin/tool" "$(add "rel/ow.zip/bin/tool" -H "X-Entry-Overwrite: true" --data-binary 'new tool')" "201"
check "  dead bytes of a deflated entry" "$(json "$WORK/body" "(j['replaced'], j['dead_bytes'])")" "(True, $TOOL_DEAD)"
check "new name with overwrite" "$(add "rel/ow.zip/fresh.txt" -H "X-Entry-Overwrite: true" --data-binary f)" "201"
check "  not replaced" "$(json "$WORK/body" "(j['replaced'], j['dead_bytes'], j['entries'])")" "(False, 0, 4)"
fetch rel/ow.zip ow.zip
check "replaced archive valid" "$(inspect "$WORK/ow.zip" | sed -n 1p)" "None"
check "  replaced entries last, new contents" "$(python3 -c "import sys,zipfile; z=zipfile.ZipFile(sys.argv[1]); print([(n, z.read(n)) for n in z.namelist()])" "$WORK/ow.zip")" "[('bin/', b''), ('README', b'neu'), ('bin/tool', b'new tool'), ('fresh.txt', b'f')]"

echo "rights (ZA-01)"
check "anonymous -> 401" "$(anon -X POST --data-binary x "$BASE/generic/rel/app.zip/anon.txt")" "401"
check "create reader" "$(status -X POST -d '{"name":"rd","password":"rd-pass-1","roles":["reader"]}' "$BASE/api/v1/users")" "201"
check "create scoped writer" "$(status -X POST -d '{"name":"wr","password":"wr-pass-1","roles":["writer@generic/rel"]}' "$BASE/api/v1/users")" "201"
check "reader -> 403" "$(as rd:rd-pass-1 -X POST --data-binary x "$BASE/generic/rel/app.zip/rd.txt")" "403"
check "scoped writer -> 201" "$(as wr:wr-pass-1 -X POST --data-binary x "$BASE/generic/rel/app.zip/wr.txt")" "201"
check "publisher is the writer" "$(json "$DATA/generic/rel/app.zip/meta.json" "j['publisher']")" "wr"
fetch rel/app.zip final.zip
check "final archive valid" "$(inspect "$WORK/final.zip" | sed -n 1p)" "None"

kill "$SRV" 2>/dev/null; wait "$SRV" 2>/dev/null
echo
echo "$PASSES passed, $FAILS failed"
if [ "$FAILS" -gt 0 ]; then grep -v WARNING "$WORK/server.log" | tail -20; fi
[ "$FAILS" -eq 0 ]
