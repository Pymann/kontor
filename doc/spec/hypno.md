# Hypno — target architecture

Status: draft, 2026-12-31. Target architecture; the machine agent `hypnod`
(stage 1, §Agent protocol) is being built, everything else is not implemented.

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
| Remote desktop | No | Later stage; requires support and permission |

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
  cannot change it.

## Open decisions

- Session trust model end to end (today: TLS to Kontor, Kontor relays).
- Exact Kontor API paths for operators, machine identity lifecycle and
  authorization scopes (stage 2).
- Required fleet size, concurrent sessions and availability targets.
- Desktop capture and compression protocol (stage 4).
- Optional Cosmos integration.
