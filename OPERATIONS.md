# Operating the hosted kontor instance

What runs on the server, how to reach it, and what to do when in doubt.
Set up in the night of 2026-11-24/25.

## Where

| | |
|---|---|
| Address | `https://151.80.143.81:8443` — **IP, no domain** (the certificate carries `IP:151.80.143.81`, plus `DNS:kontor.datacreatures.net` as a precaution) |
| Server | the same as 9rooms (OVH, Ubuntu 26.04, 2 vCPU, 3.7 GB RAM, 38 GB disk) |
| Directory | `/home/ubuntu/kontor` — `venv/` (program and libraries), `kontor.env`, `tls/`, `data/`, `logs/` |
| Service | systemd unit `kontor-server`, written by `aiml venv service install kontor --lan` since 2026-12-20 |
| Log | `/home/ubuntu/kontor/logs/kontor.log` |
| Data | `/home/ubuntu/kontor/data` — `cas/`, `exodus/`, `oci/`, `auth/`, `hooks/` |

9rooms is not affected: its own directory, its own port, its own unit.
No 9rooms service was touched and no certificate is shared.

## How to reach it

Everything clients need lives **locally** in `test/kontor/tls/` (git-ignored):

```bash
cd .../test/kontor
CA=$PWD/tls/ca.crt
TOK=$(cat tls/admin-token)

curl --cacert $CA https://151.80.143.81:8443/api/v1/health
curl --cacert $CA -H "Authorization: Bearer $TOK" https://151.80.143.81:8443/api/v1/whoami
curl --cacert $CA -u "admin:$TOK" https://151.80.143.81:8443/v2/_catalog     # registry
```

- **aiml programs**: set `AIML_WSS_CA=$CA` (aiml spec/32_2 §2.1).
- **cosmos-kontor**: `--ca-file $CA` (doc/spec/111 §111.12.2).
- **cosmos declaration**: `kontor: { url: "https://151.80.143.81:8443", token: …, ca_file: tls/ca.crt }`.
- **skopeo**: `--cert-dir` with the CA in it, `--creds admin:<token>`.

**Nothing** works anonymously (`auth.anonymous: none`): without signing in every answer is 401.
Further accounts and tokens are created through the API (README "Auth"), not on the server.

## Limits

In `data/kontor.yaml` (written by `deploy.sh`, replaced on the next deploy):
512 MiB per body, a 512 MiB spool limit, 32 concurrent connections,
600 connections per IP and minute. The disk has 32 GB free; a repository grows,
so `df -h` is one of the things to look at now and then.

## Routine tasks

Since 2026-12-20 the server runs from the venv `~/kontor/venv` (README, "On a
server"); `deploy.sh` sets up the older unit `kontor` and refuses to deliver while
`kontor-server` holds the port.  The program of 2026-12-07 (`~/kontor/kontor`,
`~/kontor/lib/`, unit `kontor`, disabled) is kept for a rollback:

```bash
sudo systemctl disable --now kontor-server && sudo systemctl enable --now kontor
```

```bash
./deploy.sh --verify     # check from here (health, /v2/, plain text refused)

ssh ubuntu@151.80.143.81 'tail -f ~/kontor/logs/kontor.log'
ssh ubuntu@151.80.143.81 'sudo systemctl status kontor-server'
ssh ubuntu@151.80.143.81 'sudo systemctl restart kontor-server'
```

## When something does not work

- **`curl: (60) SSL certificate problem`**: it cannot work without `--cacert tls/ca.crt`;
  the CA is private. Working with `-k` means throwing the check away.
- **Answer 000 / connection closed**: either plain text on the TLS port (correctly
  refused) or the rate limit (600/minute per IP) kicked in.
- **The service does not start**: `logs/kontor.log` names the cause: a missing
  certificate, half a `tls:` block, an unusable CA, a port in use. kontor never falls
  back to plain text in any of these cases (exit code 2).
- **The certificate expires** (825 days, so 2029): `rm tls/server.crt tls/server.key`,
  then `./deploy.sh`: a new one is issued, **the CA stays**, clients notice nothing.
  If `tls/ca.key` is lost, the CA has to be renewed too and every client needs the new
  `ca.crt`.
- **Token lost**: `tls/admin-token` is the only copy; on the server it lives in
  `kontor.env` (mode 600). Both gone: delete the file, `./deploy.sh` creates a
  new one; the old accounts in `data/auth/` remain.

## Incident 2026-11-24, first delivery

The first instance ran for ~20 minutes with a **guessable admin token**: `admin_token()`
in `deploy.sh` returned the token on **stdout** and wrote its message through
`info` on the same channel. So `kontor.env` got the message as the value
(`KONTOR_ADMIN_TOKEN=[deploy] new admin token in tls/admin-token`, 45 characters), and
the real token on a second line that systemd ignores. kontor dutifully installed the
message as the bootstrap token; the `sha256` of that string was the file name in
`data/auth/tokens/`. It was noticed because `deploy.sh --verify` finally tries `whoami`
with the real token and got `unauthorized`.

Fixed: `info` writes to stderr, `install_service` refuses anything that is not
64 hex characters, the wrong token was deleted from the server and a new one
created. Lesson: a function that returns a value on stdout must say nothing else on
stdout, and a bootstrap secret must be checked, not trusted.

## Open

- Backup: `./backup_data.sh` fetches `data/` into `../kontor_backups/<time>/` and checks
  file count and bytes against the server (`--stop-service` for a guaranteed
  consistent copy, `--list`, `--dry-run`). It does **not** run by itself; a
  cron entry or a `/loop` would be the next step.
- Port 8443 is open in `ufw` for **everyone**. Since nothing works anonymously that is
  acceptable; to narrow it: `sudo ufw delete allow 8443/tcp && sudo ufw allow from <IP> to any port 8443 proto tcp`.
- No Let's Encrypt certificate, because there is no A record. As soon as
  `kontor.datacreatures.net` points at the IP, the same certificate also holds under that
  name (the DNS name is in the SAN); a publicly trusted certificate would then be
  the next step, and clients would no longer need the CA.
