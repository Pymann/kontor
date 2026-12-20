# Adding files to a stored tar.gz

Status: decided 2026-12-20 (owner: kontor extends the stored TGZ itself, a
client does not pull, repack and push it).  Requirement ids are `TA-<n>`.
The counterpart for ZIP is [zip_append.md](zip_append.md); what is the same
there is only named here.

An aiml asset package is one `tar.gz` in the generic store
(`generic/<name>/<version>/<name>.tar.gz`, aiml spec/68 F68-120).  Adding a
picture to it meant moving the whole archive.  Here the client sends only the
new files.  A `tar.gz` is one compressed stream with an end mark inside, so —
unlike a ZIP — it cannot be appended to as it is: kontor unpacks the stream to
a temporary tar, writes a new tar and compresses it again.  That costs CPU and
disk on the server but no traffic, and it is why several files go in one
request (TA-02).

## 1. API

- **TA-01** `POST /generic/<archive>.tar.gz/<name>` (alias
  `/api/v1/generic/…`) adds the request body as the file `<name>`.  `.tgz` is
  the same.  Right: `write` on `generic/<archive>.tar.gz`.  Where the archive
  ends is found as in ZA-01a: the first path segment that ends in `.zip`,
  `.tar.gz` or `.tgz` (any case) and is a stored generic file; none → `404`
  `not_found`.  `<name>` follows ZA-02: percent-decoded, no `..`, `.`, `\`,
  empty segment or leading `/` → else `400` `bad_entry`.
- **TA-01a** `<name>` is the path from the archive's root, exactly as `tar -t`
  lists it (a leading `./` in the archive does not count).  kontor adds no
  directory of its own: an asset package has no wrapper directory (F68-120),
  so `POST …/the_unknown.tar.gz/ui/a.png` becomes `ui/a.png` in the package.
  An archive with a wrapper (`name-1.0/…`) needs it in `<name>`.
- **TA-02** `POST /generic/<archive>.tar.gz` without an entry path and with
  `Content-Type: application/x-tar` adds every file of the tar in the body
  (plain or gzip'd) in **one** repacking, all or nothing.  Directories in the
  body are ignored; a link, device or other special entry, an unsafe path
  (TA-01), a name that comes twice or that is also a directory of another one,
  or no file at all → `400` `bad_entry`.  A body that is no tar → `400`
  `bad_body`.  Without that content type → `400` `bad_entry`.
- **TA-03** Headers, all optional.  `X-Entry-Overwrite` — `true` (default) or
  `false`, any case: a file that is there is replaced; with `false` it is
  `409` `entry_exists`.  **This differs from a ZIP**, where `false` is the
  default (ZA-03): replacing a ZIP entry leaves dead bytes behind, here it does
  not (TA-07).  `X-Checksum-Sha256` (over the body as sent) and `If-Match` (the
  sha256 the archive must have now) are as in ZA-03.
  `X-Zip-Method` → `400` `bad_method`: a tar.gz has no method per entry.
- **TA-04** Answer `201`:

  ```json
  {"path": "x/1/x.tar.gz", "sha256": "<new>", "size": 1234567,
   "previous_sha256": "<old>", "entries": 17,
   "entry": {"name": "ui/a.png", "size": 812, "replaced": false},
   "replaced": false}
  ```

  `entries` counts what the archive holds, directories and links included.
  For TA-02 `entry` and `replaced` are missing; instead `files` is the list of
  `{"name", "size", "replaced"}` in the order of the body.
- **TA-05** Errors, nothing changes in any of them.  The body is
  `{"error": "<text>", "code": "<code>"}`.

  | Status | `code` | When |
  |---|---|---|
  | `400` | `bad_entry`, `bad_body`, `bad_method`, `bad_overwrite` | TA-01 to TA-03 |
  | `400` | — | `X-Checksum-Sha256` does not match the body |
  | `404` | `not_found` | no stored archive in the URL |
  | `409` | `entry_exists` | the name is taken (TA-06) |
  | `412` | `changed` | `If-Match` |
  | `413` | `entry_too_large` | the body is larger than 1 GiB |
  | `413` | `archive_too_large` | TA-12 |
  | `422` | `not_targz` | TA-10 |

- **TA-06** A name is taken when the archive has an entry of that name, has
  files below it (it is a directory there, with or without an entry), or has a
  file or link where the name needs a directory (`a/b` when `a` is a file).
  Replaced (TA-03) is only a regular file that is there exactly once and that
  no hard link points to; everything else is a `409`, so nothing is ever
  written over or below a symbolic link.

## 2. What is written

- **TA-07** Every entry that is not replaced keeps its bytes in the tar:
  header, long-name and pax records, content, in the old order.  A replaced
  entry is written in its old place and its old content is gone (there are no
  dead bytes as in ZA-06b).  New entries follow at the end, in the order of
  the body, then the end mark (two zero blocks).
- **TA-08** A new or replacing entry: a regular file, owner `0:0` without
  names, modification time 0, mode `0644` (TA-02: the permission bits the
  body's tar gives).  A name over 100 bytes gets a pax `path` record.  gzip has
  no name and no time.  So the result depends on the contents only: the same
  request on the same archive gives the same sha256 on any machine, like the
  packages aiml publishes (F68-125).
- **TA-09** The result is stored like an upload (ZA-08): new blob, pointer,
  publish metadata, webhook `artifact.published` with `path`, `sha256`, `size`
  and `entry` (TA-02: `files`, the number of them).  It is complete before the
  pointer moves; a reader gets the old archive or the new one.  Under kontor's
  global lock, like ZA-09.

## 3. Which archives

- **TA-10** Read are ustar, GNU (long names `L`/`K`, base-256 sizes) and pax
  archives; every header's checksum must be right.  Not gzip, damaged or cut
  off, or with something kontor does not keep safely (sparse files, multi-volume
  parts, a global pax header that sets `path`, `linkpath` or `size`) →
  `not_targz`.  Names already in the archive are not judged.
- **TA-11** `aiml venv asset install` reads the result (its rules F68-122 to
  F68-124 are the client's: kontor does not check snake_case or duplicate
  stems).  The version in the URL stays, its digest changes; `asset install`
  of the same version fetches the archive again and takes the new digest as an
  update (F68-126).
- **TA-12** The stored archive may be at most 512 MiB
  (`archive_too_large`): the repacking holds the lock, so other requests wait
  for it.  For larger ones upload a new archive with `PUT`.

## 4. Tests

- **TA-20** `tests/targz_append.aiml` (end to end, run by `tests/run_all.sh`):
  adding, order and unchanged old entries, replacing in place, several files in
  one request, the same request giving the same sha256, names over 100 bytes,
  UTF-8, GNU and pax archives, every error of TA-05 with the archive unchanged,
  path attacks in the URL and in the body, archives with links, rights, and the
  round trip: `aiml venv asset publish`, adding and replacing, `aiml venv asset
  install` in a scratch venv.
- **TA-21** `tests/test_targz.aiml`: number fields, name normalising, headers
  and pax records.
