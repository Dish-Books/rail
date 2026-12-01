# Mac hosts

Every sandbox is a pod in Rail's cluster (docs/sandbox-socket.md). A host is a Mac that lends its iOS simulator and Android emulator to one task at a time, over SSH through Rail. This file is the host model and the wire protocol of `rail-host`'s control socket; `rail-host` itself is docs/mac-host.md.

## The host model

Each Mac is a row in `sandbox_hosts` (`Rail.Tools.Schemas.SandboxHost`, prefix `hst`):

| Field | |
|---|---|
| `name` | unique among hosts not removed |
| `platforms` | a subset of `ios`, `android` |
| `connection` | `access` (through Cloudflare Access) or `private` (directly, on a private address) |
| `token_hash` | SHA-256 of the host's control token |
| `access_client_id` | the Access service token's client ID the host must present, when it comes through Access |
| `reported` | what the host last said: `version`, `os`, `arch`, `ssh_host_key` |
| `connected_at`, `seen_at`, `address` | its last connection, the last frame Rail heard, and the address it came from |
| `removed_at` | a removed host keeps its row |

Hosts are added in Settings › Hosts. Rail makes the control token then, shows it once, and keeps only its hash. "New token" replaces it and drops the host's connection.

## Grants

A grant (`mac_grants`) lends a host to one task's process: the host, the task's macOS user, the serial of the certificate Rail signed, when it expires and when it was released. A host has at most one live grant (`mac_grants_live_host_index`), so a second task waits.

- `Tools.grant_mac/2` makes the task's macOS user on the host (`create`), signs a fresh key for it and returns the files the pod needs (`/tmp/rail-mac/key`, `key-cert.pub`, `known_hosts` and `config`). It answers `{:error, :busy}` while another task holds the Mac.
- `Tools.release_mac/1` ends a process's grant. The Follower calls it when the process exits, so a grant never outlives its turn or command.
- `Tools.end_task_sandbox/1` releases the task's grants and tells each host to delete the task's user.

**The certificate authority.** Rail keeps one ed25519 CA (`ssh_authorities`), made the first time it is needed. rail-host fetches its public key from `GET /sandbox/socket/host/ssh-ca` and installs it as sshd's `TrustedUserCAKeys`. Each grant's certificate names the task's macOS user as its only principal and is valid until the grant expires, so a key copied out of the pod is worth nothing after that, and nothing at all while the tunnel is closed.

## Connections

- **Through Cloudflare Access** (`access`): the Mac reaches Rail only as `https://<rail>/sandbox/socket...`, through the tunnel, with a service token of its own. Rail checks what Access signed, and, when the host has an `access_client_id`, that the token's `common_name` is that client ID, so one host's service token cannot speak for another.
- **Private** (`private`): Rail lets a request without `Cf-Ray` in only from loopback or from `RAIL_PRIVATE_NETWORKS`.
- Rail never SSHes into a host itself: SSH goes from a task's pod, through Rail, to the Mac's sshd on loopback.

## rail-host's control socket

One WebSocket per host: `GET /sandbox/socket/host`, with `X-Rail-Host-Token: <token>`, `X-Rail-Host: <rail-host version>`, and `CF-Access-Client-Id` and `CF-Access-Client-Secret` through Cloudflare. Rail refuses before upgrading when the token names no host, the host is removed, or the connection does not match the host's `connection`. A new connection for a host replaces the old one.

Framing is the runner socket's: JSON text frames, and binary frames with the 13-byte channel header (`channel: u32 | stream: u8 | offset: u64 | payload`). The host pings every `ping_ms` (20 s), and Rail closes a socket it has heard nothing on for 60 s.

### Host to Rail

| `t` | Fields | |
|---|---|---|
| `hello` | `version`, `os`, `arch`, `ssh_host_key`, `sandboxes: [{id, state}]` | first, on every connection. Rail deletes users whose task has ended and stops those with no live grant |
| `state` | `sandbox`, `state`, `reason` | logged |
| `cached` | `project`, `commit`, `ok`, `error` | when a project's cache build ends; Rail logs a failure |
| `reply` | `id`, `ok`, `result` or `error` | the answer to a `call` |

### Rail to host

| `t` | Fields | |
|---|---|---|
| `welcome` | `host`, `ping_ms` | after `hello` |
| `call` | `id`, `method`, `params` | see below |
| `open` | `ch`, `kind: "tcp"`, `sandbox` | a channel to the Mac's sshd on `127.0.0.1:22`, for the task's user |

### Calls

Each is idempotent, so Rail may repeat one after a reconnect.

| `method` | `params` | Does, on the host |
|---|---|---|
| `create` | `sandbox`, `path`, `scratch`, `project` | Makes a standard, non-admin macOS user for the task, in the `rail-sandbox` group, with a fresh home and its principals file, and clones `project`'s cache into it. Returns `{user, home}`. |
| `stop` | `sandbox`, `grace_ms` | Sends TERM to the user's processes, KILL after `grace_ms`. Keeps the user and its home. |
| `delete` | `sandbox` | Stops the user's processes and deletes the user and its home. |
| `cache` | `project`, `commit`, `command` | Queues a build of `project`'s cache on its default branch at `commit` (docs/mac-host.md). |

### `tcp` channels

Rail opens one for each `mac` channel a task's runner opens while it holds a grant (`HostSocket.open_tcp/3`), and passes bytes both ways on stream 0 with the runner socket's window and acks. Either end's `eof` half-closes; `close` ends it. When the host's socket drops, every bridged runner channel is closed.

### What rail-host fetches

Over HTTPS, under the same path, with the same headers as the control socket:

- `GET /sandbox/socket/host/ssh-ca`: the CA's public key.
- `GET /sandbox/socket/host/archive?project=&commit=`: the project's default branch at `commit`, as `git archive`'s tar, for its cache build.

## The Hosts tab

Settings › Hosts, for admins: a table of Macs (name, platforms, status), then a side sheet for the one picked, which edits its name, platforms, connection and Access client ID, makes a new token, and removes it after a modal. It updates without a reload as hosts connect and drop.
