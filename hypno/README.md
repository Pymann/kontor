# hypnod — the Hypno machine agent

The service on a controlled machine (stage 1 of `../doc/spec/hypno.md`). It
connects outward to Kontor over `wss://`, reports presence and status and
serves terminal sessions under its local policy. Written in aiml; the
pseudo-terminal comes from the C library through aiml's C interface.

```bash
aiml build                                   # in this folder: ./hypnod
hypnod enroll <state-dir> wss://kontor.example:8443 <code> [--name <n>] [--ca <file>] [--allow-terminal]
hypnod run <state-dir>
hypnod qr <host:port> <token-file> [--svg <file>]   # login QR code for the phone app
```

`<state-dir>/machine.json` holds the machine id and secret (mode 0600),
`<state-dir>/policy.json` what the machine allows (`terminal`, `shell`,
`max_sessions`, `max_session_s`). Kontor cannot change the policy.

As a service: `aiml venv install hypnod --path <this folder>`, enroll into
`<venv>/../hypno-state`, then `aiml venv service install hypnod`. Exit code 3
(revoked or unknown machine) is not restarted. The unit has no sandboxing
(`ReadWritePaths` and the like): in a user service systemd puts it into a
user namespace where root is unmapped, and `sudo` in a Hypno terminal then
fails with "sudo must be owned by uid 0".

Kontor's side is in `../lib/hypno_hub.aiml` (stage 2, `hypno: { port: … }` in
kontor.yaml). The test
`../tests/hypno_agent.aiml` plays Kontor, `../tests/hypno_kontor.aiml` runs both.

The operator app (stage 3) is in `app/`: the same aiml program runs in the
browser and, packed by `app/exodus-apk.json`, as an Android APK
(`../doc/spec/hypno.md`, §Operator app).
