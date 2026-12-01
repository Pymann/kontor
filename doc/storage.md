# Storage and data flows

kontor keeps everything in its data directory.  There is no database: the
directory **is** the key-value store.  A key is a path, a value is a small
JSON (or text) file, written to `tmp/` first and then renamed, so a crash
never leaves half a record.  Large bytes go to a content-addressed store
(CAS) and are referenced by their sha256.

This page shows the namespaces, which endpoints read and write them, and the
main flows.  The rights model is in [spec/permissions.md](spec/permissions.md).

## 1. Namespaces

```mermaid
flowchart LR
  subgraph config["Configuration"]
    KY["kontor.yaml<br/>operator file: auth, roles, repos, tls, limits"]
    ST["config/settings.yaml<br/>set by the UI/API, wins over kontor.yaml"]
    RT["config/retention.yaml<br/>retention policy"]
    PR["config/protected.txt<br/>objects retention never deletes"]
  end
  subgraph auth["Identity and rights"]
    US["auth/users/&lt;name&gt;<br/>roles, PBKDF2 hash, source"]
    TK["auth/tokens/&lt;sha256(secret)&gt;<br/>id, owner, label, roles, expires_ms"]
  end
  subgraph artifacts["Artifacts (pointers)"]
    GP["generic/&lt;path&gt;/blob.sha256<br/>+ meta.json"]
    EX["exodus/&lt;name&gt;/&lt;version&gt;/<br/>exodus.json, package.sha256,<br/>meta.json, tombstone.json"]
    OT["oci/repos/&lt;repo&gt;/tags/&lt;tag&gt;<br/>manifest digest"]
    OM["oci/repos/&lt;repo&gt;/manifests/&lt;hex&gt;<br/>membership + media type"]
    OU["oci/uploads/&lt;uuid&gt;<br/>open upload sessions"]
  end
  CAS[("cas/&lt;aa&gt;/&lt;sha256&gt;<br/>blob bytes, deduplicated")]
  subgraph ops["Operations"]
    HS["hooks/subs/&lt;id&gt;"]
    HQ["hooks/queue/&lt;delivery&gt;"]
    HL["hooks/log/&lt;sub&gt;/&lt;delivery&gt;[.body]"]
    RR["retention/runs/&lt;id&gt;.json"]
    LI["licensing/licenses/&lt;id&gt;, keys/&lt;sha256&gt;,<br/>machines/&lt;id&gt;/&lt;hash&gt;, signing.key"]
  end
  TMP["tmp/<br/>atomic writes, request spool"]

  GP -- sha256 --> CAS
  EX -- package.sha256 --> CAS
  OT -- digest --> CAS
  OM -- hex --> CAS
  TMP -. rename .-> CAS
```

| Namespace | Key | Value | Written by |
|---|---|---|---|
| `kontor.yaml` | – | YAML, by hand | the operator (never by kontor) |
| `config/settings.yaml` | – | JSON: `public_url`, `anonymous`, `session_hours`, `roles` (groups), `repos` | `PUT /api/v1/settings` |
| `auth/users/` | user name | `{"name","password":"pbkdf2$…","roles":[…],"source"}` | `POST/DELETE /api/v1/users` |
| `auth/tokens/` | sha256 of the secret | `{"id","owner","label","roles":[…],"created_ms","expires_ms"?}` | `POST/DELETE /api/v1/tokens`, `POST /api/v1/sessions`, SAML, bootstrap |
| `generic/` | artifact path | `blob.sha256`, `meta.json` | `PUT/DELETE /generic/…`, retention |
| `exodus/` | name/version | manifest, package pointer, meta, tombstone | `PUT /exodus/…`, `DELETE /exodus/…`, retention |
| `oci/repos/` | repository | tags, manifest membership | `/v2/…` |
| `cas/` | sha256 | bytes | every upload; the sweep removes orphans |
| `hooks/` | subscription, delivery | JSON, payload bytes | `/api/v1/webhooks…`, every event, the delivery worker |
| `licensing/` | license id, key hash | JSON | `/api/v1/licenses…`, `POST /api/v1/license/check` |
| `config/retention.yaml`, `config/protected.txt`, `retention/runs/` | – | policy, list, run log | `/api/v1/retention…`, `/api/v1/protected` |

## 2. Endpoints and the namespaces they touch

Solid arrows write, dashed arrows read.

### Artifacts

```mermaid
flowchart LR
  subgraph api["Endpoints"]
    G1["PUT /generic/*"]
    G2["GET, HEAD /generic/*"]
    G3["DELETE /generic/*"]
    G4["GET /api/v1/list/generic<br/>GET /generic/dir/<br/>GET /api/v1/catalog/generic"]
    E1["PUT /exodus/n/v/exodus.json<br/>PUT /exodus/n/v/package"]
    E2["GET /exodus/n/v/…"]
    E3["DELETE /exodus/n/v"]
    E4["GET /api/v1/list/exodus[/n]<br/>/api/v1/catalog, /graph, /impact"]
    O1["POST, PATCH, PUT /v2/…/blobs/uploads"]
    O2["PUT, DELETE /v2/…/manifests/ref"]
    O3["GET, HEAD /v2/… blobs, manifests, tags<br/>/v2/_catalog, /api/v1/layers/…"]
  end
  GEN["generic/"]
  EXO["exodus/"]
  OCI["oci/repos/"]
  UPL["oci/uploads/"]
  CAS[("cas/")]
  HQ["hooks/queue/"]

  G1 --> CAS
  G1 --> GEN
  G1 --> HQ
  G2 -.-> GEN
  G2 -.-> CAS
  G3 --> GEN
  G3 --> CAS
  G3 --> HQ
  G4 -.-> GEN
  E1 --> EXO
  E1 --> CAS
  E1 --> HQ
  E2 -.-> EXO
  E2 -.-> CAS
  E3 --> EXO
  E3 --> HQ
  E4 -.-> EXO
  O1 --> UPL
  O1 --> CAS
  O2 --> OCI
  O2 --> HQ
  O3 -.-> OCI
  O3 -.-> CAS
```

### Identity, rights, settings

```mermaid
flowchart LR
  subgraph api["Endpoints"]
    U1["POST /api/v1/users"]
    U2["DELETE /api/v1/users/name"]
    U3["GET /api/v1/users"]
    T1["POST /api/v1/tokens"]
    T2["GET /api/v1/tokens"]
    T3["DELETE /api/v1/tokens/id"]
    S0["POST /api/v1/sessions<br/>POST /api/v1/sso/saml/acs"]
    W["GET /api/v1/whoami"]
    S1["GET /api/v1/settings"]
    S2["PUT /api/v1/settings"]
    ANY["every request<br/>(Authorization header)"]
  end
  USR["auth/users/"]
  TOK["auth/tokens/"]
  SET["config/settings.yaml"]
  KY["kontor.yaml"]
  MEM["AccessControl in memory<br/>roles (groups), repos, anonymous"]

  U1 --> USR
  U2 --> USR
  U3 -.-> USR
  T1 --> TOK
  T2 -.-> TOK
  T3 --> TOK
  S0 --> TOK
  S2 --> SET
  S2 --> MEM
  S1 -.-> MEM
  S1 -.-> SET
  KY -. "start" .-> MEM
  SET -. "start" .-> MEM
  ANY -.-> TOK
  ANY -.-> USR
  ANY -.-> MEM
  W -.-> MEM
```

Users and tokens are read from disk on every request, so a change takes effect
at once.  Groups, repos and the anonymous role live in memory: loaded at start
from `kontor.yaml`, then `config/settings.yaml` on top, and replaced in place by
`PUT /api/v1/settings`.

### Operations

```mermaid
flowchart LR
  subgraph api["Endpoints and workers"]
    H1["POST, DELETE /api/v1/webhooks…"]
    H2["POST …/test, …/redeliver"]
    H3["GET /api/v1/webhooks, …/deliveries"]
    WK["delivery worker (thread)"]
    R1["GET, PUT /api/v1/retention"]
    R2["POST /api/v1/retention/preview"]
    R3["POST /api/v1/retention/run<br/>+ schedule every 30 s"]
    R4["GET, PUT, DELETE /api/v1/protected"]
    L1["POST /api/v1/licenses, …/extend, …/revoke"]
    L2["POST /api/v1/license/check"]
  end
  HS["hooks/subs/"]
  HQ["hooks/queue/"]
  HL["hooks/log/"]
  RP["config/retention.yaml"]
  PT["config/protected.txt"]
  RR["retention/runs/"]
  ART["generic/, exodus/"]
  CAS[("cas/")]
  TOK["auth/tokens/ (expired sessions)"]
  LIC["licensing/"]

  H1 --> HS
  H2 --> HQ
  H3 -.-> HS
  H3 -.-> HL
  WK -.-> HQ
  WK --> HL
  WK --> HQ
  R1 --> RP
  R2 -.-> RP
  R2 -.-> ART
  R3 --> ART
  R3 --> CAS
  R3 --> TOK
  R3 --> RR
  R4 --> PT
  R2 -.-> PT
  L1 --> LIC
  L2 -.-> LIC
  L2 --> LIC
```

## 3. Flows

### Deciding a request

Every endpoint asks the same question: may this caller do this action on this
resource?

```mermaid
flowchart TD
  A["Authorization header"] --> B{"kind"}
  B -- none or Basic empty --> AN["anonymous<br/>roles = auth.anonymous"]
  B -- "Bearer kl_…" --> LK["license key<br/>licensing/keys/sha256"]
  B -- Bearer token --> TK["auth/tokens/sha256(secret)<br/>expiry checked"]
  B -- "Basic user:secret" --> BT{"secret is a token<br/>of that user?"}
  BT -- yes --> TK
  BT -- no --> PW["auth/users/name<br/>PBKDF2"]
  PW -- not local --> LD["LDAP bind<br/>groups → auth.group_roles"]
  AN --> R["roles, e.g. team-aiml, reader@kunde-x"]
  TK --> R
  PW --> R
  LD --> R
  LK --> R
  R --> GR["grants: each role entry × its actions<br/>role@scope and action@scope"]
  GR --> SC["scope → prefixes<br/>repo name: repos map or default<br/>generic/n, oci/n, exodus/n"]
  SC --> M{"some grant covers<br/>generic/path, exodus/name, oci/repo<br/>at a path boundary?"}
  M -- yes --> OK["handler runs"]
  M -- "no, no or bad credentials" --> E401["401 + Basic challenge"]
  M -- no, authenticated --> E403["403 requires the right on resource"]
```

### Publishing a generic file

```mermaid
sequenceDiagram
  autonumber
  participant C as Client (CI)
  participant K as kontor
  participant T as tmp/
  participant A as auth/, settings
  participant S as cas/
  participant G as generic/path/
  participant Q as hooks/queue/
  participant W as delivery worker
  C->>K: PUT /generic/aiml/v1/a.tgz (Bearer, X-Checksum-Sha256)
  K->>T: body spooled while it arrives
  K->>A: token → roles → write on generic/aiml/v1/a.tgz?
  A-->>K: allowed
  K->>K: sha256 of the body, compared with the header
  K->>S: rename into cas/aa/sha256 (or keep the existing blob)
  K->>G: blob.sha256 and meta.json (publisher, time)
  K->>Q: artifact.published for each subscription
  K-->>C: 201 {path, sha256, size}
  W->>Q: picks due deliveries
  W->>W: POST signed payload, retries 1 s … 10 min
```

### Pushing an OCI image

```mermaid
sequenceDiagram
  autonumber
  participant C as docker, skopeo, cosmos
  participant K as kontor
  participant U as oci/uploads/
  participant S as cas/
  participant R as oci/repos/repo/
  C->>K: POST /v2/repo/blobs/uploads/
  K->>U: session uuid (write on oci/repo checked)
  C->>K: PATCH chunks, PUT ?digest=sha256:…
  K->>S: blob after the digest matches
  K->>U: session removed
  C->>K: PUT /v2/repo/manifests/tag
  K->>S: manifest bytes (its blobs must exist)
  K->>R: manifests/hex and tags/tag
  K-->>C: 201, Docker-Content-Digest
  Note over K,R: A reader scoped to some repos gets a blob only<br/>when a manifest in manifests/ names it (P-07)
```

### Changing rights at run time

```mermaid
sequenceDiagram
  autonumber
  participant UI as Web UI (admin)
  participant K as kontor
  participant ST as config/settings.yaml
  participant M as AccessControl (memory)
  participant US as auth/users/
  UI->>K: PUT /api/v1/settings {repos, roles}
  K->>K: validate prefixes, scoped actions,<br/>groups still held by someone (409)
  K->>ST: write (atomic)
  K->>M: replace groups and repos
  K-->>UI: 200 effective settings
  UI->>K: POST /api/v1/users {name, roles: [team-aiml]}
  K->>K: roles known, scopes valid
  K->>US: users/name
  Note over K,US: next request of that user is decided with the new rights
```

### Retention and the CAS sweep

```mermaid
flowchart LR
  P["config/retention.yaml"] --> PL["planner"]
  PT["config/protected.txt"] --> PL
  GR["dependency graph<br/>(exodus manifests)"] --> PL
  PL --> DEL["delete pointers<br/>generic/…, exodus tombstones"]
  DEL --> SW["sweep: blobs no pointer, tag<br/>or manifest refers to,<br/>older than 24 h"]
  SW --> CAS[("cas/")]
  PL --> SE["expired session tokens"]
  SE --> TOK["auth/tokens/"]
  DEL --> RUN["retention/runs/id.json"]
  DEL --> HQ["hooks/queue/ artifact.deleted"]
```

## 4. Backups

`backup_data.sh` copies the whole data directory, so users, tokens, settings,
groups, repos, artifacts and the CAS are all in one backup.  `kontor.yaml`
is part of it too, but it is meant to live in the operator's own
configuration management as well.
