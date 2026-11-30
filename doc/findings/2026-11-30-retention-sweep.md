# Retention deletes the pointers and leaves the blobs (2026-11-30)

A retention run reported 2,133,413,770 bytes freed. `df` on the server did not
move: not one byte came back. The pointers were gone, the content was not.

Two separate defects, both against `doc/spec/web_ui.md` §5.

## FW-46: the CAS sweep removes nothing

> **FW-46** A run deletes the selected objects, then sweeps unreferenced CAS
> blobs (mark and sweep over every manifest, package, generic file and OCI
> manifest; a blob younger than 24 hours is kept, so an upload in progress is
> not hit) …

Measured on the live instance (`https://151.80.143.81:8443`, kontor
`2a14db0e`), before and after run `001796040413611-ac786f` (16 generic objects
deleted, 0 errors):

| | before | after the run |
|---|---|---|
| blobs in `data/cas` | 114 | **114** |
| `du -sh data/cas` | 11 G | **11 G** |
| `df /` used | 18 G | **18 G** |

One deleted object followed through by hand — the bundle of aiml commit
`fc4c97fe…`, whose pointer the run removed:

```
data/generic/aiml/fc4c97fe…/        → gone                         (pointer deleted)
data/cas/e1/e101c51d…               → 133,532,272 B, mtime 2026-11-26 22:44
references to e101c51d… anywhere    → none
```

Four days old, so far outside the 24-hour guard, and unreachable from any
pointer — exactly what the sweep is defined to collect. It stayed.

A full mark over the real pointer kinds (`generic/**/blob.sha256`,
`exodus/*/*/package.sha256`; the OCI store held 0 files) gave:

- 114 blobs, 83 of them referenced
- **31 unreferenced, 3.35 GB**, of which 29 (3,154 MiB) older than 24 hours

So the sweep had never collected anything: part of those orphans predate this
cleanup and come from `latest` being overwritten by every tagged CI run.

Swept by hand (quarantine, verify, delete): 114 → 85 blobs, `data/cas` 11 G →
8.0 G, `df` used 18 G → **15 G**, free 21 G → 24 G. Nothing broke —
`aiml/latest`, `aiml/v1.0.2.8`, `aiml/v2.0.0.3` still read (`206` on a range
request), `cosmos/assets/…/cosmos_logo.png` and `kontor/ui/assets/fonts/ui.ttf`
came back sha256-identical, and `exodus/kontor/0.1.0/package` is still the
binary published on 2026-11-24 (`21dce78c…`).

A detail for whoever fixes it: the manual sweep left **23 empty `<aa>/` prefix
directories** behind. A real sweep should drop an empty prefix directory too.

## FW-44/FW-49: `bytes_freed` is not freed bytes

`GET /api/v1/retention/runs` answered `bytes_freed: 2133413770` for a run that
freed nothing. The number is the sum of the deleted objects' sizes — the
*intent*, not a measurement. With content-addressed storage the two differ by
definition: a deleted pointer frees nothing while another pointer still shares
the blob, and it frees the blob's full size when it was the last one.

Either rename it to what it is (`bytes_selected`) or make it report what the
sweep actually removed. As it stands a run claims success it did not have —
and an operator watching `bytes_freed` sees a repository that cleans itself
while the disk fills up.

## Reproducing

```bash
# 1. a policy that keeps releases and drops commit keys older than 3 days
cat > pol.json <<'JSON'
{"schedule": "",
 "rules": [{"repo":"generic","match":"aiml/latest/**","max_age_days":36500},
           {"repo":"generic","match":"aiml/v*/**","max_age_days":36500},
           {"repo":"generic","match":"aiml/**","max_age_days":3}]}
JSON
curl -sS --cacert tls/ca.crt -u "admin:$TOKEN" -X POST \
     --data-binary @pol.json "$KONTOR/api/v1/retention/preview"   # changes nothing
curl -sS --cacert tls/ca.crt -u "admin:$TOKEN" -X PUT  --data-binary @pol.json "$KONTOR/api/v1/retention"
curl -sS --cacert tls/ca.crt -u "admin:$TOKEN" -X POST "$KONTOR/api/v1/retention/run"

# 2. count the blobs before and after; they do not change
find data/cas -type f | wc -l
```

The policy form itself works as specified: first match decides (FW-41), so two
protective rules with a large `max_age_days` in front of a broad rule express
"keep releases, drop the rest". Of 16 selected objects every one was a
40-hex commit key; `latest` and eight `v*` keys stayed, with reason `max_age`.

## Resolution (2026-11-30)

**Cause of FW-46.** kontor had no file-mtime call when the sweep was
written, so it counted the 24-hour grace from the first sweep that saw a
blob unreferenced (`retention/sweep.txt`). The first run therefore only
recorded the orphans and removed nothing; only a second run more than 24
hours later would have. On an instance with one run, nothing ever went —
whatever the blob's real age.

**Fix** (`lib/housekeeping.aiml`, `lib/store.aiml`):

- The grace is the blob's mtime (`fsmeta.stat`). `put_blob` and
  `put_blob_file` refresh it when an upload lands on an existing blob, so an
  upload whose pointer is not written yet is never older than 24 hours.
  `retention/sweep.txt` is no longer used and goes on the next run.
- A `cas/<aa>/` directory a removed blob leaves empty goes too (the sweep and
  the manual `DELETE /generic/…`).
- Run log (FW-49): `bytes_freed` is what the sweep removed; the old number
  stays available as `bytes_selected`. `blob_bytes_swept` is gone (it is
  `bytes_freed` now).

**Test** (`tests/webui.sh`, "CAS sweep"): ages the blobs past the grace,
re-uploads one old orphan and runs retention. The old orphan and its prefix
directory go, a fresh orphan and the re-used blob stay, `bytes_freed` covers
what went. Against the previous code the same checks fail 7 times, in the
way this finding describes.
