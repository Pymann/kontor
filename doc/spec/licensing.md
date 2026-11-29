# kontor as license server, and the license package — specification

Status: implemented (2026-11-29).  Requirement ids are `LIC-<n>`.

A tool written in aiml checks at start that its user has a license: a trial
of 30 days or a year.  kontor keeps the licenses and signs short **leases**;
the package `@kontor/lib/license` is the check a tool imports.  Any aiml tool
can use it — cosmos, ufo, kontor itself, or a customer's own.

```
tool start ──► lib/license: cached lease valid and younger than refresh_hours?
                   │ yes → run
                   │ no
                   ▼
               POST /api/v1/license/check  (license key)  ──► kontor
                   │ 200 lease (Ed25519-signed) → store, run
                   │ 401/403 → delete cached lease, exit 3
                   │ no answer → cached lease still valid? run : exit 3
```

## 1. Licenses (kontor)

- **LIC-01** A license is a record `<data>/licensing/licenses/<id>`:
  `id` (`lic-<12 hex>`), `customer`, `contact`, `plan` (`trial` | `annual`),
  `products` (the tools it covers), `created_ms`, `valid_until_ms`,
  `lease_days`, `max_machines` (0 = no limit), `status` (`active` | `revoked`).
- **LIC-02** Defaults: `trial` 30 days with leases of 1 day (so that it ends
  on time); `annual` 365 days with leases of 7 days.  `days` and `lease_days`
  override them (1..3660, 1..90).
- **LIC-03** The **license key** is `kl_` + 64 hex characters (256 bit), shown
  once in the answer to the create.  Only its sha256 is stored
  (`<data>/licensing/keys/<sha256>` → id).  It is no kontor API token: it opens
  the check and nothing else.
- **LIC-04** The **signing key** is an Ed25519 key made on first use,
  `<data>/licensing/signing.key` (base64url, 32 bytes).  Back it up: a new key
  makes every tool that compiled in the old public key refuse the leases.

| Method | Path | Right | |
|---|---|---|---|
| POST | `/api/v1/licenses` | admin | `{customer, contact?, plan, products[], days?, lease_days?, max_machines?}` → `201 {license, key}` |
| GET | `/api/v1/licenses` | admin | `{licenses: […]}` |
| GET | `/api/v1/licenses/<id>` | admin | one license |
| POST | `/api/v1/licenses/<id>/extend` | admin | `{days}` (default 365), from the current end or from today when it is over |
| POST | `/api/v1/licenses/<id>/revoke` | admin | no new leases from now on |
| POST | `/api/v1/license/check` | license key | the lease, §2 |
| GET | `/api/v1/license/public-key` | – | `{algorithm: "ed25519", public_key}` |

A shown license carries, besides the record: `state` (`active`, `expired`,
`revoked`), `days_left`, `valid_until` (UTC text) and `machines` (how many
machines fetched a lease).

## 2. Leases

- **LIC-10** `POST /api/v1/license/check` with `Authorization: Bearer <key>`
  and `{product, version, machine}`; `machine` is a sha256 hex digest (the
  package sends sha256 of `/etc/machine-id`, never the id itself).
- **LIC-11** Answers: `200 {lease, license, customer, plan, valid_until_ms,
  lease_until_ms}`; `401 license_missing` (unknown key); `403
  license_revoked`, `license_expired`, `wrong_product`, `limit_reached` (a new
  machine beyond `max_machines`); `400` for a malformed machine.  Errors are
  `{"error", "code"}`.
- **LIC-12** A lease is `<payload>.<signature>`, both base64url.  The payload
  is JSON: `v`, `license`, `customer`, `plan`, `products`, `product`,
  `version`, `machine`, `issued_ms`, `lease_until_ms`, `valid_until_ms`.  The
  signature is Ed25519 over the payload's bytes.
- **LIC-13** `lease_until_ms` = now + `lease_days`, never after
  `valid_until_ms`.  It is the **grace period**: how long a machine keeps
  running when kontor cannot be reached, and the longest a revoke takes to
  reach a machine that does not ask again.
- **LIC-14** Every machine that got a lease is recorded with its last time
  (`<data>/licensing/machines/<id>/<machine>`).

## 3. The package (`lib/license/license.aiml`)

```yaml
- import: "@kontor/lib/license/license.aiml"
- decl: [vendor, kontor.license.Vendor]
- set: [vendor.product, "cosmos"]
- set: [vendor.version, "1.4.0"]
- set: [vendor.server, "https://licenses.example.com"]
- set: [vendor.public_key, "<GET /api/v1/license/public-key>"]
- decl: [guard, ptr<kontor.license.Guard>, { new: kontor.license.Guard }]
- set: [guard.vendor, vendor]
- call: [guard.require]                      # exit 3 without a license
```

- **LIC-20** `kontor.license.check(vendor) → Status` never exits;
  `kontor.license.require(vendor)` writes the reason to stderr and exits with
  3.  `kontor.license.Guard` (member `vendor`, methods `check`, `require`) is
  the same as an object, for a `main` that has to instantiate a class of
  another file (aiml spec/49).  `Status`: `valid`, `reason`, `message`, `source` (`cache` | `server`),
  `license_id`, `customer`, `plan`, `valid_until_ms`, `lease_until_ms`,
  `issued_ms`.
- **LIC-21** Reasons: `ok`, `no_key`, `license_missing`, `license_expired`,
  `license_revoked`, `limit_reached`, `wrong_product`, `bad_lease`,
  `lease_expired`, `unreachable`, `clock`, `server_error`.
- **LIC-22** Where things are: the key from `$KONTOR_LICENSE_KEY` (the name is
  `vendor.key_env`), else `<cache>/<product>.key`, else `<cache>/license.key`.
  The cache directory is `vendor.cache_dir`, else `$KONTOR_LICENSE_DIR`, else
  `$AIML_VENV/var/license`, else `~/.cache/kontor-license`.  It holds
  `<product>.lease` and `<product>.seen`.  `$KONTOR_LICENSE_SERVER` overrides
  `vendor.server` (a lease still has to carry the compiled-in key's signature).
- **LIC-23** A cached lease is used without asking while it is valid and
  younger than `vendor.refresh_hours` (24).  Older, kontor is asked; with no
  answer the cached lease carries on until its `lease_until_ms`.  In the last
  2 days of that, `require` warns on stderr.
- **LIC-24** A refusal (401/403) deletes the cached lease: a revoked or expired
  license stops at the next start that reaches kontor.
- **LIC-25** **Clock.**  `<product>.seen` is the latest time the machine has
  seen.  A clock more than 5 minutes behind it never counts as a valid cache;
  without kontor the check fails with `clock`.
- **LIC-26** The signature check uses OpenSSL's libcrypto over aiml's FFI
  (spec/35, `lib/license/ed25519.aiml`); a tool links `crypto`, as every aiml
  program already does.

## 4. Limits

The check runs in the tool, so whoever has the source can remove it.  It
holds back honest users after a trial or after the year; it does not stop a
determined one.  Shipping built tools instead of sources raises the effort, it
does not remove it.

## 5. Tests

`tests/test_license.aiml` (Ed25519 against RFC 8032 §7.1, leases: valid, run
out, license over, other machine, other product, other key, swapped payload;
cache, clock, no key, server down; records: create, key lookup, revoke) and
`tests/license.sh` (the example `examples/license-demo` against a running
kontor: administration, the check endpoint, valid key, forged lease, kontor
down, clock set back, machine limit, extend, revoke, annual license; downloads:
anonymous, valid key, revoked key, unknown key, admin, free file, other
product, exodus package).

## 6. The Pymann tools (cosmos, ufo, kontor)

- **LIC-40** cosmos, ufo and kontor are sold together (LICENSE §3a) and take
  their vendor data from `lib/license/pymann.aiml`:
  `kontor.license.pymann_vendor(product, version)` with the server
  `pymann_server()` and the key `pymann_public_key()`.  cosmos checks in its
  daemon's `main`, ufo before its command line runs, kontor after setup.
- **LIC-41** While `pymann_public_key()` is empty the vendor has `enforce` 0:
  `check` answers `valid` with the reason `unchecked`, and `require` lets the
  tool run.  Filling in the server and the key switches the check on for every
  build made from then on.  There is no switch to turn it off at run time.
- **LIC-42** A kontor whose own signing key is the compiled-in key is the
  license server itself and does not ask itself.
- **LIC-43** cosmos and ufo import `@kontor/...`: their venv needs kontor
  installed before they are built (`aiml venv <venv> install kontor --git
  https://github.com/Pymann/kontor`).  Once the check is on, CI needs a key in
  `KONTOR_LICENSE_KEY`.

## 7. Downloads bound to a license

- **LIC-30** `<data>/kontor.yaml` names what a license protects:

  ```yaml
  licensing:
    products:
      cosmos: ["generic/releases/cosmos/**", "exodus/cosmos/*"]
  ```

  An item is `generic/<path>` for generic files and `exodus/<name>/<version>`
  for exodus packages; the patterns are globs.  An item no pattern matches is
  not protected.
- **LIC-31** A license key is also a download credential:
  `Authorization: Bearer kl_…` (or `KONTOR_TOKEN=kl_…` for the tools).  It
  authenticates as the license, with the anonymous role (`reader` when
  anonymous access is off), and gets a protected item only while its license is
  active, not past its end and covers the item's product.  Otherwise `403` with
  `license_revoked`, `license_expired` or `wrong_product`.
- **LIC-32** Users and tokens with the right `write` (publishers, admins) get
  protected items without a license.  Anyone else gets `401` (anonymous) or
  `403` (a user or token) with the code `license_required`.  Listings and
  manifests stay open; OCI `/v2` blobs are not gated yet.
