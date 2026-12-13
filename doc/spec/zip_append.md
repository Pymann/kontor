# Adding a file to a stored ZIP

Status: decided 2026-12-13 (owner: "das spart unglaublich Traffic und
Rechenleistung").  Requirement ids are `ZA-<n>`.

A generic file that is a ZIP archive could only be changed by downloading
it, adding the file locally and uploading the whole archive again.  For a
large archive (hundreds of MB) and a small addition that moves the archive
twice over the network and makes the client pack it again.  Here the client
sends only the new file; kontor appends it to the archive without unpacking
or repacking the entries already in it.

## 1. API

- **ZA-01** `POST /generic/<archive>.zip/<name>` (alias
  `/api/v1/generic/…`) adds the request body as the entry `<name>` to the
  ZIP archive stored at `<archive>.zip`.  The URL reads like a path into
  the archive: everything after the `.zip/` is the path inside it, so no
  query parameter and no escaping beyond normal URL encoding is needed.
  Right: `write` on `generic/<archive>.zip` (doc/spec/permissions.md), the
  same as a `PUT` of the archive.
- **ZA-01a** Where the archive ends: the first path segment that ends in
  `.zip` (any case) and is a stored generic file.  Segments ending in
  `.zip` that are directories (`old.zip/` holding files) are passed over.
  No such file → `404` `{"code":"not_found"}`.  A plain
  `POST /generic/<archive>.zip` without an entry path → `400`
  `{"code":"bad_entry"}`.
- **ZA-02** The entry path:
  - `<name>` (required) — percent-decoded (`%C3%9C` → `Ü`; `+` and `&`
    stay as they are, as in any URL path), then the rules of a generic path:
    `/` as the separator, no `..`, no `.`, no empty segment (so no trailing
    `/`), no `\`, at most 65535 bytes → else `400` `{"code":"bad_entry"}`.
  - The request takes no query parameters; every option is a header
    (ZA-03).  A `?method=` (an earlier form) → `400` `{"code":"bad_method"}`,
    so an old client notices instead of getting the default.
- **ZA-03** Headers, all optional:
  - `X-Entry-Method` — `deflate` (default) or `store`, any case.  `deflate`
    stores the entry uncompressed when deflating does not make it smaller.
    Anything else → `400` `{"code":"bad_method"}`.
  - `X-Entry-Overwrite` — `false` (default) or `true`, any case.  `false`:
    an existing entry `<name>` is `409` `{"code":"entry_exists"}`.  `true`:
    it is replaced (ZA-06a).  Anything else → `400`
    `{"code":"bad_overwrite"}`.
  - `X-Checksum-Sha256` — sha256 of the body (the new entry's content),
    checked as on a `PUT`: mismatch → `400`.
  - `If-Match` — the sha256 the archive must have now (quotes allowed).
    Another one → `412` `{"code":"changed"}`, nothing is written.  A client
    that read the archive's listing or `HEAD` uses it so that it never
    appends to an archive someone else replaced meanwhile.
- **ZA-04** Answer `201`:

  ```json
  {"path": "releases/x/1.0/app.zip", "sha256": "<new archive sha256>",
   "size": 1234567, "previous_sha256": "<old archive sha256>",
   "entry": {"name": "docs/README.txt", "size": 812,
             "compressed_size": 401, "method": "deflate", "crc32": "1c291ca3"},
   "entries": 17, "replaced": false, "dead_bytes": 0}
  ```

  `size` is the new archive's size, `entries` the number of entries in it.
  `replaced` is `true` when an existing entry was replaced (ZA-06a);
  `dead_bytes` is how many bytes this request turned into dead weight: the
  replaced entry's local header, data and data descriptor (ZA-06b); `0`
  when nothing was replaced.
- **ZA-05** Errors, nothing changes in any of them:

  | Status | `code` | When |
  |---|---|---|
  | `400` | `bad_entry`, `bad_method`, `bad_overwrite` | ZA-02, ZA-03 |
  | `404` | `not_found` | no stored `.zip` file in the URL (ZA-01a) |
  | `409` | `entry_exists` | the archive already has an entry `<name>` and `X-Entry-Overwrite` is not `true`; or it has a directory `<name>/`, or `<name>` more than once (never replaced, ZA-06a) |
  | `412` | `changed` | ZA-03 `If-Match` |
  | `413` | `entry_too_large` | the body is larger than 1 GiB (ZA-12) |
  | `422` | `not_zip` | the file is no ZIP archive kontor can read (ZA-10) |
  | `422` | `zip64` | the archive is ZIP64, or the result would need ZIP64 (ZA-11) |

  Every error body is `{"error": "<text>", "code": "<code>"}`.

## 2. What is written

- **ZA-06** The new archive is, byte for byte:
  1. the old archive up to the start of its central directory (local
     headers and data of every entry, and anything before the first entry)
     — copied, not read into memory, not decompressed;
  2. the new local file header and the new entry's data;
  3. the old central directory, unchanged;
  4. the new entry's central directory record;
  5. a new end-of-central-directory record: entry count + 1, the new
     central directory size and offset, the old archive comment.

  Every existing entry keeps its bytes, compression, CRC, timestamps and
  attributes; a tool that lists the archive sees the old entries in the old
  order, then the new one.
- **ZA-06a** Replacing (`X-Entry-Overwrite: true`): the old entry's record
  is left out of the central directory written in step 3 — the records
  before and after it are copied as they are — and the new entry is added
  as in steps 2, 4 and 5.  The entry count stays the same; in listings the
  replaced entry moves to the end.  Only a file entry that occurs exactly
  once is replaced; a directory `<name>/` or a name the archive holds more
  than once stays a `409`, because which one a reader takes is not
  defined.
- **ZA-06b** The old entry's bytes (local header and compressed data) stay
  where they are, as dead weight: no central directory record points to
  them any more, so no ZIP reader lists or extracts them, but the archive
  is that much larger.  Replacing costs no more than adding — nothing is
  moved, unpacked or repacked, and the old data is never read — which is
  the point of this endpoint (ZA-13).  To shed dead weight a client packs
  the archive anew and `PUT`s it; kontor does not compact archives.
  `dead_bytes` (ZA-04) says how much each replacement left behind; kontor
  reads only the replaced entry's 30-byte local header for it (and, with a
  data descriptor, its 4-byte signature), never its data.
- **ZA-07** The new entry: version needed 20, general-purpose flag bit 11
  (UTF-8 name) set, no data descriptor, no extra field, no comment;
  modification time is kontor's clock in UTC as an MS-DOS time; version
  made by 3 (Unix) with external attributes `0100644 << 16` (a regular
  file, `rw-r--r--`).  CRC-32 and sizes are those of the body.
- **ZA-08** The result is stored like an upload: a new blob, the path's
  `blob.sha256` points to it, the publish metadata (doc/spec/web_ui.md
  FW-34) is stamped with the caller and the time.  The old blob is freed by
  the usual housekeeping when nothing refers to it any more.  The webhook
  event `artifact.published` carries `path`, `sha256`, `size` and
  `"entry": "<name>"`.
- **ZA-09** The request runs under kontor's global lock, like every
  write: two appends to the same archive never interleave, the second one
  sees the first one's result (and fails with `409` when it adds the same
  name).

## 3. Which archives

- **ZA-10** kontor finds the end-of-central-directory record in the last
  65557 bytes and accepts the archive when: it is a single-disk archive
  (disk numbers 0, entries on this disk = total entries); the central
  directory starts at or after byte 0 and ends exactly where the end record
  starts; every central directory record starts with its signature and lies
  inside the central directory; their count equals the end record's count.
  An archive with data before its first entry (a self-extracting stub) is
  accepted: offsets in it are absolute and stay valid, because nothing
  before the central directory moves.  Anything else is `not_zip`.
- **ZA-11** ZIP64 is not written and not appended to: an end record with
  `0xFFFF` entries or `0xFFFFFFFF` size or offset, or a ZIP64 end locator
  in front of it, is `zip64`; so is a result with more than 65535 entries
  or whose central directory would start at or beyond 4 GiB − 1.
- **ZA-12** The new entry is compressed in memory: its body may be at most
  1 GiB (`entry_too_large`).  The archive itself has no such limit (up to
  ZA-11): it is copied in blocks.

## 4. Cost

- **ZA-13** Network: only the new file goes up; nothing comes down but the
  JSON answer.  CPU: CRC-32 and deflate of the new file only.  Disk: one
  sequential copy of the old archive into the new blob (blobs are
  content-addressed and never changed in place, doc/storage.md).

## 5. Tests

- **ZA-20** `tests/zip_append.sh` (end to end, run by `tests/run_all.sh`):
  - appending to an archive made by Python's `zipfile` (deflated and stored
    entries, an archive comment): `201`; the downloaded archive passes
    `zipfile.testzip()`, lists the old entries in order and the new one
    last, each with its old content, the new one with the body; `sha256`
    and `size` in the answer match the download; the old prefix up to the
    old central directory is unchanged byte for byte;
  - `X-Entry-Method: store` and an incompressible body give a stored entry;
    `X-Entry-Method: deflate` (and no header) a deflated one; a second append to the result works
    (entry count 2 → 3 → 4); a name with UTF-8 characters keeps them;
  - an archive with a stub in front (a self-extracting layout) stays valid;
  - the entry path in the URL: nested (`docs/a/b.txt`), percent-encoded
    UTF-8, `.ZIP` in capitals, a directory named `x.zip/` passed over;
  - `X-Entry-Overwrite: true` on an existing entry: `201`, `replaced` true,
    the entry count unchanged, the new content read back, the other
    entries unchanged, `dead_bytes` > 0 and the archive bigger by about
    the new entry; `X-Entry-Overwrite: false` and no header: `409`; a bad
    value: `400` `bad_overwrite`; on a directory: `409`; on a new name:
    `201` with `replaced` false;
  - errors of ZA-05: missing and bad entry paths, bad `X-Entry-Method`, missing archive,
    existing entry, `If-Match` mismatch (and a match succeeds), checksum
    mismatch, a file that is no ZIP, a ZIP64 end record; after each the
    archive's sha256 is unchanged;
  - rights: anonymous `401`, a reader `403`, a writer scoped to the path
    `201`;
  - the publish metadata names the caller.
- **ZA-21** `tests/test_zip.aiml` (unit, no server): little-endian
  encoders, MS-DOS time of a known instant, locating the end record in a
  buffer with and without comment, rejection of a ZIP64 end record.
