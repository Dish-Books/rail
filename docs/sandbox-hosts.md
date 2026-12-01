# Sandbox hosts (RAIL-229)

A host is a machine Rail starts sandboxes on. Each host names its **engine**, the **platforms** it offers, how it **connects**, and reports its **capacity**. This file is the design and the wire protocol of `rail-host`'s control socket, which RAIL-230 implements on the Mac. It builds on docs/sandbox-socket.md (RAIL-227); the plan it belongs to is "Rail sandboxes over an API".

## The host model

Rail's own host is not a row: it is Rail's Docker, read from config as now, and always offers `web`. Its capacity is Docker's `NCPU` and `MemTotal` less headroom and the browser, and `RAIL_MAX_SANDBOXES` (nil for no cap). Every other host is a row in `sandbox_hosts`, in the Tools context (`Rail.Tools.Schemas.SandboxHost`, prefix `hst`):

| Field | |
|---|---|
| `name` | unique among hosts not removed |
| `engine` | `mac` or `k8s` |
| `platforms` | a subset of `web`, `ios`, `android` |
| `connection` | `access` (through Cloudflare Access) or `private` (directly, on a private address) |
| `token_hash` | SHA-256 of the host's control token |
| `access_client_id` | the Access service token's client ID the host must present, when it comes through Access |
| `reported` | what the host last said it has: `cpus`, `memory_gb`, `slots`, `version`, `os`, `arch` |
| `connected_at`, `seen_at`, `address` | its last connection, the last frame Rail heard, and the address it came from (`Cf-Connecting-Ip` through Access) |
| `removed_at` | a removed host keeps its row, so a sandbox that ran there can still name it |
| `k8s` | a k8s host's namespace, node pool, taint and architecture, images, socket address, storage class, disk sizes and memory per pod (docs/k8s-host.md) |

- **Docker is Rail's own host only.** Rail drives Docker through its own socket. With no SSH and no Docker port, Rail has no way to drive another machine's Docker, so a row's engine is never Docker.
- **Mac** hosts are added in the Hosts tab, offering `web`, `ios` and `android` unless the admin unticks one. Rail makes the control token then, shows it once, and keeps only its hash. "New token" replaces it and drops the host's connection.
- **k8s** hosts are added in the Hosts tab too, offering web only, connecting privately and with no control token: Rail runs in the same cluster and drives it through its API as its Google service account, through Workload Identity (docs/k8s-host.md). The cluster answering is the host being online, and its node pool's allocatable CPUs and memory are its capacity.
- `sandboxes` gains `host_id` (nil on Rail's own host) and `platform`; the `host` string goes. A sandbox's disk is on its host, so a sandbox keeps its host for life. One whose host was removed is ended at its next start and a new one placed; its checkout comes back from the task's repo in Rail.

## Placement

The admission line stays one line, oldest first. What changes is that each command is admitted **on a host**:

1. A command whose task has a sandbox goes to that sandbox's host.
2. Otherwise Rail picks, in order (Rail's own host first, then by name), the first host that is connected, not removed, offers the sandbox's platform, has a free slot (or an idle sandbox to stop for one, as `free_slot` does now), and has the command's CPUs unreserved.
3. A command that fits nowhere waits, and **blocks only the hosts it could have used**. A younger command never starts ahead of it there, but a command for another host does.

CPUs are reserved per host: a command reserves its CPUs on the host its sandbox is on. `refuse` checks against the largest host that offers the platform. `Rail.Tools.get_sandbox_capacity/0` keeps answering for Rail's own host, and `list_sandbox_hosts/0` gives every host with its capacity and what is reserved and running there.

Under the `local` runtime (dev and the suite) commands run beside Rail as now. Hosts are listed, and placement runs in its tests, but no command goes to one.

## Engines

Starting and stopping a sandbox's compute, and ending its disk, go through its host's engine:

| | Docker (Rail's host) | Mac (`rail-host`) | k8s |
|---|---|---|---|
| make the disk | a volume | `create`: a macOS user, its home, and the checkout's folder | two PersistentVolumeClaims (ReadWriteOnce, Hyperdisk on C4A): the checkout, with its Postgres's data beside it, and the scratch folder |
| start | a container, with the runner put in | `start`: the runner as that user | a pod in the host's namespace and node pool (arm64 on C4A), non-root, little CPU asked and no CPU limit, with the runner copied in by an init container and its Postgres beside it |
| stop | stop and remove the container | `stop`: the user's processes | delete the pod, keeping the claims |
| end | remove the volume | `delete`: the user and its home | delete the pod and the claims |
| what is running | containers by label (`reconcile_sandboxes`) | the host's `hello` and `state` messages | pods by label (`reconcile_sandboxes`) |
| capacity | `NCPU` and `MemTotal`, less headroom | what `hello` and `capacity` report | the node pool's allocatable CPUs and memory |

The Docker code is RAIL-227's, moved behind the same switch. The Mac engine is new: each step is a `call` on the host's control socket, and fails with `:host_offline` when it is not connected. The k8s engine (`Rail.Tools.KubeEngine`) makes each step a call on the cluster's API, and fails with what the API said. Everything after the runner's `hello` is the same on every host.

## Connections

- **Through Cloudflare Access** (`access`): the Mac reaches Rail only as `https://rail.dishbooks.com/sandbox/socket...`, through the tunnel. The Access application, its Service Auth policy, a service token per host and the IP allowlist are Terraform in DishBooks (Dish-Books/dishbooks#1750), applied: the app, its policy (service token and the Mac mini's IP) and the Mac mini's token exist. Rail creates and changes nothing in Cloudflare, and never holds a host's Access secret; that goes into `rail-host`'s root-only config by hand (RAIL-230). Rail checks what Access signed, as RAIL-227 does, and, when the host has an `access_client_id`, that the token's `common_name` is that client ID, so one host's service token cannot speak for another.
- **Private** (`private`): a host inside Rail's network or cluster dials Rail's private address. Rail lets a request without `Cf-Ray` in only from loopback or from `RAIL_PRIVATE_NETWORKS` (CIDRs, none by default), on both sockets. A k8s host's pods are always private: each runner dials the socket's listener on Rail's own pods (`RAIL_SANDBOX_LISTEN_ADDRESSES`), through a Service, on its own token, with no host to relay it, and Rail lets it in only from a private peer.
- A host must come the way its row says: an `access` host's request must carry Access's assertion, and a `private` one must come from a private peer.
- Rail never SSHes into a host, uses no Tailscale, and no host opens a Docker port. Hosts pull their own images (Artifact Registry) and build their own caches (RAIL-230).

## rail-host's control socket

One WebSocket per host: `GET /sandbox/socket/host`, under the sandbox socket's path, so the Access application Dish-Books/dishbooks#1750 defines for `/sandbox/socket` and `/sandbox/socket/*` covers it with no change, with:

- `X-Rail-Host-Token: <token>`, the host's control token;
- `X-Rail-Host: <rail-host version>`;
- `CF-Access-Client-Id` and `CF-Access-Client-Secret`, through Cloudflare.

Rail refuses before upgrading when the token names no host, the host is removed, or the connection does not match the host's `connection`. A new connection for a host replaces the old one.

**Framing is RAIL-227's.** Text frames are JSON, `{"t": "<type>", ...}`. Binary frames keep the 13-byte channel header (`channel: u32 | stream: u8 | offset: u64 | payload`) but no channel uses them yet; Rail closes the socket on one. Heartbeats are the same: the host pings every `ping_ms` (20 s), and Rail closes a socket it has heard nothing on for 60 s. The host reconnects with jittered backoff, 0.5 s doubling to 30 s.

### Host to Rail

| `t` | Fields | |
|---|---|---|
| `hello` | `version`, `os`, `arch`, `cpus`, `memory_gb`, `slots`, `sandboxes: [{id, state: "running" \| "stopped"}]` | first, on every connection. `cpus` and `memory_gb` are what sandboxes may use; `slots` how many may run at once (1 on the Mac mini) |
| `capacity` | `cpus`, `memory_gb`, `slots` | when any of them changes |
| `cached` | `project`, `commit`, `ok`, `error` | when a project's cache build ends (RAIL-230); Rail logs a failure |
| `state` | `sandbox`, `state: "running" \| "stopped" \| "gone"`, `reason` | when a sandbox's runner exits or its user goes without Rail asking |
| `reply` | `id`, `ok`, `result` or `error` | the answer to a `call` |

### Rail to host

| `t` | Fields | |
|---|---|---|
| `welcome` | `host`, `ping_ms` | after `hello`; `host` is the host's id |
| `call` | `id`, `method`, `params` | see below |

### Calls

Each is idempotent for its sandbox, so Rail may repeat one after a reconnect.

| `method` | `params` | Does, on the host |
|---|---|---|
| `create` | `sandbox`, `path`, `scratch`, `project` | Makes a standard, non-admin macOS user for sandbox `sandbox`, with a fresh home, and the folders `path` (the checkout) and `scratch` (the task's scratch folder) owned by that user alone. Both must be under the host's `path_roots`. `project` names whose cache to clone in. Returns `{user, home}`. A sandbox that has a user already returns it. |
| `start` | `sandbox`, `token`, `env` | Starts `rail-runner` as the sandbox's user with `RAIL_SANDBOX_TOKEN` = `token`, `RAIL_SANDBOX_URL` = Rail's socket, `RAIL_SANDBOX_UNIX_SOCKET` = the relay below, and `env`. A runner already running for it is stopped first. Returns `{pid}`. |
| `stop` | `sandbox`, `grace_ms` | Sends TERM to the user's processes, KILL after `grace_ms`. Keeps the user and its home. |
| `delete` | `sandbox` | Stops the user's processes, deletes the user and its home, and removes `path` and `scratch`. A sandbox with no user is already done. |
| `cache` | `project`, `commit`, `command` | Queues a build of `project`'s cache: `command` run on its default branch at `commit` (RAIL-230, docs/mac-host.md). Returns `{state: "cached"}` when the host has it at that commit, `{state: "queued"}` otherwise; `cached` says how it went. Rail tells each host on hello, for every active project with a Mac setup command, and when a project's default branch moves. |

### The relay

`rail-host` serves `RAIL_SANDBOX_UNIX_SOCKET` for each sandbox user, readable by that user only, and relays each WebSocket upgrade on it to Rail's sandbox socket as its own connection, adding `CF-Access-Client-Id`, `CF-Access-Client-Secret` and `X-Rail-Host-Token`. The runner speaks plain HTTP to the relay and `rail-host` makes the TLS connection, so `RAIL_SANDBOX_URL` is Rail's socket with a `ws` scheme. Whatever path the runner asks for, the relay reaches `/sandbox/socket` alone, so the host's token never opens its control socket; it drops any `Cf-*`, `X-Forwarded-*` or host token header the runner sent. After the upgrade it passes bytes both ways unchanged, pings included. Rail lets a sandbox on a Mac host connect only with its host's token beside its own, so a sandbox token that leaks off the Mac is no use. Each sandbox's socket stays its own WebSocket, so `RunnerSocket` is unchanged, and the control socket carries only control. The runner never holds the Access token or the host token.

### What rail-host fetches

Over HTTPS, under the same path and Access application, with the same headers as the control socket; Rail refuses (403) a request whose token or connection doesn't match a host, as it does the socket.

- `GET /sandbox/socket/host/runner`: Rail's darwin/arm64 `rail-runner`, which the image builds beside the Linux ones, with its SHA-256 as `ETag`. The host sends the hash of the one it has as `If-None-Match` before each start and gets 304 while it matches.
- `GET /sandbox/socket/host/archive?project=&commit=`: the project's default branch at `commit`, as `git archive`'s tar, streamed. Only for an active project with a Mac setup command, and only at the commit its fetched default branch is at; 404 otherwise.

## The Hosts tab

Settings › Hosts, for admins, laid out as RAIL-90's option A (`host-table`): a table, then a side sheet for the host picked.

- Rail's own host first, then the rest by name. Columns: Host (name, engine under it), Platforms, CPUs, Memory, Image, Status. CPUs and memory are what the host reports for sandboxes, with what is reserved now. Image is Rail's sandbox image on Rail's host; a Mac shows "Project caches". Status is Connected since, Disconnected (last seen), Never connected, or for Rail's host whether Docker answers. Each row shows its running sandboxes against its slots.
- It updates without a reload: hosts broadcast on `sandbox_hosts` as they connect, report and drop, and sandboxes on `sandboxes` as now.
- **Add host**: name, engine (Mac or k8s), platforms, connection, Access client ID; for k8s, its cluster settings instead of the connection. The sheet then shows a Mac's control token once, with Copy, and how `rail-host` takes it. A k8s host has none.
- A host's sheet edits its name, platforms, connection and Access client ID, shows its figures and address, makes a new token, and removes it, after a modal. Removing drops its connection and places nothing more there.

## Left to other tickets

- RAIL-230 built `rail-host` (`host/`, docs/mac-host.md): the Mac's setup, caches, and `/srv` through `synthetic.conf`.
- RAIL-231 (docs/mac-host.md, "Tasks on the Mac"): tasks span platforms, so a command asks for its platform's sandbox, and a task has a sandbox per host it needs. Placement picks the host of the task's sandbox that runs the command's platform, else the first host offering it, and holds memory reservations as it does CPUs.
- RAIL-228: everything a sandbox is still mounted or networked with.
- The k8s engine is built (docs/k8s-host.md); Rail itself moving into the cluster is not.
