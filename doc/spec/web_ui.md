# kontor web UI — specification

Status: **DRAFT** (2026-11-25). Spec first, then tests, then implementation.
Where this chapter and the implementation disagree, this chapter wins.

kontor serves a WebAssembly application from its own HTTP port. With it a
person configures kontor from the browser — users and tokens, retention
times, a few runtime settings — and gets a human-readable overview of what
kontor holds and what can be installed from it.

Requirement ids are `FW-<n>`. "UI" is the browser application, "backend" is
`kontor` itself.

## 1. Scope

In scope:

- **FW-01** Overview (catalog) of everything kontor stores: exodus projects
  and their versions (aiml tools among them), generic files, OCI
  repositories and tags, cosmos layer runs.
- **FW-02** User and token management (local users; tokens of every
  identity source).
- **FW-03** Retention: policies, a dry run that shows what a policy would
  delete, an on-demand run, a scheduled run, and the log of past runs.
- **FW-04** Runtime settings: anonymous role, public URL, custom roles.
- **FW-05** Every UI action is an ordinary REST call that a script can make
  too. The UI has no private API and no rights beyond the caller's.

Out of scope for this chapter (later chapters): webhook administration in
the UI (the REST API stays), LDAP/SAML configuration from the UI (secrets
stay in files), translations (UI texts are English), uploads from the
browser.

## 2. Delivery

- **FW-10** `GET /ui/` and everything below it is the UI, served from a
  directory of static files: `index.html`, `kontor-ui.js`, `kontor-ui.wasm`
  (and whatever else the build emits). `GET /` redirects (`302`) to `/ui/`.
  `GET /ui` redirects to `/ui/`.
- **FW-11** The directory is `--ui-dir <path>` or `$KONTOR_UI_DIR`; the
  default is `../share/kontor/ui` relative to the binary, then
  `../lib/aiml/kontor/ui/dist` (where `aiml venv install` puts it: the
  package copy of the source tree, aiml spec/68 F68-54, takes a built
  `ui/dist` along), then `./ui/dist`. Without a UI directory
  kontor runs as before and `/ui/` answers `404`
  `{"error":"the web UI is not installed (--ui-dir)","code":"not_found"}`.
- **FW-12** The UI files need no authorization (they hold no data); every
  data request the UI makes is authorized as usual.
- **FW-13** Caching: `index.html` is sent with `Cache-Control: no-cache`;
  the other files with an `ETag` (the HTTP runtime's validator for
  file responses) and answer a
  matching `If-None-Match` with `304`. `.wasm` is `application/wasm`.
- **FW-14** Security headers on every `/ui/` response:
  `Content-Security-Policy: default-src 'self'; script-src 'self' 'wasm-unsafe-eval'; style-src 'self' 'unsafe-inline'; img-src 'self' data:; frame-ancestors 'none'`,
  `X-Content-Type-Options: nosniff`, `Referrer-Policy: no-referrer`.
- **FW-15** Path traversal: a path that leaves the UI directory (`..`,
  encoded or not, or a symlink pointing out) is `404`.

## 3. Login and sessions

The UI never stores a password. It works with **session tokens**: API tokens
with an expiry, the same kind SAML logins already mint.

- **FW-20** `POST /api/v1/sessions` with HTTP Basic `user:password` (local
  or LDAP) answers `201`
  `{"id","owner","roles","token":"<secret>","expires_ms"}` — the same shape
  as `POST /api/v1/tokens`; the secret is the Bearer credential, the id is
  what sign-out revokes. The expiry is
  `auth.session_hours` (default 12). Wrong credentials: `401`, with the same
  delay and message whether the user exists or not. A token as the Basic
  password is refused here (`400`): a session is made from a login, not from
  a token.
- **FW-21** SAML: the UI's "Sign in with SSO" button goes to
  `/api/v1/sso/saml/login?relay=/ui/`; the existing ACS answers with a
  `302` to `/ui/#token=<id>:<secret>`. The UI takes id and secret out of
  the fragment and removes the fragment from the address bar
  (`history.replaceState`).
- **FW-22** The UI keeps the token in memory and in `sessionStorage` (so a
  reload in the same tab stays signed in, a new tab does not). No cookies:
  every request carries `Authorization: Bearer <token>`, so there is no CSRF
  surface.
- **FW-23** "Sign out" is `DELETE /api/v1/tokens/<id>` on the session token,
  then the UI forgets it. A `401` on any call returns the UI to the login
  screen with "Your session has ended".
- **FW-24** Anonymous use: when `auth.anonymous` grants `read`, the UI opens
  on the overview without a login; the login button stays in the header.
  When it is `none`, the UI opens on the login screen.
- **FW-25** `GET /api/v1/whoami` also answers `"rights"`: the actions
  (`read`, `write`, `delete`, `admin`, `webhook_admin`) the caller's roles
  grant. The UI shows a section only when it lists the
  right for it (overview: `read`; users, retention, settings: `admin`).
  Hiding is a convenience — the backend still checks every call (FW-05).
- **FW-26** Expired session tokens are swept: the retention run (§5) deletes
  token files whose `expires_ms` has passed (closes the open point in the
  README "expired token files are not swept").

## 4. Overview (catalog)

- **FW-30** `GET /api/v1/catalog` (right `read`) answers
  ```json
  {
    "kontor": {"public_url": "…", "version": "0.2.0", "disk_bytes": 123, "blob_count": 45},
    "exodus":  [{"name","newest","versions":3,"bytes","tool":true,"updated_ms"}],
    "generic": {"files": 12, "bytes": 3456},
    "oci":     [{"repository","tags":4,"bytes","updated_ms"}],
    "layers":  [{"pipeline","runs":7,"updated_ms"}]
  }
  ```
  `tool` is true when the newest package carries an `aiml.tool.json`
  (aiml spec/68 F68-66), i.e. `aiml venv install` can install it.
- **FW-31** `GET /api/v1/catalog/exodus/<name>` (right `read`): every
  version, newest first in version order (spec/68's ordering), each
  `{"version","published_ms","publisher","sha256","bytes","protected","dependencies":[…],"dependents":[…]}`,
  plus `"install": "aiml venv <dir> install <name> --kontor <public_url> --version <v>"`.
  `dependents` are the projects whose newest manifest depends on this name.
- **FW-32** `GET /api/v1/catalog/generic?prefix=<p>` (right `read`): the
  directory listing below `<p>`: `{"dirs":[…],"files":[{"name","bytes","sha256","published_ms","publisher"}]}`.
- **FW-33** `GET /api/v1/catalog/oci/<repository>` (right `read`): tags
  with digest, media type, size and `published_ms`.
- **FW-34** Publish metadata: from this chapter on, every successful
  publish (generic PUT, exodus manifest/package PUT, OCI manifest PUT)
  writes `published_ms` and `publisher` (the principal's name) next to the
  object: `exodus/<name>/<version>/meta.json` and
  `generic/<path>/meta.json` (next to `blob.sha256`), each
  `{"published_ms","publisher"}`. Objects
  from before have `published_ms` from the file's mtime and
  `publisher: null`.
- **FW-35** The UI's overview: one table per repository type with a text
  filter; a project row opens its version list (FW-31) with the dependency
  edges, the rebuild impact (`/api/v1/impact`) and the install command with a
  copy button. Sizes are shown human-readable (KiB/MiB/GiB, base 1024),
  times as local date and time plus "3 days ago".

## 5. Retention

Retention is **opt-in**: without a policy nothing is ever deleted.

### 5.1 Policies

- **FW-40** Policies live in `data/config/retention.yaml` and are read and
  written through `GET`/`PUT /api/v1/retention` (right `admin`; `PUT`
  validates the whole document and replaces it; invalid → `400` with the
  first error and its path, nothing written).
  ```yaml
  schedule: "03:00"          # UTC, daily; "" = only on demand
  rules:
    - repo: exodus           # exodus | generic | oci
      match: "*"             # glob over the project name / generic path / OCI repository
      keep_last: 10          # newest N versions (exodus), tags (oci); optional
      max_age_days: 180      # delete what is older; optional
    - repo: generic
      match: "ci-cache/**"
      max_age_days: 14
    - repo: oci
      match: "cosmos-layers/*"
      keep_last: 20
      untagged_after_days: 2 # manifests without a tag
  ```
- **FW-41** The **first** rule whose `repo` and `match` fit an object
  decides; an object no rule fits is kept. A rule needs at least one of
  `keep_last`, `max_age_days`, `untagged_after_days`. With both `keep_last`
  and `max_age_days` a version is deleted only when it is outside the newest
  N **and** older than D days.
- **FW-42** **Never deleted**, whatever the rules say:
  1. the newest version of every exodus project and the newest tag of every
     OCI repository;
  2. an exodus version that the newest manifest of another project depends
     on with exactly that version;
  3. an object marked protected —
     `PUT`/`DELETE /api/v1/protected?repo=<r>&name=<n>&version=<v>` (right
     `admin`; `version` empty for generic files), listed by
     `GET /api/v1/protected` `{"protected":[{"repo","name","version"}]}`;
     stored in `data/config/protected.txt`.
  A dry run lists these as `kept` with the reason (`newest`, `dependency`,
  `protected`).
- **FW-43** Age is `now − published_ms` (FW-34).

### 5.2 Running

- **FW-44** `POST /api/v1/retention/preview` (right `admin`, optional body:
  a policy document to try instead of the stored one) answers
  `{"delete":[{"repo","name","version","bytes","rule"}],"kept":[{…,"reason"}],"bytes":N}`
  and changes nothing. `kept` lists every object the policy leaves, each
  with one reason, first that applies: `newest`, `dependency`, `protected`
  (FW-42), `no_rule` (no rule fits, or it sets no limit for this kind of
  object), `keep_last` (within the newest N), `max_age` (not old enough).
  Generic files have no versions, so a generic rule needs `max_age_days`;
  `untagged_after_days` is for oci rules only. An OCI tag's age order is
  `published_ms`; an exodus project's is version order.
- **FW-45** `POST /api/v1/retention/run` (right `admin`) applies the stored
  policy and answers `202 {"run":"<id>"}`; the run happens on its own
  thread, under the store lock per deleted object, so uploads keep working.
  One run at a time: a second one while it runs is `409`.
- **FW-46** A run deletes the selected objects, then sweeps unreferenced CAS
  blobs (mark and sweep over every manifest, package, generic file and OCI
  manifest; a blob younger than 24 hours is kept, so an upload in progress
  is not hit), then expired session tokens (FW-26). A blob's age is its
  file mtime; an upload that lands on an existing blob refreshes it. A
  `cas/<aa>/` directory the sweep empties goes too.
> **Fixed (2026-11-30):** the sweep counted the 24 hours from the first run
> that saw a blob unreferenced, so a run never removed anything it had not
> already seen a day before; now it is the blob's mtime. `bytes_freed` was
> the sum of the deleted objects' sizes; it is now measured (FW-49).
> Finding: `doc/findings/2026-11-30-retention-sweep.md`.

- **FW-47** Every deleted **exodus** version leaves a **tombstone**
  (`exodus/<name>/<version>/tombstone.json`
  `{"deleted_ms","by","reason"}`, manifest and package removed): `GET` answers
  `410 {"code":"gone"}`, and a new `PUT` of the same version stays `409` —
  for anyone without the `admin` right a version number is never reused
  (reproducibility, matching "a published version is not overwritten").
- **FW-47a** **Admins may overwrite and rewrite** (owner's decision,
  2026-11-25): a caller with the `admin` right may `PUT` the manifest or
  package of a published version again (it is replaced) and of a deleted
  version (the tombstone goes, the version is live again). Everyone else
  gets `409` as before. Exodus deletes remove the version from the
  graph; if it was the newest, the graph is reloaded. Generic files and OCI
  tags leave no tombstone (both may be written again, as today).
- **FW-48** Each deletion emits the webhook event `artifact.deleted`
  `{"repo","name","version","reason":"retention"|"manual"}`.
- **FW-49** `GET /api/v1/retention/runs` (right `admin`): the last 50 runs,
  `{"run","started_ms","finished_ms","trigger":"schedule"|"manual","by","deleted","bytes_selected","bytes_freed","sessions_swept","errors":[…]}`.
  `bytes_selected` is the sum of the deleted objects' sizes (the preview's
  `bytes`); `bytes_freed` is what the sweep actually removed from `data/cas`.
  They differ by design: a deleted pointer frees nothing while another one
  shares its blob, and a blob younger than 24 hours waits for a later run.
- **FW-50** Manual delete outside retention:
  `DELETE /exodus/<name>/<version>` (right `delete`) — the same tombstone,
  protection and event rules; `409` for a version FW-42 protects, with the
  reason.

### 5.3 In the UI

- **FW-51** The retention page edits the rules as a list (add, remove, move
  up/down, fields per rule), shows "Preview" (FW-44 with the edited,
  unsaved document) as a table of what would go and how many bytes are
  freed, then "Save" and "Run now". The run log is a table below.

## 6. Settings

- **FW-60** `GET`/`PUT /api/v1/settings` (right `admin`):
  `{"public_url","anonymous","session_hours","roles":{"ci":["read","write"]}}`.
  Stored in `data/config/settings.yaml`; a key set there **overrides** the
  same key of `kontor.yaml` (which stays the file an operator writes by
  hand, with its comments). `GET` also says where each value comes from:
  `"source":{"anonymous":"settings"|"kontor.yaml"|"default", …}`.
- **FW-61** Changes take effect for the next request, without a restart.
- **FW-62** Guard rails: built-in roles cannot be redefined; a role in use
  by a user or token cannot be removed (`409`, naming who uses it); the last
  user with `admin` cannot lose it or be deleted (`409`) — the bootstrap
  token does not count as that user.

## 7. Users and tokens in the UI

- **FW-70** Users page: table of users (name, source, roles), "New user"
  (name, password twice, roles as checkboxes from the known roles), "Change
  roles", "Reset password", "Delete" with confirmation. Uses the existing
  `/api/v1/users` endpoints; `POST` replaces, so the UI sends the full user.
  LDAP/SAML users are shown read-only (their roles come from groups).
- **FW-71** Tokens page: own tokens (admin: all) with label, owner, roles,
  created, expiry; "New token" shows the secret **once** with a copy button
  and a warning; "Revoke" with confirmation.
- **FW-72** Password field input is masked; the UI never logs request
  bodies.

## 8. The UI program

Toolchain: **aiml → wasm32** (decided 2026-11-25 by the owner). The UI is
an aiml program, `ui/kontor_ui.aiml`, drawn with aiml's UI widgets
(aiml spec/44_3) on a canvas and compiled with aiml's wasm32 target
(emscripten, the frame loop of aiml `doc/wasm_frame_loop.md`).

- **FW-79** **Structure** (owner's rule, 2026-11-25): the UI program is one
  `- classgroup:` (aiml spec/58) from its first commit — instances such as
  `api` (HTTP client and session), `state` (catalog, users, retention model),
  `router` and one instance per page, wired by `sees` edges; the entry point
  only does `{new: KontorUi}` and runs it. **No globals except constants**
  (`decl: [..., { const: true }]`); everything mutable is a member of a group instance. The same
  rule holds for the backend code this chapter adds (retention runner,
  catalog, settings): new state lives in classes, not in `- decl:` at file
  scope.
- **FW-80** Source in `ui/`, build output in `ui/dist/` (not committed).
  The UI is built in kontor's CI and shipped in the same release/venv
  install as the binary: `ui/build.sh` before `aiml venv install` puts it
  into the package directory (FW-11).
- **FW-81** The UI's state and API client are a layer of their own,
  separate from drawing, so they can be tested without a browser (§9).
- **FW-82** Works in the current Firefox and Chromium at 1280×800 and down
  to 800 px width; keyboard navigation through every form (Tab, Enter,
  Escape closes a dialog).
- **FW-83** Size budget: the wasm file ≤ 3 MiB gzip-compressed; first
  render ≤ 2 s on a local network.
- **FW-84** **Look** (owner, 2026-11-26: "fix the layout and give it a proper
  colour and layout language"): the dark palette of cosmos
  (background `#0A0D14`, panels `#111824` with a `#243043` border, text
  `#DFE6EF`, captions `#8796A8`, accent `#E8C060`; green, red and yellow as
  in cosmos' run states). A sidebar on the left (FW-87) and a top bar with
  the breadcrumb; a footer with the last message and the transfer state;
  pages made of panels with an upper-case caption, lists as tables with
  column captions and a rule between rows.
- **FW-87** **Layout like an artifact repository browser** (owner,
  2026-11-29: kontor modelled on JFrog's layout and interaction, no logos
  or brand styling). A 200 px sidebar: "Artifacts", then under
  ADMINISTRATION "Users", "Retention", "Settings",
  the account and "Sign out" at its foot; the active entry has an accent
  bar. A top bar names where one is ("Artifacts / exodus / cosmos",
  "Administration / Users"). The Artifacts page keeps the four key figures
  on top; below, a repository tree on the left (320 px) and the detail of
  the picked node on the right. The tree's roots are the repositories
  (exodus with its project count, generic with its file count, images with
  the container image repositories and their tag counts); an exodus
  project opens into its versions (newest marked), a generic folder into
  its folders and files, an image repository into its tags (versions first,
  newest on top, then commits); a picked tag's detail shows the command that
  fetches it and its layers with their sizes. A click on a closed row opens
  and picks it; a click on an open project or folder closes it, so a folder's
  click lists the folder above it. A list with more rows than fit has a
  scrollbar at its right edge (wheel, dragging, or a click beside the thumb). The detail shows a project's install command and its
  version table, or a generic folder's listing; picking a version in the
  tree or the table marks its row and puts that version into the install
  command. Same layout in cosmos (doc/spec/107 of cosmos), so both tools
  read alike.
- **FW-88** **Language** (owner, 2026-12-02: everything in kontor, ufo and cosmos is
  English; the GUIs can be switched to German with aiml's vocab feature). The UI is
  written in English. `ui/assets/vocab/languages.json` and `vocab.json` (aiml spec/44_8)
  carry the German texts; every drawn text and button label goes through
  `vocab.lookup`, and messages with values are translated whole with placeholders
  (`ui_fmt("User {1} saved", name)`), so a translation can put the value where its
  grammar wants it. A button at the sidebar's foot switches between English and
  Deutsch; the choice is kept in localStorage (`kontor.lang`). A text missing from the
  vocabulary stays English.
- **FW-85** Layout is drawn, not flowed: the view draws with
  `ui.draw_rect`/`ui.draw_text` at window pixels and tests its own clicks;
  only the text fields are aiml widgets, each in a grid cell of its own.
  Reason (measured with aiml 1.0.2.8): a grid widget is as wide as its
  cell, `ui.same_line` places the next widget on top of the previous one,
  and a cell paints a default background — the first UI showed one button
  of each row and hid the rest. A field whose value the program changes
  (Edit, a page loaded again) gets a new widget id, because aiml keeps a
  text field's buffer by id and ignores the value passed in later.
- **FW-86** The UI font is `ui/assets/fonts/ui.ttf` (DejaVu Sans, its
  license allows redistribution), found by stem through the asset registry
  (aiml spec/44_7) and preloaded into the bundle (`kontor-ui.data`). Without
  it (a native run without `--asset-roots`) the UI falls back to aiml's
  built-in font. `boot.js` sizes the canvas' backing store to the page, one
  pixel per CSS pixel: the engine reads that size as the window size.

It needs from aiml (tracked there, spec first):

- **FW-90** `http.fetch(method, url, headers, body) → string` plus
  `http.fetch_status() → i32`: `headers` is "Name: value" lines, the body
  comes back whatever the status, the status is 0 when nothing answered;
  `window.fetch` on wasm32, the http client natively (aiml spec/32_2
  F32-2-60…65).
- **FW-91** `ui.password_input` (draws one bullet per character, returns the
  real text) and `ui.password_mask` (aiml spec/44_3 F44-3-20/21); copy
  buttons use the existing `input.clipboard_set`.
- **FW-92** The aiml release carries the wasm32 runtime (`libaiml_wasm.a`)
  and names the emsdk version it was built with, so kontor's CI builds the
  UI out of the aiml release like it builds the binary.
- **FW-93** `storage.session_get/session_set/session_remove` (sessionStorage)
  and `storage.hash/set_hash` (the URL fragment, set without a history
  entry) for FW-21, FW-22 (aiml spec/23_2).
- **FW-94** The HTTP runtime's file responses answer a matching
  `If-None-Match` (`*`, a list, or a weak tag) with `304` and no body, for
  FW-13 (aiml spec/32_2 F32-2-66).

FW-90…FW-94 are implemented in aiml PR #5. The browser login needs
`base64.encode` in the wasm32 runtime too (aiml PR #6).

## 9. Tests

- **FW-100** `tests/test_retention.aiml` (unit): the selection function —
  versions with dates, dependencies and protections in, delete/kept sets out
  — covers FW-41, FW-42 (all three reasons), FW-43, the `keep_last` +
  `max_age_days` conjunction and "no rule → kept".
- **FW-101** `tests/webui.sh` (e2e against the built `./kontor`, like
  `e2e.sh`): static delivery (FW-10…FW-15, incl. traversal and the
  missing-UI case), sessions (FW-20, FW-23, FW-26), catalog (FW-30…FW-34),
  retention preview/run/tombstones/events/log (FW-44…FW-50), settings and
  guard rails (FW-60…FW-62), and a `403` for every admin endpoint called
  with a `reader` token.
- **FW-102** UI logic test, without a browser: the UI's state/API layer
  (FW-81), run natively by the compiler against a running kontor: log in, list the catalog, create a user,
  edit a retention rule and preview it, sign out.
- **FW-103** Browser smoke test in CI (headless Chromium, Playwright):
  `/ui/` loads with no console errors and no CSP violations, login works,
  the overview lists a published project.
- **FW-104** CI: `tests/run_all.sh` runs FW-100 and FW-101; a `web-ui` job
  builds the UI and runs FW-102 and FW-103.

## 10. Order of work

1. Backend (§3–§7 endpoints) with FW-100/FW-101 — independent of the UI
   toolchain.
2. aiml prerequisites FW-90…FW-93.
3. The UI (§8) with FW-102/FW-103.

## Open points

- Whether tombstones (FW-47) should be purgeable by an admin to allow a
  version number to be reused.
