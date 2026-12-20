# kontor

An artifact repository written in [aiml](https://github.com/Pymann/aiml) that
knows how your projects depend on each other. Upload a new build of a library
and kontor answers with the rebuild plan for everything downstream — in
parallel waves, with pinned consumers flagged and byte-identical rebuilds
recognized as no-ops.

The name: a *Kontor* was a trading post of the Hanseatic League — where goods
were received, booked, stored and passed on.  (Formerly named *museum*.)

Status: prototype. Two repository types — **generic** (any file) and
**exodus** (aiml projects: an `exodus.json` manifest and the package `aiml build` made of it).

## Why

Classic repositories store artifacts but have only a vague idea of who uses
them. kontor reads the `exodus.json` manifest of every project version and
keeps a dependency graph over the newest versions:

- **project edges** from `dependencies` (other projects in kontor)
- **system edges** from `apt_packages` (pinned apt packages with versions)

From that graph it answers two questions:

1. *A new version of X was published — what has to be rebuilt, in which order?*
2. *System package Y moved to version Z — which projects pin another version?*

`aiml build` only rebuilds within one project; kontor is the cross-project layer.

## Run

kontor targets aiml's **`mem-v3-compiler`** branch (memV3 ownership model,
spec/61) plus the branches listed under [aiml requirements](#aiml-requirements).
Since 2026-10-28 (34c3340) all of them are merged into `mem-v3-compiler`
itself; kontor (and cosmos) pass their tests on it.

```bash
aiml kontor.aiml -- 8081 ./data      # port and data directory (defaults: 8081, ./data)
```

Built ahead of time it is an ordinary program and needs no compiler to run.
`exodus.json` takes its compiler from `$AIML` and its runtime from
`$AIML_VENV/lib` (aiml spec/68 F68-23), so a venv has to be active:

```bash
. /path/to/venv/env                  # aiml venv /path/to/venv  (aiml spec/68)
aiml build                           # ./kontor (aiml spec/68 §7, no exodus)
./kontor 8081 ./data                 # the same arguments, without the `--`

aiml venv /path/to/venv install kontor --git https://github.com/Pymann/kontor
```

The install builds kontor with the venv's own compiler, places `bin/kontor`
and registers the sources as the importable package `@kontor`
(`aiml.tool.json`, aiml spec/68 §6).

Any aiml tool — kontor itself, ufo, cosmos — goes into a kontor and out of it
with the venv (aiml spec/68 §6.1, §6.3):

```bash
KONTOR_TOKEN=… aiml venv /path/to/venv publish --path . --kontor https://kontor.example:8443
KONTOR_TOKEN=… aiml venv /other/venv install kontor --kontor https://kontor.example:8443
```

`publish` sends the committed, git-tracked sources as a reproducible archive;
a version that kontor has is not replaced (`409`), so raise `version` in
`aiml.tool.json` for the next one.  Only a caller with the `admin` right may
overwrite a published version or write a deleted one again.  A private CA goes to the client as
`AIML_WSS_CA=<ca.crt>`.

### On a server

With a venv (aiml spec/68 §16) no script is needed: `aiml.tool.json` declares the
service.  The data, the `tls/` files and `kontor.env` (`KONTOR_ADMIN_TOKEN=…`, mode
600) lie **beside** the venv, so a new venv never touches them:

```
~/kontor/venv/        bin/kontor, lib/      (replaced by an update)
~/kontor/kontor.env   the admin token
~/kontor/data/        repository, kontor.yaml
~/kontor/logs/
```

```bash
. ~/kontor/venv/env
aiml venv service show kontor --lan      # the unit, nothing is changed
aiml venv service install kontor --lan   # kontor-server.service, port 8443
```

Without `--lan` the service answers on this machine only.  A host needs `libgl1`
(aiml leaves the OpenGL stack to the system).  Never build that venv from a
checkout that holds `tls/`: the package is the whole directory.

The older way, without a venv on the server:

`deploy.sh` puts the built kontor on a host over SSH: it bundles the binary with
every shared library it resolves except the glibc core, mints a private CA and a
server certificate on first run, writes `kontor.yaml` and a systemd unit, and
then checks the running service from the outside.

```bash
./backup_data.sh         # pull data/ off the server into ../kontor_backups/<time>/
./deploy.sh --check      # local binary, SSH, remote OS/disk/port — changes nothing
./deploy.sh --dry-run    # also bundles and runs rsync in dry-run mode
./deploy.sh              # upload, install the unit, start, verify
./deploy.sh --verify     # only probe the running service
./deploy.sh --remove     # stop and remove the unit; data/ stays
```

The host, port and the caps are the `CONFIG` block at the top (each also an
environment variable, e.g. `KONTOR_HOST`, `KONTOR_PORT`). What it will not do:
touch anything outside its own `REMOTE_DIR`, overwrite `data/`, or run with a
certificate it cannot read.

- **`tls/ca.crt` is the only thing clients need**, and it stays on the deploying
  machine: `curl --cacert tls/ca.crt`, `cosmos-kontor --ca-file tls/ca.crt`,
  `AIML_WSS_CA=.../tls/ca.crt` for aiml clients, `skopeo --cert-dir`. The
  certificate is issued for an **IP** (plus a DNS name for later), so no domain
  is needed to serve HTTPS.
- **`tls/admin-token`** holds the bootstrap admin token, generated once and then
  reused across deploys. It reaches the server through stdin into
  `kontor.env` (mode 600, read by the unit as `EnvironmentFile`), so it appears
  in no command line and no unit file.
- `tls/` is git-ignored — it holds two private keys and the admin token.

**What a deployment weighs.** `kontor` itself is ~380 KB, the bundle is **~306 MB**:
`libaiml.so` (92 MB) and the `libLLVM.so.18.1` it links (118 MB) dominate, and GL,
GLFW, X11, OpenBLAS and xmlsec come along because `libaiml.so` lists them as needed.
An ahead-of-time built program does not compile anything at run time, but it loads
the one library that contains both the runtime and the compiler, so it drags the
compiler's dependencies onto a server that will never compile. Splitting
`libaiml.so` into a runtime half and a compiler half would make this a ~20 MB
deployment; until then, plan for the 306 MB and for a slow first upload (`deploy.sh`
passes `rsync --partial`, so an interrupted transfer resumes).

## API

All endpoints authorize the caller (see [Auth](#auth)). Errors are JSON
`{"error": "...", "code": "..."}` (`bad_request`, `unauthorized`, `forbidden`,
`not_found`, `conflict`, …); the registry under `/v2/` uses the OCI error
format `{"errors":[{"code","message"}]}` instead. Every `/api/…` path also
exists under `/api/v1/…`; `/generic/…` and `/exodus/…` have `/api/v1/` aliases.

| Method | Path | Right | |
|---|---|---|---|
| PUT/GET/HEAD | `/generic/<path>` | write/read | Upload / download any file. Optional `X-Checksum-Sha256` header is verified on upload. Downloads support `Range`. `HEAD` answers with `Content-Length` and `X-Checksum-Sha256` and no body, so a client can ask before it uploads the same bytes again. Emits `artifact.published`. |
| POST | `/generic/<archive>.zip/<entry path>` | write | Adds the body as the entry `<entry path>` to the stored ZIP archive `<archive>.zip`, without unpacking or repacking it: only the new file is sent and deflated (header `X-Zip-Method: deflate` default, or `store`). `X-Entry-Overwrite: true` replaces an existing entry (its old bytes stay as dead weight, reported as `dead_bytes`). `If-Match: <sha256>` guards against a replaced archive. `409` if the entry exists and no overwrite was asked for, `422` for no ZIP or ZIP64. See [doc/spec/zip_append.md](doc/spec/zip_append.md). Emits `artifact.published`. |
| POST | `/generic/<archive>.tar.gz/<path>` | write | Adds the body as the file `<path>` to the stored archive (`.tgz` too), or replaces it when it is there; `X-Entry-Overwrite: false` makes that a `409`. With `Content-Type: application/x-tar` and no `<path>`, every file of the tar in the body goes in at once. kontor repacks the archive, so many files belong in one request. `If-Match` as for a ZIP. `422` for no tar.gz, `413` over 512 MiB. The result installs with `aiml venv asset install`. See [doc/spec/targz_append.md](doc/spec/targz_append.md). Emits `artifact.published`. |
| PUT/GET | `/exodus/<name>/<version>/exodus.json` | write/read | Project manifest. Name and version must match the URL. Emits `manifest.published`. Once the version's package is there, `409`. |
| PUT/GET | `/exodus/<name>/<version>/package` | write/read | Build output (any bytes). Upload answers with the rebuild plan and emits `package.published`. A published version is not overwritten: a second upload is `409`. |
| DELETE | `/generic/<path>` | delete | Deletes a file; its blob is freed at once when nothing else refers to it. Protected files are kept (`409`). Emits `artifact.deleted`. Old files go automatically with a `repo: generic` retention rule (`max_age_days`). |
| GET | `/generic/<dir>/` | read | Lists a directory (trailing slash), like `/api/v1/list/generic?prefix=<dir>`. A `404` on a download names the directory to list (`"list"`). |
| GET | `/api/v1/list/generic` | read | Files below `prefix`: `recursive=1`, `match=<glob>` (`*`, `?`, `**`), `sort=path\|published`, `limit`/`offset`. See [Finding what is there](#finding-what-is-there). |
| GET | `/api/v1/list/exodus` | read | Projects with newest version and version count. |
| GET | `/api/v1/list/exodus/<name>` | read | Versions newest first, with publisher, time, sha256, size, `deleted`; `match`, `limit`/`offset`. |
| GET | `/api/v1/graph` | read | All projects (newest version) with their dependency and apt edges. |
| GET | `/api/v1/impact?project=<name>&version=<v>` | read | Rebuild plan for a new project version. |
| GET | `/api/v1/impact?apt=<pkg>&version=<v>` | read | Rebuild plan for a system package version. |
| GET | `/api/v1/health` | – | |
| GET | `/api/v1/whoami` | – | `{name, kind (anonymous/user/token), roles, rights, scoped}` — `scoped`: grants limited to a repo or prefix, e.g. `["write@aiml"]` |
| GET | `/api/v1/transfers` | read | Is an upload or download running right now? `{active, uploads, downloads, transfers[], completed, last_activity_ms}`, see [doc/spec/transfers.md](doc/spec/transfers.md). |
| POST | `/api/v1/tokens` | authenticated | `{label, roles[], owner?}` → `{id, owner, roles, token}`; the secret is shown once. Tokens cannot carry rights their creator lacks; another `owner` needs admin. |
| GET | `/api/v1/tokens` | authenticated | Own tokens (admin: all), never secrets. |
| DELETE | `/api/v1/tokens/<id>` | authenticated | Revoke (own; admin: any). |
| POST/GET | `/api/v1/users` | admin | Create/replace `{name, password, roles[]}` / list. |
| DELETE | `/api/v1/users/<name>` | admin | |
| POST/GET | `/api/v1/webhooks` | webhook_admin | Subscribe `{url, secret (≥16 chars), events[]}` (default `["*"]`; sends `ping`) / list (no secrets). |
| DELETE | `/api/v1/webhooks/<id>` | webhook_admin | |
| POST | `/api/v1/webhooks/<id>/test` | webhook_admin | Queue a `ping`. |
| GET | `/api/v1/webhooks/<id>/deliveries` | webhook_admin | Delivery log: `{delivery, event, attempts, status (pending/retrying/delivered/failed), last_code, updated_ms}`. |
| POST | `/api/v1/webhooks/<id>/deliveries/<delivery>/redeliver` | webhook_admin | Same delivery id and payload again. |
| GET | `/api/v1/layers/<pipeline>` | read | Runs of a cosmos pipeline: tags of `cosmos-layers/<pipeline>`. |
| GET | `/api/v1/layers/<pipeline>/<run>` | read | Stages of one run: name, bindings, reuse, step key, agent, digest, size, media type. |
| * | `/v2/…` | read/write/delete | OCI Distribution v1.1 registry, see [Registry](#registry). |
| GET | `/`, `/ui/…` | – | The web UI (`--ui-dir`, `$KONTOR_UI_DIR`), see [doc/spec/web_ui.md](doc/spec/web_ui.md). |
| POST | `/api/v1/sessions` | Basic login | Session token for the UI `{id, owner, roles, token, expires_ms}` (`auth.session_hours`, default 12). |
| GET | `/api/v1/catalog` | read | What kontor holds: projects, generic files, OCI repositories, layer runs. |
| GET | `/api/v1/catalog/exodus/<name>` | read | Versions with publisher, time, size, protection, dependents, install command. |
| GET | `/api/v1/catalog/generic?prefix=<p>` | read | Directory listing of generic files. |
| GET/PUT | `/api/v1/retention` | admin | Retention policy (opt-in; `data/config/retention.yaml`). |
| POST | `/api/v1/retention/preview` | admin | What the stored (or the posted) policy would delete. |
| POST | `/api/v1/retention/run` | admin | Run it now; `GET /api/v1/retention/runs` is the log. |
| GET/PUT/DELETE | `/api/v1/protected?repo=&name=&version=` | admin | Objects retention never deletes. |
| DELETE | `/exodus/<name>/<version>` | delete | Delete a version (leaves a tombstone; newest, dependencies and protected ones are kept). |
| GET/PUT | `/api/v1/settings` | admin | Anonymous role, public URL, session hours, custom roles (groups), repos; overrides `kontor.yaml`. |
| POST/GET | `/api/v1/licenses` | admin | Create `{customer, plan: trial\|annual, products[], days?, lease_days?, max_machines?}` → license + key (shown once) / list. See [Licenses](#licenses). |
| GET | `/api/v1/licenses/<id>` | admin | One license with `state`, `days_left`, `machines`. |
| POST | `/api/v1/licenses/<id>/extend`, `/revoke` | admin | `{days}` longer / no new leases. |
| POST | `/api/v1/license/check` | license key | `{product, version, machine}` → a signed lease, or `401`/`403` with `license_revoked`, `license_expired`, … |
| GET | `/api/v1/license/public-key` | – | The Ed25519 key that signs the leases. |

### Auth

- **Roles** are lists of actions: `read`, `write`, `delete`, `admin`,
  `webhook_admin` (`*` = all). Built in: `reader` (read), `writer`
  (read, write), `maintainer` (read, write, delete), `admin` (*).
- **Repos and groups** ([doc/spec/permissions.md](doc/spec/permissions.md)):
  a role entry `writer@aiml` grants `writer` only in repo `aiml`; a repo is a
  name for prefixes of any type (`aiml: {}` = `generic/aiml`, `oci/aiml`,
  `exodus/aiml`), a prefix works too (`reader@generic/releases/x`).  Groups
  are roles with scoped actions (`team-aiml: [read, write@aiml]`).  Entries
  without `@` count everywhere, as before; `admin` and `webhook_admin` are
  always global.
- **Anonymous** requests get the role `reader` unless configured otherwise
  (`auth.anonymous: none` disables anonymous access, `reader@public` limits
  it to one repo).
- **Local users** — passwords as PBKDF2-HMAC-SHA256 (100 000 iterations,
  random salt), compared in constant time; at least 8 characters.
- **API tokens** — 256-bit random hex secrets; only their sha256 is stored;
  revocable; scoped to roles. Use as `Authorization: Bearer <token>` or as the
  password of HTTP Basic (`user:token`, e.g. `docker login`/`skopeo --creds`).
  Basic `user:password` works too.
- **Bootstrap**: `--admin-token-file <path>` or `KONTOR_ADMIN_TOKEN` (≥32
  characters) installs an admin token with id `bootstrap` and owner `admin`.
  The secret is never logged.
- **LDAP** (`identity_sources: [local, ldap]`): HTTP Basic `user:password`
  is checked locally first (break-glass admin), then against the directory —
  DN template (`user_dn: "uid={user},…"`) or search-then-bind
  (`search_base` + `search_filter`, service account `bind_dn` +
  `bind_password_file`).  `start_tls: true` (or `1`) upgrades an `ldap://`
  connection to TLS before the first bind; if that fails, the login fails —
  there is no fallback to plain text.  Input goes through `ldap.escape_dn` /
  `ldap.escape_filter`; an empty password never reaches the directory.
- **SAML 2.0** (`identity_sources: [..., saml]`): `GET /api/v1/sso/saml/login?relay=/path`
  redirects to the IdP; `POST /api/v1/sso/saml/acs` verifies the signed
  response (only for a request kontor issued, once, ≤10 min; optional issuer
  check) and mints a **session token** — an API token with `expires_ms`
  (`session_hours`, default 12).  A local `RelayState` gets a 302 with
  `#token=<id>:<secret>`, anything else gets JSON.
- **Groups → roles**: `auth.group_roles` maps directory/IdP groups (for a DN
  value also its first RDN, `cn=devs,…` → `devs`) to roles; every LDAP/SAML
  user also gets `auth.default_role` (default `reader`, `none` = groups only).
- Needs an aiml with the identity builtins (aiml spec/67, branch
  `feature/identity-builtins-memv3`).

`data/kontor.yaml` (optional):

```yaml
public_url: https://kontor.example.com   # used in webhook payloads ("kontor")
tls:                                     # absent = plain HTTP (dev)
  cert_file: tls/fullchain.pem           # relative to the data dir, or absolute
  key_file:  tls/privkey.pem
  # client_ca_file: tls/clients.pem      # mutual TLS: every client needs a cert from this CA
limits:
  # max_body_mb: 1024                    # request body cap; above it 413
  # spool_max_mb: 1024                   # hard cap for a body spooled to disk (default: max_body_mb)
  # max_connections: 64                  # concurrent handler threads; above it 503 (0 = unlimited)
  # rate_limit: { max: 0, window_secs: 60 }   # per-IP connections per window; max 0 = off
auth:
  anonymous: reader                      # role for anonymous requests, or "none"
  identity_sources: [local]              # or [local, ldap, saml]
  # default_role: reader                 # every LDAP/SAML user
  # group_roles: { devs: writer }        # directory/IdP group → role
  # ldap: { url: "ldap://dir:389", start_tls: true, user_dn: "uid={user},ou=people,dc=example,dc=org", group_attr: memberOf }
  # saml: { idp_sso_url: …, idp_cert_file: …, sp_entity_id: …, acs_url: …, idp_entity_id: …, group_attr: groups }
roles:                                   # added to / overriding the built-ins (groups)
  ci: [read, write]
  hooks: [read, webhook_admin]
  team-aiml: [read, write@aiml, delete@aiml]   # doc/spec/permissions.md
repos:                                   # names for prefixes of any type
  aiml: {}                               # generic/aiml, oci/aiml, exodus/aiml
  kunde-x: [generic/releases/x, oci/kunde/x]
```

### Licenses

kontor is also a license server for aiml tools
([doc/spec/licensing.md](doc/spec/licensing.md)): it keeps licenses — a
**trial** of 30 days or an **annual** one — and signs short **leases** with an
Ed25519 key of its own.  A tool imports the check from the kontor package and
calls it first thing:

```yaml
- import: "@kontor/lib/license/license.aiml"
- decl: [vendor, kontor.license.Vendor]
- set: [vendor.product, "cosmos"]
- set: [vendor.server, "https://licenses.example.com"]
- set: [vendor.public_key, "<GET /api/v1/license/public-key>"]
- decl: [guard, ptr<kontor.license.Guard>, { new: kontor.license.Guard }]
- set: [guard.vendor, vendor]
- call: [guard.require]                        # exit 3 without a license
```

The tool asks kontor with the customer's key (`$KONTOR_LICENSE_KEY`) at most
once a day and keeps the lease; when kontor cannot be reached the lease
carries it on for its grace period (1 day for a trial, 7 for a year).  A
revoked or expired license stops at the next start that reaches kontor.

Downloads can be bound to a license too: `licensing.products` in
`<data>/kontor.yaml` maps a product to globs over `generic/<path>` and
`exodus/<name>/<version>`, and such a file is served only to a license key
(`Bearer kl_…`) of an active license for that product, or to a caller with the
right `write`.
[`examples/license-demo`](examples/license-demo) is a complete tool.

### TLS and limits

With a `tls:` block kontor serves **HTTPS** (`http.server_tls`, aiml spec/32_2 §3.1)
on the same port; without one it stays plain HTTP, which is the dev default.

- **Fail closed.** A `tls:` block that names a cert or key which is missing or
  unreadable makes kontor **exit 2** with a message naming the file. It never falls
  back to plain HTTP: a registry that was meant to be encrypted and silently is not
  hands out credentials. Naming only one of the two is the same error.
- `client_ca_file` turns on **mutual TLS** (`srv.require_client_cert`): every client
  must present a certificate signed by that CA bundle, checked during the handshake,
  before any role is looked at. A CA bundle that cannot be loaded is also exit 2.
- With TLS on, `public_url` defaults to `https://localhost:<port>` instead of
  `http://…`, so webhook payloads do not advertise a plain-HTTP kontor.
- **No domain needed.** A certificate whose `subjectAltName` carries
  `IP:<address>` is enough; `https://<ip>:<port>` then verifies normally, because an
  IP literal in a URL is matched against the `iPAddress` SAN (aiml spec/32_2 §2.1).
  Clients trust a private CA with `AIML_WSS_CA=/path/ca.pem` (aiml) or
  `--cacert` (curl) / `--cert-dir` (skopeo). `CN=` alone is not enough for anything.

`limits:` caps what one caller can cost, all of them optional:

| Key | Default | |
|---|---|---|
| `max_body_mb` | 1024 | Request body cap; a larger body gets `413`. Below 1 kontor **exits 2** — a 0 MiB cap would refuse every upload with nothing saying why |
| `spool_max_mb` | = `max_body_mb` | Hard cap for a body spooled to `data/tmp/spool`; keeps one upload from filling the disk. Larger than `max_body_mb` **exits 2**: it could never apply |
| `max_connections` | 64 | Concurrent handler threads (aiml serves one thread per connection); above it `503`. `0` = unlimited |
| `rate_limit.max` | 0 (off) | Connections per IP per `rate_limit.window_secs` (default 60); over the limit a plain-HTTP connection gets `429`, a TLS connection is closed without an answer (aiml spec/32_2 §3.12) |

Checked by `tests/tls.sh`: HTTPS health and registry round-trip against a private
CA with an IP-SAN cert, plain HTTP refused on the TLS port, `413` at the body cap,
mTLS with and without a client cert, and the three fail-closed exits.

### Run certificates

With TLS on, kontor also issues **short-lived client certificates** from its own CA,
so a build step can upload without a permanent token on the build machine
([doc/spec/run_certs.md](doc/spec/run_certs.md)):

- `POST /api/v1/run-certs {"csr", "scope", "ttl_s"}`: the caller needs `write` on the
  whole scope; kontor signs only the CSR's key, for `scope` and at most
  `run_certs.max_ttl_s` (default 3600).
- A request that comes with such a certificate and no `Authorization` header is the
  caller `cert:<serial>` with `writer@<scope>`: it may read and upload there and do
  nothing else.
- `DELETE /api/v1/run-certs/<serial>` revokes one; `GET /api/v1/run-certs/ca` is the
  trust bundle.
- The CA lives in `<data>/run-ca/` (30 days, renewed at start below 7 days left; the
  old one stays trusted until it ends).  The listener asks for a client certificate
  but does not require one, so every other client works as before.
  `run_certs: { enabled: false }` switches it off.

Checked by `tests/run_certs.sh`.

### Registry

OCI Distribution Spec v1.1 under `/v2/`, tested with skopeo
(`tests/ecosystem.sh`): `GET /v2/` (answers `401` with
`WWW-Authenticate: Basic realm="kontor"` without credentials), blob
`HEAD`/`GET` (`Docker-Content-Digest`, `Content-Length`, `Range`), uploads
(monolithic `POST ?digest=`, sessions with `PATCH` + `Content-Range` and
chunked transfer encoding, `PUT ?digest=` verifies the sha256, cross-repo
`?mount=&from=`, `DELETE` cancels), manifests by tag or digest (stored as raw
bytes, `Content-Type` = their `mediaType`, all referenced blobs must exist),
`DELETE` of manifests and tags (right `delete`), `tags/list` and `_catalog`
with `n`/`last` pagination and `Link`. Pushing a manifest emits `image.pushed`.

Deleting a manifest **by digest** frees at once every blob it named (config,
layers, the manifest itself) that nothing else refers to: no manifest in any
repository, no exodus package, no generic file. The answer carries
`X-Kontor-Freed-Bytes`. Deleting by tag removes only the tag. A push in
progress keeps its blobs: a blob uploaded, mounted or found by `HEAD` counts
as in use until a manifest naming it is pushed (at most one hour), so a
concurrent push of the same bytes never loses a layer between upload and
manifest. `DELETE /v2/<name>/blobs/<digest>` removes a single blob the same
way: `202` when it was unreferenced, `409 DENIED` while something uses it.

Blobs live in the same `cas/` as generic files and packages. Request bodies
are spooled to `data/tmp/spool` by the server, never held in memory; an
upload session grows by appending the spooled chunk to its file.
Limits: 1 GiB per request body by default (`limits.max_body_mb`), 4 MiB per
manifest, 900 s to read a whole request (the body included; a slower upload gets
`400 Bad Request`). An upload needs its own size free on disk once: the spooled
file is renamed into `cas/`, not copied. With the disk full while the body is
still arriving the answer is `507 Insufficient Storage` (plain text, before any
handler runs).

### Webhooks

Contract: `doc/ecosystem.md` §4. Each event is POSTed as
`{"event","delivery","timestamp_ms","kontor","data"}` with
`X-Kontor-Event`, `X-Kontor-Delivery` and
`X-Kontor-Signature-256: sha256=<HMAC-SHA256(secret, body)>`. A worker thread
delivers the persisted queue; non-2xx answers are retried after 1 s, 5 s,
30 s, 2 min and 10 min, then marked `failed`. Delivery is at-least-once —
receivers dedupe on `X-Kontor-Delivery`.

### Example

```bash
curl -X PUT --data-binary @exodus.json localhost:8081/exodus/zlib-lite/1.1.0/exodus.json
curl -X PUT --data-binary @out/libzlib-lite.a localhost:8081/exodus/zlib-lite/1.1.0/package
```

An aiml project published as a source archive is installed straight out of
here, with no git server in between (aiml spec/68 §6.1) — read access is
anonymous by default (`auth: { anonymous: reader }`):

```bash
aiml venv /path/to/venv install ufo --kontor http://localhost:8081
aiml venv /path/to/venv install --all --kontor http://localhost:8081   # the whole toolbox
```

```json
{
  "name": "zlib-lite", "version": "1.1.0", "sha256": "…", "size": 24,
  "unchanged": false,
  "impact": {
    "trigger": {"kind": "project", "name": "zlib-lite", "version": "1.1.0"},
    "rebuild_count": 4,
    "rebuild_waves": [["core"], ["legacy", "net"], ["app"]],
    "needs": {"app": ["core", "net"], "core": ["zlib-lite"], "legacy": ["core"], "net": ["core"]},
    "outdated_pins": [{"project": "tool", "pins": "0.9.0"}],
    "up_to_date": [],
    "cycles": []
  }
}
```

- **rebuild_waves**: every project in a wave depends only on earlier waves, so
  each wave can be built in parallel.
- **needs**: the direct dependencies of each rebuilt project inside the
  rebuild set (the trigger included) — lets a CI skip a project whose rebuilt
  dependencies all came out byte-identical.
- **outdated_pins**: direct consumers that pin a different exact version — they
  are not rebuilt automatically; bump the pin first.
- **unchanged**: the uploaded bytes equal the previous version's package
  (reproducible rebuild) — then `impact` is `null`, nothing downstream changes.
- **cycles**: projects that depend on each other in a cycle and cannot be ordered.

Version specs: empty, `*` and `latest` float; anything else must match exactly.
Dependents further down the chain are always rebuilt, because the versions
their rebuilt dependencies will get are not known yet.

## Finding what is there

Nothing has to be guessed: every repository type has a listing
([doc/spec/listing.md](doc/spec/listing.md)). Paths in a listing are full
paths, so an item's `path` downloads as `/generic/<path>`.

```sh
# what is in a directory (files and subdirectories)
curl -s "$KONTOR/api/v1/list/generic?prefix=aiml/ci"
curl -s "$KONTOR/generic/aiml/ci/"                      # the same
# every file of run 1234, whatever the commit
curl -s "$KONTOR/api/v1/list/generic?prefix=aiml/ci&match=1234-*/**"
# every build of commit abc123
curl -s "$KONTOR/api/v1/list/generic?prefix=aiml/ci&match=*-abc123*/**"
# the newest artifact below a prefix
curl -s "$KONTOR/api/v1/list/generic?prefix=aiml/ci&recursive=1&sort=published&limit=1"
# exodus projects and their versions (tombstones marked "deleted")
curl -s "$KONTOR/api/v1/list/exodus"
curl -s "$KONTOR/api/v1/list/exodus/aiml?match=1.0.*"
# OCI: the registry's own listing, and cosmos runs
curl -s "$KONTOR/v2/_catalog"; curl -s "$KONTOR/v2/<name>/tags/list"
curl -s "$KONTOR/api/v1/layers/<pipeline>"
```

A generic listing answers
`{"prefix","items":[{"path","bytes","sha256","published_ms","publisher"}],"dirs","total","offset","limit"}`;
`limit` defaults to 1000 and is capped at 10000. A missing download answers
`404` with `"list": "/api/v1/list/generic?prefix=<deepest existing directory>"`.

## Storage

```
data/
  kontor.yaml                            optional configuration
  cas/<aa>/<sha256>                      blobs, deduplicated by content (also OCI blobs and manifests)
  generic/<path>/blob.sha256             pointer to the blob
  exodus/<name>/<version>/exodus.json    manifest
  exodus/<name>/<version>/package.sha256 pointer to the package blob
  oci/repos/<repo, "/"→"+">/tags/<tag>   manifest digest of a tag
  oci/repos/<repo>/manifests/<hex>       media type of a manifest in the repository
  oci/uploads/<uuid>, <uuid>.repo        open upload sessions
  auth/users/<name>                      {roles, salted PBKDF2 hash, source}
  auth/tokens/<sha256(secret)>           {id, owner, label, roles, created_ms}
  config/settings.yaml                   UI/API settings: anonymous, roles (groups), repos
  hooks/subs/<id>                        {url, secret, events}
  hooks/queue/<delivery>                 due deliveries (attempt, next_ms)
  hooks/log/<id>/<delivery>[.body]       delivery log and the signed payload
  tmp/                                   staging for atomic writes, request spool
```

Everything is plain files written via temp file + rename, so a crash never
leaves a half-written record; restarting kontor resumes queued deliveries.
Which endpoint reads or writes which file, and the main data flows, as
Mermaid diagrams: [doc/storage.md](doc/storage.md).

## Layout

| File | |
|---|---|
| `kontor.aiml` | entry point: routes, thin handlers |
| `lib/api.aiml` | `kontor.api.RepositoryApi` — the endpoints |
| `lib/graph.aiml` | `kontor.graph.DependencyGraph` — graph snapshot, rebuild planning |
| `lib/exchange.aiml` | `kontor.http.Exchange` — request/response helpers, JSON errors |
| `lib/auth.aiml` | `kontor.auth.AccessControl` — roles, repos, scoped grants, users, tokens, authentication |
| `lib/layers.aiml` | cosmos run-layers manifests as JSON (`/api/v1/layers`) |
| `lib/identity.aiml` | `kontor.identity.IdentitySources` — LDAP and SAML on the aiml identity builtins |
| `lib/oci.aiml` | `kontor.oci.Registry` — OCI Distribution v1.1 |
| `lib/hooks.aiml` | `kontor.hooks.WebhookHub` — subscriptions, queue, signed delivery |
| `lib/store.aiml` | content-addressed storage, atomic small files |
| `lib/transfers.aiml` | `kontor.transfers.TransferBoard` — running uploads and downloads |
| `lib/text.aiml` | JSON output, version ordering, path checks |

## Tests

```bash
AIML_BIN=/path/to/aiml tests/run_all.sh
AIML_BIN=/path/to/aiml KONTOR_BIN=./kontor tests/run_all.sh   # against the built binary
```

`KONTOR_BIN` is what a build pipeline sets: the end-to-end tests then drive
the program that was just built, not the compiler reading the sources.

Unit tests for the helpers and the graph (`tests/test_*.aiml`) and an
end-to-end test that starts the server and drives it with curl
(`tests/e2e.sh`: auth and tokens, binary round-trip, range requests, dedup,
checksum and path-traversal rejection, rebuild plans, unchanged detection) and
`tests/ecosystem.sh`: registry protocol via curl, skopeo push/inspect/pull
of an OCI layout (`tests/fixtures/oci/make_layout.py`), a cosmos run-layers
artifact read back via `/v2/` and `/api/v1/layers`, and webhooks against
signature-verifying receivers (one fails twice, then accepts).
`tests/transfers.sh` checks `GET /api/v1/transfers` with rate-limited uploads
and downloads.  `tests/permissions.sh` checks rights per repo and group
(doc/spec/permissions.md) over generic, exodus and OCI, filtered listings,
token limits and settings.

## aiml requirements

Building kontor surfaced gaps in aiml; each was fixed on its own branch off
`mem-v3-compiler` with tests, and all of them are merged into
`mem-v3-compiler` (aiml's default branch):

| Branch | Fix |
|---|---|
| `feature/io-write-file-buffer-memv3` | `io.write_file` accepts `buffer<u8>` (binary-safe) |
| `feature/http-binary-body-memv3` | binary-safe request bodies, `req.body_bytes`, `srv.set_max_body` |
| `feature/http-resp-body-file-memv3` | `resp.body_file` streams files (sendfile, Range, ETag) |
| `fix/http-maps-memv3-handles` | `req.params` / `url.get_param` / `req.cookies` / url parts as memV3 managed handles and strings (heap corruption before) |
| `fix/fqn-call-args-memv3` | FQN calls into imports pass list/map args correctly, honor try/catch |
| `fix/fqn-main-composition-memv3` | spec/49 §15 recognizes `{ new: ns.Class }` |
| `fix/namespaced-class-instance-memv3` | `<.member` / `<.method` work in classes under `- namespace:` |
| `fix/same-arg-route-handlers-memv3` | `same_arg` exempts `(http_request_handle, http_response_handle)` handlers |
| `fix/jit-run-with-args-memv3` | multi-file programs no longer crash when started with `-- args` |
| `feature/http-registry-support-memv3` | chunked request bodies, spooling bodies to temp files (`srv.set_spool`, `req.body_path`, `req.body_len`), `HEAD` without body, `io.append_from`, `connection: close` (needed for the registry) |
| `feature/identity-builtins-memv3` | `base64.*`, `ldap.*`, `saml.*` (aiml spec/67) — Basic auth, LDAP and SAML logins |
| `feature/http-client-files-memv3` | binary-safe http client (`client.body_file`, `resp.save_to`, `resp.body_len`), HEAD responses without body — used by cosmos to push/pull images |

### Ownership (memV3)

kontor follows spec/61: the route handler owns the `Exchange` (`ptr<…>`) and
lends it to the API (`ref<…>` parameters); the graph snapshot is read through a
`ref`, and only `reload_graph` moves a new `ptr` into `RepositoryApi.graph`.
Passing a `ptr` to a method moves it — the callee frees it at its end.

A full server session (uploads, downloads, range, manifests, packages, impact,
graph) runs under valgrind with 0 invalid accesses.

## Limits of the prototype

- One lock serializes all request handlers (aiml's server runs one thread per
  connection); webhook delivery runs on its own thread outside it.  Downloads
  stream their file after the handler gave the lock up, so a long download
  does not hold up other requests.
- Only the newest version of each project is a graph node.
- LDAP is asked on every Basic-authenticated request (no cache); SAML session
  tokens expire, but expired token files are not swept.
- Blobs a push marked as in use (in memory) lose that mark on restart; the
  retention sweep's 24 h grace still covers them.

## License

kontor is **not open source**. It is *source-available* under the
[Pymann Commercial Source License 1.0](LICENSE)
(`LicenseRef-Pymann-Commercial-1.0`). Reading the code, evaluation (up to 30
days) and private, non-commercial use are free. Any production use requires a
commercial license: **EUR 5,000 per year** per organization (plus VAT), only as a bundle covering cosmos, ufo and kontor together.
Contact: [n.ehrhardt88@gmail.com](mailto:n.ehrhardt88@gmail.com).

Dependencies such as aiml keep their own licenses (MIT).
