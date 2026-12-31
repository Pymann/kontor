# Hypno — target architecture

Status: draft / proposed, 2026-12-31. This is a target architecture, not a
description of implemented functionality.

## Goal

Hypno is a remote machine management system for the Cosmos ecosystem. It
provides authorized access to a fleet of machines through a central Kontor
instance, including hosts and operator clients that have no graphical desktop.

It must be possible to operate the system from a terminal alone. Remote
desktop is an optional capability, not a prerequisite for connectivity.

## Roles and boundaries

| Component | Responsibility |
|---|---|
| Kontor | Enrollment, machine registry, presence, authorization, session brokering and audit |
| `hypnod` | Explicitly installed machine agent; reports capabilities and serves authorized requests under local policy |
| `hypnoctl` | Headless operator client for discovery and authorized remote sessions |
| Web UI / desktop client | Optional graphical operator interface |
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
        CLI["hypnoctl — CLI / headless"]
        UI["Web UI / desktop client (optional)"]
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

    CLI -->|Authenticated discovery and session request| API
    UI -->|Authenticated discovery and session request| API
    A -->|Outbound authenticated control channel| API
    B -->|Outbound authenticated control channel| API
    C -->|Outbound authenticated control channel| API
    API -->|Authorized session allocation| RELAY

    CLI <-->|Authorized session traffic| RELAY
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
- The API, CLI and optional UI expose only machines the requesting identity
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
| Remote desktop | No | Optional; requires support and permission |

A capability is not an entitlement: support on the target, operator
authorization and local machine policy must all allow the requested operation.
The operator CLI must not require a display server, browser or graphical
toolkit for normal administration.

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

## Delivery stages (proposed)

1. **Foundation:** explicit enrollment, revocation, online/offline inventory,
   scoped discovery and a headless CLI.
2. **Sessions:** authorized relay transport, terminal and file transfer,
   audit and local capability policy.
3. **Fleet operations:** groups, bounded administrative tasks, service
   management and operational metrics.
4. **Scale:** independently deployable relays, load distribution and
   availability testing.
5. **Optional desktop:** platform-specific desktop capability without
   requiring a GUI on headless targets or operators.

## Open decisions

- Agent implementation language, packaging and first supported platforms.
- Transport and protocol versioning, session trust model and relay deployment.
- Exact Hypno API paths, machine identity lifecycle and authorization scopes.
- Required fleet size, concurrent sessions and availability targets.
- Optional Cosmos integration and desktop protocol.

These decisions are deliberately left open: this document defines the
direction and boundaries, not a final wire protocol or implementation.
