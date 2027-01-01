# Hypno — target architecture

Status: draft, 2026-12-31. Target architecture. Built: the machine agent
`hypnod` (stage 1, §Agent protocol), Kontor's interface (stage 2,
§Kontor interface) and the operator app with the terminal (stage 3,
§Operator app; not yet tried on a phone). Not built: the desktop, separate
relays.

## Goal

Hypno is a remote machine management system for the Cosmos ecosystem. It
provides authorized access to a fleet of machines through a central Kontor
instance, including hosts and operator clients that have no graphical desktop.

It must be possible to operate the system from a terminal alone. Remote
desktop is a later stage that is wanted, not a prerequisite for connectivity.

## Roles and boundaries

| Component | Responsibility |
|---|---|
| Kontor | Enrollment, machine registry, presence, authorization, session brokering and audit |
| `hypnod` | Explicitly installed machine agent; reports capabilities and serves authorized requests under local policy |
| Operator app | aiml/wasm operator interface, first packaged as an Android APK |
| Hypno relay | Carries session traffic when endpoints cannot reach each other directly |
| Cosmos | Build agents, pipelines, runs and scheduling; remains independent of Hypno |

Hypno is an optional subsystem. Kontor's existing artifact repository,
dependency graph and APIs remain independent of it. Kontor must not execute
remote workloads itself. The existing [ecosystem contract](../ecosystem.md)
remains in force; any future integration with Cosmos is a separate contract.
A Cosmos build agent and a Hypno machine identity are distinct, even if they
are installed on the same host.

## Target architecture

```mermaid
flowchart TB
    subgraph Operators["Authorized operators"]
        UI["Operator app — aiml/wasm, first as APK"]
    end

    subgraph Kontor["Kontor — control plane"]
        API["Hypno API / session broker"]
        AUTH["Identity and authorization"]
        REG["Machine registry and presence"]
        AUDIT["Audit events"]
        API --- AUTH
        API --- REG
        API --- AUDIT
    end

    subgraph Data["Hypno — data plane"]
        RELAY["Relay pool"]
    end

    subgraph Fleet["Enrolled target machines"]
        A["hypnod — Linux server (headless)"]
        B["hypnod — Windows workstation"]
        C["hypnod — ARM / embedded (headless)"]
    end

    UI -->|Authenticated discovery and session request| API
    A -->|Outbound authenticated control channel| API
    B -->|Outbound authenticated control channel| API
    C -->|Outbound authenticated control channel| API
    API -->|Authorized session allocation| RELAY

    UI <-->|Authorized session traffic| RELAY
    A <-->|Outbound relay connection| RELAY
    B <-->|Outbound relay connection| RELAY
    C <-->|Outbound relay connection| RELAY

    classDef control fill:#e0f2fe,stroke:#0369a1,color:#0c4a6e
    classDef relay fill:#dcfce7,stroke:#15803d,color:#14532d
    class API,AUTH,REG,AUDIT control
    class RELAY relay
```

Arrows on control channels indicate the initiator. Data-plane connections from
target machines are likewise initiated outbound by the agent; traffic then
flows in both directions. No inbound port forwarding or public IP address is
normally required on a target machine. Both operator and machine need
network access to their assigned Kontor / relay endpoints.

The diagram depicts the relay-based baseline. A separately authorized
direct data path could be considered later where network policy allows it.

## Machine registration and discovery

- An administrator explicitly enrolls each machine into a fleet or group.
- Every enrolled machine has a stable, revocable identity distinct from its
  mutable hostname and IP address.
- The agent establishes an authenticated, encrypted outbound connection and
  reports a versioned set of supported capabilities.
- Kontor tracks current connection state and last-seen time. Disconnected
  machines remain listed as offline until removed; stale presence expires.
- The API and the operator app expose only machines the requesting identity
  is permitted to discover. Administrators may see the entire authorized
  fleet.
- Useful metadata: machine ID, display name, operating system, architecture,
  agent version, group, last seen, online/offline state and capabilities.
  Collect only metadata needed for administration.

## Headless-first capabilities

| Capability | Headless target | Desktop target |
|---|---|---|
| Inventory and presence | Yes | Yes |
| Authorized terminal sessions | Yes | Yes |
| Authorized file transfer | Yes | Yes |
| System status | Yes | Yes |
| Process and service management | If supported by local policy | If supported by local policy |
| Administration tasks | If explicitly enabled | If explicitly enabled |
| Remote desktop | No | Stage 4 (HY-20 to HY-25): GNOME on Wayland, with `desktop` in the local policy |

A capability is not an entitlement: support on the target, operator
authorization and local machine policy must all allow the requested operation.
The agent must not require a display server, browser or graphical toolkit.

On Linux, `hypnod` can run as a systemd service without a desktop session.
Windows service and macOS launchd support are additional platform targets.
ARM and containerized environments may be supported with explicit capability
limits; a container agent must not implicitly gain host-level privileges.

## Security model

Remote administration is sensitive and must be designed to fail closed.

- Explicit enrollment by an authorized administrator; documented installation
  and removal. No undisclosed or automatic enrollment of third-party hosts.
- Reuse Kontor's identity model where suitable (see
  [ecosystem identity](../ecosystem.md#6-identity-and-access-both)), but
  introduce distinct Hypno discovery, enrollment and capability-specific
  session permissions scoped to fleets or machines. Artifact read/write
  rights and anonymous artifact access must never grant Hypno access.
- Separate operator and machine credentials; encrypted and authenticated
  connections, credential rotation and revocation.
- Least privilege by default on the machine. Elevated capabilities require
  deliberate local configuration and corresponding operator authorization.
- Sessions must be explicitly authorized, time-bounded, cancellable and
  attributable to an authenticated operator. Revocation must prevent new
  sessions and terminate active access.
- Protect session traffic from unauthorized relay access; define the exact
  end-to-end session trust and key model before implementation.
- Audit enrollment, session authorization, session start/end and revocation;
  define retention and access controls for audit records. Do not retain
  terminal contents, files or screen recordings by default.
- Reject unauthorized, expired or unsupported requests at the agent as well
  as at the broker.

## Scaling and failure handling

Keep the control plane (registry, presence, permissions, session coordination)
logically distinct from the data plane (terminal, file and optional desktop
traffic). Initially, a Kontor instance and one relay can serve a small fleet.
Later, multiple relays can carry traffic without changing the client-facing
machine discovery model.

Persist machine identities, groups and policy separately from live connection
state. Use expiring presence, bounded reconnect behavior, quotas,
backpressure and per-session resource limits. A reconnect must reauthenticate
and must not silently resume an expired or revoked session.

For a distributed deployment, determine relay selection, shared state,
high-availability behavior and load limits before promising a fleet size.
Loss of a relay affects its sessions, not the durable machine registry or
artifact repository. If the authorization service is unavailable, new
sessions must not start.

## Decisions (Nikolai, 2026-12-31)

- Everything is written in aiml. Where aiml lacks a building block, aiml is
  extended (a pseudo-terminal is reached through aiml's C interface, spec/35).
- Order of work: first the agent on the controlled machine (`hypnod`), then the
  interface in Kontor, then the operator app in aiml/wasm, first as an APK.
  There is no separate operator CLI.
- The terminal comes first. The remote desktop follows as a later stage and is
  wanted, not merely optional.
- Until a separate relay exists, Kontor carries the session traffic over the
  agent's connection (it is the relay of the baseline).

## Delivery stages

1. **Agent (`hypnod`):** enrollment, outbound connection, presence,
   capabilities, system status, terminal sessions under local policy,
   reconnect, revocation, Linux service.
2. **Kontor interface:** enrollment codes, machine registry and presence,
   Hypno permissions, session brokering and relaying, audit.
3. **Operator app:** aiml/wasm, first as an Android APK: machine list and
   terminal.
4. **Desktop:** screen capture, compression and input on the target, the
   desktop view in the operator app.
5. **Fleet operations and scale:** groups, file transfer, bounded tasks,
   separate relays.

## Agent protocol (v1)

The agent opens `wss://<kontor>/api/v1/hypno/agent` and speaks JSON text
frames, one object per frame, with the type in `t`. Terminal bytes travel
base64 encoded in `d`. Numbers marked HY-nn are rules the tests check.

- **HY-01 TLS only.** The agent connects with `wss://` and verifies the
  server certificate (system store, or the CA file named in the machine file).
  `ws://` is accepted only to `127.0.0.1`, `::1` or `localhost`, for tests.
- **HY-02 Enrollment.** `hypnod enroll <state-dir> <kontor-url> <code>
  [--name <n>] [--allow-terminal]` connects and sends
  `{"t":"enroll","proto":1,"code":…,"name":…,"host":…,"os":…,"arch":…,"agent":…}`.
  Kontor answers `{"t":"enrolled","machine":…,"secret":…}` or
  `{"t":"reject","reason":…}`. The agent writes `<state>/machine.json`
  (Kontor URL, machine id, secret, name, CA file) with mode 0600 and
  `<state>/policy.json`. A state dir that already holds a machine is refused.
- **HY-03 Hello.** On every connection the agent first sends
  `{"t":"hello","proto":1,"machine":…,"secret":…,"name":…,"host":…,"os":…,
  "arch":…,"agent":…,"caps":[…]}`. `caps` lists what the target supports and
  local policy allows: `status` always, `terminal` only if enabled.
  Kontor answers `{"t":"welcome"}` or `{"t":"reject","reason":…}`.
- **HY-04 Rejection ends the agent.** A reject with reason `revoked` or
  `unknown` stops the agent with exit code 3 and no retry; it marks the
  machine file as revoked so a restart does not reconnect. Other reasons
  are retried like a lost connection.
- **HY-05 Reconnect.** A lost or refused connection is retried after 1, 2,
  4 … at most 60 seconds, each with up to 25 % random delay added. A
  connection that lasted 60 seconds resets the delay to 1 second. Every
  reconnect sends a new hello; no session survives a reconnect.
- **HY-06 Presence.** The agent sends `{"t":"ping"}` every 20 seconds.
- **HY-07 Status.** `{"t":"status","rq":n}` is answered with
  `{"t":"status","rq":n,"uptime_s":…,"load1":…,"mem_total_kb":…,
  "mem_avail_kb":…,"disk_total_kb":…,"disk_free_kb":…,"sessions":…}`.
- **HY-08 Opening a terminal.** `{"t":"term.open","sid":…,"cols":…,"rows":…,
  "until":<unix s>,"who":…}` starts the policy's shell as a login shell in a
  pseudo-terminal of that size and answers `{"t":"term.opened","sid":…}`.
  It is refused with `{"t":"term.error","sid":…,"reason":…}` when terminals
  are not allowed (`denied`), `until` is missing, past or further away than
  the policy's `max_session_s` (`expiry`), the `sid` is in use or malformed
  (`sid`), or the policy's `max_sessions` are open (`busy`).
- **HY-09 Terminal traffic.** `term.in {sid,d}` writes to the terminal,
  `term.resize {sid,cols,rows}` changes its size, output comes back as
  `term.out {sid,d}`. Unknown sessions are ignored.
- **HY-10 Ending a terminal.** `term.close {sid}` hangs the shell up. When
  the shell ends, by itself, by `term.close` or because `until` passed, the
  agent sends `{"t":"term.exit","sid":…,"code":…,"reason":"exit"|"closed"|
  "expired"}`.
- **HY-11 Revocation.** `{"t":"revoke"}` ends every session, marks the
  machine file revoked and stops the agent with exit code 3.
- **HY-12 Audit, not content.** The agent logs enrollment, connects,
  session start and end with `sid` and `who`. It never logs terminal input
  or output.
- **HY-13 Local policy.** `policy.json` holds `terminal` (default false),
  `shell` (default the service user's login shell, else `/bin/sh`),
  `max_sessions` (default 4) and `max_session_s` (default 28800). Kontor
  cannot change it. `desktop` (default false, `enroll --allow-desktop`)
  allows the desktop (HY-20).

### Desktop (stage 4)

- **HY-20 Finding the desktop.** hypnod speaks D-Bus itself
  (`hypno/lib/dbus.aiml`, `dbus_bus.aiml`: the session bus socket from
  `DBUS_SESSION_BUS_ADDRESS`, else `$XDG_RUNTIME_DIR/bus`, SASL EXTERNAL,
  its own marshalling). A desktop is there when
  `org.gnome.Mutter.RemoteDesktop` has an owner on the session bus. The
  hello's caps carry `desktop` only when the policy allows it and one is
  there; every 20 s the agent looks again and sends `{"t":"caps","caps"}`
  when that changed (a login, a logout).
- **HY-21 A desktop session.** `desk.open {sid, who, until, w, fps, q,
  flip}`: GNOME's RemoteDesktop session with a ScreenCast session on the
  primary monitor (pointer drawn in), no consent dialog for the own user.
  GStreamer (`gst-launch-1.0`, pipewiresrc to jpegenc) makes JPEG frames
  `w` wide (160 to 3840, at most the screen), at most `fps` a second (1 to
  30), quality `q` (10 to 95), upside down with `flip` 1. Answer
  `desk.opened {sid, w, h, fw, fh}` (screen and frame size) or
  `desk.error {sid, reason}`: `denied`, `busy` (one desktop session per
  agent), `sid`, `expiry`, `locked`, `nogst`, `start`. Only the newest
  frame is sent, `desk.frame {sid, n, d}` (base64 JPEG), and only while
  fewer than two are unacknowledged (`desk.ack {sid, n}`).
- **HY-22 Input.** `desk.in {sid, k, ...}`: `move` with x, y in 0..10000 of
  the screen, `btn` with b 272/273/274 (left, right, middle) and down 0/1,
  `scroll` with n steps (-20..20, positive down), `key` with an X keysym
  and down. The agent sends them to GNOME without waiting for answers.
- **HY-23 Ending.** `desk.close {sid}`, the end of `until`, GStreamer
  ending or the connection dropping stop the GNOME session and GStreamer;
  the agent answers `desk.exit {sid, reason}` (`closed`, `expired`,
  `ended`, `lost`).
- **HY-24 Locked screen.** GNOME refuses remote sessions while the screen
  is locked (`locked`). With the GNOME extension "Allow Locked Remote
  Desktop" (`allowlockedremotedesktop@kamens.us`, decided by Nikolai on
  2027-01-01) it allows them: the operator sees the lock screen and types
  the password. hypnod never unlocks by itself.
- **HY-25 Audit.** The agent logs desktop start and end with `sid` and
  `who`, never frames or input.

## Kontor interface (stage 2)

Kontor listens for agents and operator apps on a port of its own, given in
`kontor.yaml`; without the block Hypno is off and its HTTP endpoints answer
409. With a `tls:` block the port speaks `wss://` with the same certificate.

```yaml
hypno:
  port: 8444
roles:
  operator: [hypno]          # the right to see machines and open terminals
```

The first frame of a connection says who it is: `enroll` or `hello` (an
agent, HY-02/HY-03) or `operator`. The rules the tests check:

- **HK-01 Enrollment codes.** `POST /api/v1/hypno/enrollments`
  `{name?, ttl_s?}` needs `admin` and answers `201 {code, expires_ms}`.
  `ttl_s` is 60 to 604800, default 3600. Kontor stores only the code's
  SHA-256.
- **HK-02 Enrolling.** A valid, unexpired code is used up by its first use
  (also when it fails). Kontor makes the machine id (`m-` + 16 hex) and the
  secret, answers `enrolled` and stores the secret's SHA-256, never the
  secret, in `<data>/hypno/machines/<id>.json`.
- **HK-03 Hello.** Unknown machine: reject `unknown`; revoked: `revoked`;
  wrong secret: `secret` (compared in constant time). A second connection of
  the same machine replaces the first.
- **HK-04 Presence.** An agent that sends nothing for 60 seconds is dropped.
  A connection that does not greet within 10 seconds is dropped.
- **HK-05 Machine list.** `GET /api/v1/hypno/machines` (right `hypno`) and
  the operator frame `{"t":"machines"}` list every registered machine:
  `id, online, revoked, enrolled_ms, name, caps`, and while online also
  `host, os, arch, agent, since_ms, last_seen_ms`.
- **HK-06 Operators.** `{"t":"operator","token":<Kontor token>}` is
  answered with `{"t":"welcome","user":…}` when the token is valid and its
  roles grant `hypno` (or `*`); otherwise reject `denied`. Artifact rights
  (`read`, `write`, …) and anonymous access never grant it.
- **HK-07 Sessions.** The operator sends `term.open {machine, cols, rows,
  ttl_s, ref}`. Kontor picks the `sid` and the end (`ttl_s` default 3600,
  at most 28800), answers `term.opening {ref, sid, machine, until}` and
  sends `term.open` with the operator's name as `who` to the agent; offline
  or terminal-less machines give `term.error` `offline` / `denied`.
  `term.opened`, `term.out`, `term.exit`, `term.error` come back to the
  operator. An operator that leaves keeps its sessions for HK-13; an agent
  that leaves ends them with reason `lost`.
- **HK-13 Taking a session up again.** A phone drops its connection when
  the app goes to the background. A session whose operator left waits 15
  minutes (`linger_ms`), then Kontor closes it (`term.end` reason
  `abandoned`). Kontor keeps the last 64 KiB of each session's output in
  memory only. `term.attach {sid}` from an operator of the same user
  answers `term.attached {sid, machine}` and replays that output; an
  operator that still held it hears `term.exit` reason `taken`; an unknown
  or ended sid gives `term.error {sid, reason: "gone"}`. The app keeps
  the sid in storage (`hypno.sid`), logs in again by itself when the
  connection broke under an open terminal, and takes the session up after
  every login, also after a restart; `Ende` closes it for good.
- **HK-08 Only the owner.** `term.in`, `term.resize`, `term.close` reach a
  session only from the operator connection that opened it.
- **HK-12 Typed text.** `term.in` may carry `"text"` (a JSON string)
  instead of `"d"` (base64); Kontor encodes it and the agent always gets
  `d`. The web runtime has no byte functions, so the operator app sends
  `text`.
- **HK-09 Revoking.** `POST /api/v1/hypno/machines/<id>/revoke` needs
  `admin`: the registry marks the machine revoked, its sessions end, an
  online agent gets `revoke` (and stops, HY-11).
- **HK-10 Status.** `{"t":"status","machine","rq"}` from an operator goes
  to the agent and comes back as `{"t":"status","machine","rq","agent":{…}}`,
  or with `"error":"offline"`.
- **HK-14 Desktop relay.** An operator's `desk.open {machine, ref, w, fps,
  q, flip, ttl_s}` needs `desktop` in the agent's caps (else `desk.error
  denied`, or `offline`); one desktop per machine: the same user takes it
  over (the old one ends with `taken`), another user gets `busy`. Kontor
  picks sid and end like HK-07 and answers `desk.opening`; `desk.opened`,
  `desk.frame`, `desk.exit` and `desk.error` go to the owner, `desk.in`,
  `desk.ack` and `desk.close` from the owner only, with only the known
  fields. A desktop does not wait for an operator that left: it ends at
  once (`abandoned`). `{"t":"caps"}` from an agent updates its caps.
  Sessions carry `kind` term or desk; attach is for terminals only.
- **HK-11 Audit.** `<data>/hypno/audit.log` holds one JSON line per code,
  enrollment, refusal, connect, disconnect, operator login, session start
  and end, revocation. Never terminal content or secrets. `<data>/hypno` is
  mode 0700.

One thread serves the Hypno port. It polls every connection without
waiting, under Kontor's lock, so a long request elsewhere (a large upload
being repacked) delays terminal traffic for that time.

## Operator app (stage 3)

`hypno/app/`: one aiml program, built as wasm for the browser
(`exodus-web.json`) and packed into an Android APK (`exodus-apk.json`).
It uses no json, bytes or base64 builtins, since the wasm runtime has
none: frames are read by `lib/frame.aiml`.

- **HA-01 Screen.** `lib/vt.aiml` is a VT100/xterm subset: UTF-8, wrapping,
  tabs, cursor moves, erase and insert, scroll regions, 16, 256 and true
  colours (mapped to 256), bold, reverse, underline, the alternate screen
  and application cursor keys. Characters outside 32..255 are shown as a
  close ASCII sign or `?` (the font covers Latin-1).
- **HA-02 History.** 1000 lines that scrolled off the main screen; a drag
  or the wheel scrolls back, new output jumps to the bottom.
- **HA-03 Answers.** Cursor reports (DSR) and device attributes (DA) go
  back to the program on the target.
- **HA-04 Keys.** Hardware keys and the extra row (Esc, Tab, Strg, arrows,
  `| ~ / -`) become the usual escape sequences; Strg arms the next letter
  as a control code. Text goes out JSON-escaped (HK-12).
- **HA-05 Login.** Server (`host:port` of the Hypno port, `wss://` unless
  `ws://` is written) and a Kontor token with the right `hypno`; the token
  is kept on the device only when "Token merken" is chosen.
- **HA-06 Machines.** The list shows name, online state, host and system
  and refreshes every 10 s; a tap opens a terminal (1 h) on an online
  machine that offers one.
- **HA-07 Size.** The terminal follows the window (and the phone keyboard)
  and tells the agent the new size; `A-`/`A+` change the font. All sizes
  are logical pixels times the screen's pixel ratio (on the web the page
  passes `devicePixelRatio` in storage, `hypno.dpr`), so the app is as
  large on a phone as on a desktop; the login form is centred and keeps
  the focused field above the keyboard.
- **HA-08 Phone.** The APK is a WebView shell that loads the web build from
  its assets; the page asks for the keyboard through
  `AndroidKeyboard.show()`/`hide()`, a long press pastes. It trusts the
  system CAs, the CAs installed by the user and, when `HYPNO_CA` names a
  file at build time, Kontor's own CA. A fixed signing key so updates
  install over the old app; it stays out of the (public) repo, in
  `<venv>/hypno-apk/` (`hypno.keystore`, password in `hypno.pass`). Since
  Android 15 apps draw under the system bars and the keyboard; the activity
  pads the WebView by those insets.
- **HA-09 QR login.** `hypnod qr <host:port> <token-file> [--svg <file>]`
  shows `hypno://login?server=<host:port>&token=<token>` as a QR code
  (byte mode, level M, versions 1 to 10; `hypno/lib/qr.aiml`) in the
  terminal. The APK registers the `hypno://login` link, so the phone's
  camera opens the app with it; the activity hands the link to the page
  once (`AndroidKeyboard.link()`), the page stores server and token and
  sets `hypno.go`, and the app connects once after start. The code is the
  token: it is shown only on request and never stored by hypnod.

- **HA-10 Desktop view.** A machine whose caps carry `desktop` gets a
  "Desktop" button in the list. The view asks for frames as wide as the
  screen (1280 to 1920), 15 a second, quality 60, flipped (UI textures are
  bottom-up), decodes each with its own base64 reader and
  `gl.decode_texture`, and acknowledges it. Top bar: keyboard, zoom out,
  zoom in, end; bottom row: Esc, Tab, Ctrl, Alt, Win (armed for the next
  key; Win twice sends Win alone), arrows, Delete, F5.
- **HA-11 Gestures.** A tap clicks, a long press (550 ms) clicks right,
  dragging with one finger drags with the left button held, two fingers
  zoom (1 to 8) and pan; at normal size moving two fingers up and down
  scrolls. The runtime knows one pointer, so `web/shell.html` adds up two
  fingers in localStorage `hypno.pinch`. With a mouse: moves, buttons and
  the wheel go through.
- **HA-12 Breaks.** When the connection drops in the desktop view the app
  logs in again and opens the desktop anew.

```bash
# in hypno/app, with the venv's aiml
aiml build -c exodus-web.json                    # out/hypno_web/
HYPNO_CA=<kontor-ca.crt> aiml build -c exodus-apk.json   # out/hypno_<code>.apk
```

Tests: `tests/hypno_vt.aiml` (screen, keys, frames) and the app section of
`tests/hypno_kontor.aiml` (the app's connection against a real Kontor and
`hypnod`). The desktop part of `tests/hypno_kontor.aiml` runs with
`HYPNO_TEST_DESKTOP=1` and a session bus with GNOME's remote desktop (a
headless `gnome-shell --headless --virtual-monitor 1280x720` does);
without it the agent sees no desktop and a desk.open is refused.

## Open decisions

- Session trust model end to end (today: TLS to Kontor, Kontor relays).
- Exact Kontor API paths for operators, machine identity lifecycle and
  authorization scopes (stage 2).
- Required fleet size, concurrent sessions and availability targets.
- Optional Cosmos integration.
