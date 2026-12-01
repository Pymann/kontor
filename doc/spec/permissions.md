# Rights per repo and group

kontor decides every request by **roles**.  A role is a list of actions
(`read`, `write`, `delete`, `admin`, `webhook_admin`, `*`).  Until now every
role counted everywhere.  This spec adds **repos** and **scoped grants**, so a
user, a group or a token can be limited to some artifacts.

## Terms

- **Area** — a repository type with its own URLs: `generic` (`/generic/…`),
  `oci` (`/v2/…`), `exodus` (`/exodus/…`).
- **Prefix** — an area plus an optional path: `generic`, `generic/aiml`,
  `generic/releases/x`, `oci/cosmos-layers`, `exodus/aiml`.  A prefix covers
  itself and everything below it **at a path boundary**: `generic/aiml`
  covers `generic/aiml/v1/a.tgz`, not `generic/aimlx/a`.
- **Repo** — a name for one or more prefixes, **of any areas**.  A repo is no
  package type: `aiml` can hold the compiler bundles (generic), the images
  (OCI) and the Exodus packages at once.
- **Scope** — what follows `@`: a repo name or a prefix.
- **Group** — a role whose actions may carry a scope.  Users, tokens and
  directory groups get groups like any other role.

## Resources

What a request is checked against:

| Request | Resource |
|---|---|
| `PUT/GET/HEAD/DELETE /generic/<path>` | `generic/<path>` |
| `/exodus/<name>/<version>/…`, `DELETE /exodus/<name>/<version>`, `/api/v1/list/exodus/<name>`, `/api/v1/catalog/project/<name>` | `exodus/<name>` |
| `/v2/<repo>/…` (blobs, manifests, tags, uploads) | `oci/<repo>` |
| `/api/v1/layers/<pipeline>[/<run>]` | `oci/cosmos-layers/<pipeline>` |
| `/api/v1/list/generic`, `/generic/<dir>/`, `/api/v1/catalog/generic` | `generic/<prefix>`, filtered (below) |
| everything else (graph, impact, overview, `/v2/_catalog`, transfers, …) | global |

## Configuration

`kontor.yaml` (or the same keys in `PUT /api/v1/settings`, which win):

```yaml
repos:
  aiml: {}                          # default: generic/aiml, oci/aiml, exodus/aiml
  cosmos: [generic/cosmos, oci/cosmos-layers, exodus/cosmos]
  kunde-x: generic/releases/x       # one prefix
roles:                              # groups
  team-aiml: [read, write@aiml, delete@aiml]
  kunde-x:   [read@kunde-x]
auth:
  anonymous: reader@public          # anonymous callers read generic/public, oci/public, exodus/public
```

- A repo name follows the user-name rules (`[A-Za-z0-9._@-]`, no `@`) and is
  not `generic`, `oci` or `exodus`.  Every prefix must start with an area and
  be a safe path; anything else is a configuration error.
- A scope that names no configured repo means the default prefixes
  (`write@foo` = `generic/foo`, `oci/foo`, `exodus/foo`).  A repo defined in
  the settings replaces one of the same name from `kontor.yaml`; removing it
  from the settings brings the `kontor.yaml` one back.
- In a group, `read@…`, `write@…`, `delete@…` and `*@…` may carry a scope;
  `admin` and `webhook_admin` may not (settings answer `400`).

## Assigning

The `roles` of a user (`POST /api/v1/users`, the Users page) or a token
(`POST /api/v1/tokens`) are entries of the form:

| Entry | Means |
|---|---|
| `writer` | as before: read and write **everywhere** |
| `team-aiml` | the group: its unscoped actions everywhere, its scoped ones in their scope |
| `writer@aiml` | the actions of `writer`, only in repo `aiml` |
| `reader@generic/releases/x` | read below that prefix |
| `admin@aiml` | read, write and delete in `aiml` — **not** the admin right |

When a group action and the entry both carry a scope (`team-aiml@cosmos`),
a resource has to lie in both.

## Rules

- **P-01** An entry or action without `@` counts everywhere.  Existing users,
  tokens and `kontor.yaml` files keep their meaning unchanged.
- **P-02** A scoped grant gives `read`, `write` and `delete` only.  `admin`
  and `webhook_admin` are global: user and settings administration,
  retention, protection, licenses, webhooks.
- **P-03** Overwriting a published Exodus version or writing a deleted one
  again still needs the global `admin` right (FW-47a).
- **P-04** Endpoints without a resource (graph, impact, overview,
  `/v2/_catalog`, transfers) need the right globally.
- **P-05** A token cannot carry more than its creator: every grant of the
  token must be held by the creator on every prefix it covers
  (`writer@generic/aiml/nightly` fits into `writer@aiml`; `writer@aiml`
  does not fit into `writer@generic/aiml`, because of `oci/aiml`).
- **P-06** Listings: a caller who may not read the listed prefix, but holds
  scoped read grants below or above it, gets the listing **filtered** to
  what lies below those grants; directories are shown when they lead to one.
  Without any such grant the answer is `401`/`403` as before.
- **P-07** OCI blobs live in one CAS shared by all repositories.  A caller
  without global read gets a blob only through a repository whose manifests
  name it (the manifest itself, its config, a layer); otherwise
  `404 BLOB_UNKNOWN`.
- **P-08** Licensed downloads (LIC-32): a caller with `write` on the
  artifact itself is not asked for a license; a scoped writer elsewhere is.
- **P-09** `403` names the resource: `requires the 'write' right on
  generic/cosmos/d.tgz`.
- **P-10** `GET /api/v1/whoami` adds `scoped`: the scoped grants as
  `["read@aiml", "write@aiml", …]`; `rights` stays the global ones.
- **P-11** LDAP/SAML: `auth.group_roles` may map a directory group to a
  scoped entry (`devs: writer@aiml`) or to a group.

## Recipes

**Give a user access to some artifacts.**  Put the artifacts under one
prefix (or several, bundled as a repo) and grant that:

```bash
# a customer reads releases/x
curl -H "Authorization: Bearer $ADMIN" -X POST $K/api/v1/users \
  -d '{"name":"kunde","password":"…","roles":["reader@kunde-x"]}'
```

**A team.**  Define the group once in Settings (`roles`), give it to every
member.  Changing the group changes everyone's rights.

**A CI token that can only upload aiml bundles.**

```bash
curl -u ops:… -X POST $K/api/v1/tokens -d '{"label":"aiml-ci","roles":["writer@generic/aiml"]}'
```

A leaked token of this kind can overwrite nothing outside `generic/aiml`.

## Limits

- Artifacts are not granted one by one; a prefix also covers what is
  uploaded later, which is the point.
- The overview, the dependency graph and `/v2/_catalog` are not filtered;
  a scoped user does not see them.
- A scoped OCI writer who knows the sha256 of a blob stored elsewhere can
  name it in a manifest of its own repository and read it from there
  (the CAS is shared, P-07 checks membership by manifests).
