# license-demo

The smallest aiml tool that needs a license from a kontor
([doc/spec/licensing.md](../../doc/spec/licensing.md)).  It imports the
license check from the kontor package — `@kontor/lib/license/license.aiml` —
which `aiml venv install kontor` registers in the venv.

```bash
. /path/to/venv/env
aiml venv "$AIML_VENV" install kontor --path ../..      # or --git / --kontor
aiml build                                               # ./license-demo
```

Against a running kontor (`admin` token in `$ADMIN`):

```bash
KONTOR=http://localhost:8081
curl -s -H "Authorization: Bearer $ADMIN" -X POST "$KONTOR/api/v1/licenses" \
     -d '{"customer":"Beispiel GmbH","plan":"trial","products":["license-demo"]}'
# → {"license":{…,"days_left":30,…},"key":"kl_…"}   the key is shown once

export LICENSE_DEMO_SERVER=$KONTOR
export LICENSE_DEMO_PUBLIC_KEY=$(curl -s "$KONTOR/api/v1/license/public-key" | sed 's/.*"public_key":"\([^"]*\)".*/\1/')
export KONTOR_LICENSE_KEY=kl_…
./license-demo
# license-demo 1.0.0 — licensed to Beispiel GmbH (trial, lic-…)
```

Without a key, with a revoked or expired license, or when kontor cannot be
reached and the last lease has run out, it stops with exit code 3 and says why.

A real tool does not read the public key from the environment: it compiles
its vendor's key in (`vendor.public_key`), so that only that vendor's kontor
can issue leases for it.
