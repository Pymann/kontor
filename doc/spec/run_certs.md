# Run certificates: short-lived client certificates for build runs

A build server (cosmos) uploads results to kontor from pipeline steps.  Until
now every step on the agent could read one permanent `writer` token.  Now an
uploading step gets a client certificate per run instead. It is valid for minutes
and only for its job's area.  The private key never leaves the agent. kontor holds
the issuing CA.  The cosmos side is in cosmos `doc/spec/112 §112.10`; the
runtime pieces are aiml spec/67 §4a (`x509.*`) and spec/32_2 §3.11
(`srv.request_client_cert`, `req.peer_cert`).

```
agent ──CSR──▶ cosmosd ──POST /api/v1/run-certs {csr, scope, ttl_s} (token)──▶ kontor
step  ──PUT /generic/<scope>/… over mTLS with the certificate──────────────────▶ kontor
cosmosd ──DELETE /api/v1/run-certs/<serial> (token), when the step has reported──▶ kontor
```

## Rules

- **RC-01 Only with TLS.**  Run certificates need a `tls:` block. Without one
  the endpoints answer `409`.  `run_certs: { enabled: false }` switches them off
  with TLS on.
- **RC-02 kontor's own CA, short-lived.**  On the first start with TLS, kontor
  makes an issuing CA under `<data>/run-ca/`: P-256, `CA:TRUE, pathlen:0`,
  valid for 30 days, with `ca.key` at mode 0600.  At every start kontor renews
  the CA if it has fewer than 7 days left.  The CA's CN is
  `kontor-run-ca-<ms>`, so each generation has its own name.
- **RC-03 Renewal does not cut off running certificates.**  The old CA stays in
  the trust bundle (`trust.pem`) until its own `notAfter` has passed (`old-<serial>.crt`).
  After that, kontor drops it at the next start.
- **RC-04 kontor decides what the certificate says.**  Only the public key
  comes from the CSR, and only after the CSR's signature verifies with that key
  (proof of possession).  Subject `CN=run-cert`, subjectAltName
  `URI:kontor:run-cert?scope=<scope>`, `CA:FALSE`, `digitalSignature`,
  `clientAuth`, a random 127-bit serial, `notBefore` = now − 60 s and
  `notAfter` = now + `ttl_s`.  `notAfter` is never later than the CA's own.
- **RC-05 Never more than the requester.**  `POST /api/v1/run-certs` needs the
  `write` right on the **whole** scope (a grant that covers it).  The caller must
  be a token or a user.  A run certificate cannot ask for the next one.  `scope`
  is an area plus a safe path (`generic/cosmos/cat-x`).  `ttl_s` is
  1..`run_certs.max_ttl_s`.
- **RC-06 Who a certificate is.**  A request **without** an `Authorization`
  header that brings a verified certificate of the run CA is the caller
  `cert:<serial>` (kind `cert`) with the role `writer@<scope>`.  It may read and
  write in its scope, but it cannot delete, has no admin right and cannot
  create tokens or certificates.  This only holds while kontor has the serial on
  record (`<data>/run-ca/issued`), the certificate is not revoked, its
  `notAfter` has not passed and its URI names the recorded scope.  Otherwise the
  request has **no** caller (`401`).  It never falls back to anonymous.  A
  header always wins, as before.  Certificates from `tls.client_ca_file` are not
  run certificates.  They pass the handshake as before and do not change who the
  caller is.
- **RC-07 Revoking.**  `DELETE /api/v1/run-certs/<serial>` needs `write` on the
  certificate's scope.  A revoked serial stays on record until its `notAfter`
  and is then dropped, because from then on the handshake refuses the
  certificate anyway.
- **RC-08 Bounds.**  `run_certs.max_ttl_s` defaults to 3600 and must lie in
  60..86400. A value outside that range stops kontor with exit 2.
- **RC-09 Optional mTLS.**  The listener asks for a client certificate of the
  trust bundle but does not require one (`srv.request_client_cert`).  Browsers,
  CI runners and token clients work as before.  A client that presents a
  certificate from another CA fails the handshake.  With `tls.client_ca_file`
  set, every client still needs a certificate, and both bundles are trusted.

## API

| Request | Answer |
|---|---|
| `POST /api/v1/run-certs` `{"csr": "<PEM>", "scope": "generic/cosmos/cat-x", "ttl_s": 900}` | `201 {"serial","not_after","scope","cert","ca"}`. `400` for a bad CSR, scope or ttl, `401`, `403` without `write` on the scope or when the caller is a certificate, `409` when off |
| `DELETE /api/v1/run-certs/<serial>` | `204`, `404` unknown or ended, `403` without `write` on its scope |
| `GET /api/v1/run-certs/ca` | the trust bundle (PEM), public |

`ca` in the answer is the current CA certificate. A client that wants to check
its certificate can use it.  It is not the CA that a client uses to verify kontor
itself (that is the `tls:` certificate's CA).

## Configuration

```yaml
tls: { cert_file: tls/server.crt, key_file: tls/server.key }
run_certs:
  enabled: true        # default with TLS
  max_ttl_s: 3600      # 60..86400
```

## Tests

`tests/run_certs.sh` covers:

- issuing, which needs `write` on the whole scope
- `ttl_s` bounds and a CSR with a forged signature
- uploading within the scope (`201`) and outside it (`403`), and that `DELETE` is refused
- that a certificate cannot mint another one
- a token in the same request wins over the certificate
- a revoked certificate gets `401`
- clients without a certificate work as before, and a client with a foreign CA fails the handshake
- a restart keeps the CA, the record and the revocations
- with `enabled: false` the endpoints answer `409`
