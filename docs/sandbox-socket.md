# Sandboxes over one socket

Every sandbox is a pod in Rail's cluster running `rail-runner`, which holds one WebSocket to Rail and reaches Rail over nothing else. Nothing of an agent's runs in Rail's own pod. This file is the design and the wire protocol.

## What a sandbox is

A task's sandbox is its **disk** and, while the task has work, its **pod**.

- **The disk** is one PersistentVolumeClaim per task (`Rail.k8s().storage_class`, `disk_gb`), with subPaths: `checkout` (the task's checkout, `deps`, `_build` and all), `scratch` (its scratch folder) and `data/<name>` for each container `.rail/sandbox.yml` declares. It lives until the task's checkout is removed (`KubeEngine.end_disk/1`).
- **The pod** runs the project's image (`sandbox_image`, a project setting) with `rail-runner` as its main container. Rail makes it when one of the task's commands starts, never waits for it to be scheduled, and deletes it once the task has had nothing running for `idle_seconds` (30 by default), checked when each command ends and every minute. While it runs, the pod is resized in place to what its running commands ask for together. A restart is a new pod, the runner's hello and a checkout that finds the disk already has one. Whatever the agent left running stops with it.
- Every command still gets its own `OsProcess` row, under the task's `sandboxes` row. A task has one live sandbox at a time.

**Scheduling is the cluster's.** A command's pod asks for its role's CPUs and memory (`reserved_cpus`, `reserved_memory_gb`) as requests, with no limits, so a pod uses whatever CPU the others leave idle. Rail keeps no line of its own: a pod with no room waits as Pending, the autoscaler answers, and Rail shows what the pod says (`sandboxes.note`) on the task. Rail holds back only an agent turn whose account is signed out and an iOS or Android command while the Mac is lent to another task (`AdmitSandboxes`).

**What is in the pod**, all on the pod's loopback:

- `prepare`, an init container of the project's image that makes the disk's folders.
- `browser`, a native sidecar (`Rail.k8s().browser_image`, `chromedp/headless-shell` by default) listening on `127.0.0.1:9222`, with the scratch folder mounted read only so a page an agent wrote there opens from its path. Rail drives it over `devtools` channels through `Rail.Tools.DevtoolsBridge`.
- Each container `.rail/sandbox.yml` declares, as a native sidecar the runner waits on (below).
- `runner`, the project's image running `rail-runner`.

The pod runs as user 1000 with the `RuntimeDefault` seccomp profile and no service account token.

**No account's login** is in a sandbox. Claude Code runs with `ANTHROPIC_BASE_URL` at the runner, which carries each request over the socket to Rail's Claude proxy (below), and Rail adds the credential of the account the turn was placed on. Login, refresh and `/usage` run in Rail.

**The design kit.** A sandbox cannot reach Rail's port, so a Plan or Review lead turn gets a copy of the design kit in `<scratch>/design-kit` with its `exec`, and its brief loads it from `file://` there; Rail serves either address as its own `/design-kit` when it shows a page.

**A pass's sandbox.** Triage, support, issue chat and curator passes (`Rail.Tools.run_agent/3`) run in a pod of their own: a `sandboxes` row of kind `:pass`, owned by no task, with its project, the account it runs on and the hash of its MCP token.

- It has no disk. It works on the checkout of the default branch baked into the project's image at `Rail.k8s().seed_checkout` (`/workspace`), as it is: no fetch and no setup, so it is ready on the runner's hello.
- The folders it reads and writes are in-memory folders at the paths its brief names. What Rail wrote for it (the thread, the conversation, the chat so far, the learnings files) goes in on `put` channels before its `exec`, so a pod per run loses nothing.
- It hands its result in with the MCP tool `submit_result`. The pass's token is good for that while the process waiting on it lives, and only from its own sandbox.
- Rail deletes its pod and ends its row when the run exits, times out or loses its runner. Boot ends any pass pod it finds from before.

**The scratch folder.** A task's scratch folder in the pod is the disk's `scratch` subPath, at the task's `scratch_path`. Rail's own scratch folder for the task stays in Rail's pod:

- What Rail writes for its agents goes in with each agent turn on `put` channels: the turn's system prompt file, `design/manifest.json` and `design/picked`, and `attachments/`, `fix_plans/`, `learnings/`, `qa/`, `reports/`, `reviews/` and `stages/` (`Rail.Tools.Utils.ScratchFiles`; a file over 10 MiB stays behind). During a turn, `browser_connect` writes its driver the same way (`Tools.put_scratch_file/4`).
- What an agent writes that Rail reads, Rail fetches on a `get` channel when the agent hands it in (`Tools.fetch_scratch_file/3`).

## Containers from the repo

A project lists the containers its tasks need besides the runner and Chrome in `.rail/sandbox.yml`, read from the task's branch in Rail's repo for the task when its pod starts (`Rail.Tools.Schemas.SandboxContainer`). Rail assumes no database. Rail's own:

```yaml
containers:
  - name: postgres
    image: pgvector/pgvector:pg17-trixie
    env: {POSTGRES_PASSWORD: postgres, PGDATA: /var/lib/postgresql/data/pgdata}
    args: ["-c", "listen_addresses=localhost"]
    data: /var/lib/postgresql/data
    cpu: 0.25
    memory: 512Mi
    ready: {exec: [pg_isready, -h, localhost]}
```

| Field | |
|---|---|
| `name` | lowercase letters, digits and `-`; not `runner`, `browser` or `prepare` |
| `image` | any image the cluster can pull |
| `command`, `args` | lists of strings |
| `env` | a map of strings |
| `data` | where the container's `data/<name>` subPath of the disk is mounted, so its data lasts as long as the task's checkout |
| `cpu`, `memory` | its requests; no limits |
| `ready` | `{tcp: <port>}` or `{exec: [...]}`: the startup probe the runner waits on. A `tcp` check reaches the container on the pod's own address, so a service that listens on `localhost` alone needs an `exec` check, as Rail's Postgres has |

Any other field, or a file that does not parse, fails the start with an error naming the file. Each container runs as user 1000 with the pod's security context, so an image that needs root at start does not run.

## The runner

**Go**, one module in `runner/`, built with `CGO_ENABLED=0` for `linux/arm64`: a static binary. One dependency, `github.com/coder/websocket`.

- It serves HTTP on a loopback port (`RAIL_RUNNER_HTTP`, a free port by default): `/v1/*` for Claude Code and `/mcp` for Rail's MCP server, each request carried over a channel.
- One binary, several names by `argv[0]` or subcommand: `rail-runner` the daemon, `git-remote-rail` the remote helper, `rail-sign` the `gpg.ssh.program`, and `rail-runner ssh-proxy`, the `ProxyCommand` that reaches the Mac. The daemon links them into `$RAIL_RUNNER_STATE/bin` and puts that first on every command's `PATH`.
- It runs every command as itself. As PID 1 it reaps orphans and forwards signals.
- It is not injected: each project's image copies `rail-runner` and the pinned `claude` from `ghcr.io/dish-books/rail-runner` (`images/rail-runner/Dockerfile`).
- CI's `runner` lane: `gofmt -l`, `go vet`, `go test -race ./...`.

### The runner's environment

| Variable | |
|---|---|
| `RAIL_SANDBOX_URL` | the socket's own listener on Rail's pod, through its Service (`RAIL_SANDBOX_URL` in Rail's own environment) |
| `RAIL_SANDBOX_TOKEN` | this pod's token |
| `RAIL_RUNNER_STATE` | its own folder, `/var/lib/rail-runner`, an `emptyDir` |
| `RAIL_SEED_CHECKOUT` | the checkout the image baked, `/workspace` |
| `RAIL_RUNNER_HTTP` | the address its HTTP listener takes, default `127.0.0.1:0` |

Every command gets `RAIL_MCP_URL`, the listener's `/mcp`. A command whose `exec` says `claude` also gets `ANTHROPIC_BASE_URL`, the listener, and `CLAUDE_CODE_OAUTH_TOKEN`, a random token the runner made for that process alone, worth nothing outside the pod.

## The wire protocol

One WebSocket: `GET /sandbox/socket`, with `X-Rail-Sandbox-Token: <token>` and `X-Rail-Runner: <version>`. Rail lets the request in only from a loopback peer or one in `RAIL_PRIVATE_NETWORKS`, and refuses an unknown token before upgrading. The token is random, made each time a pod is, and kept only as its SHA-256 on the sandbox row.

**Text frames** are JSON control messages, `{"t": "<type>", ...}`, at most 1 MiB. **Binary frames** carry a channel's bytes:

```
| channel: u32 | stream: u8 | offset: u64 | payload |    big-endian, 13-byte header, payload at most 64 KiB
```

`stream` is 0 for a channel's one stream, or a process's 1 (stdout) and 2 (stderr). `offset` is where the payload starts in that stream, so a frame sent twice, after a reconnect, is recognized and its old part dropped. No file ever crosses in one frame: Bandit refuses frames over 8 MB.

### Channels

A channel is a byte stream in each direction. Rail numbers the channels it opens odd and the runner even. Numbers last one connection.

| Kind | Opened by | Carries |
|---|---|---|
| `proc` | Rail, with `exec` or `resume` | a command's stdout (1) and stderr (2) |
| `put` | Rail, with `put` | one file into the pod, stream 0 |
| `get` | Rail, with `get` | one file out of the pod, stream 0 |
| `git` | runner, for `git-remote-rail` | `git-upload-pack` or `git-receive-pack` against Rail's repo for the task |
| `claude` | runner, for a request to `/v1/*` | one HTTP request and its answer |
| `mcp` | runner, for a request to `/mcp` | the same |
| `devtools` | Rail, with `open` | a connection to the pod's Chrome |
| `mac` | runner, for `rail-runner ssh-proxy` | an SSH connection to the Mac, bridged to rail-host's `tcp` channel while the task holds a Mac grant |

### Control messages

Runner to Rail:

| `t` | Fields | |
|---|---|---|
| `hello` | `runner`, `os`, `arch`, `procs: [{id, state, out, err}]` | first, on every connection |
| `started` | `id`, `pid` | |
| `exit` | `id`, `code`, `signal`, `oom`, `out`, `err` | |
| `open` | `ch`, `kind`; for `git` `service`; for `claude` and `mcp` `method`, `path`, `headers`, and for `claude` `proc` | |
| `sign` | `id`, `payload` (base64) | a commit or tag to sign |
| `reply` | `id`, `ok`, `result` or `error` | the answer to a `call` |

Rail to runner:

| `t` | Fields | |
|---|---|---|
| `welcome` | `window`, `ping_ms` | after `hello` |
| `put` | `ch`, `path`, `mode`, `size`, `sha256` | a file follows on `ch`; the runner writes it to a temporary file, checks its size and hash on `eof`, renames it into place and answers `close`, with `error` on failure |
| `get` | `ch`, `path` | the runner streams the file on `ch`, then `eof` with `size` and `sha256`; Rail checks them and answers `close`. A missing file is `close` with `error: "missing"`, `code: 404` |
| `exec` | `id`, `ch`, `argv`, `env`, `cwd`, `stdin_path`, `stderr`, `claude`, `checkout` | the command's files and stdin went in on `put` channels first; `stdin_path` is where its stdin was put |
| `head` | `ch`, `status`, `headers` | the answer to an HTTP channel's request |
| `resume` | `id`, `ch`, `out`, `err` | send process `id` on `ch` again from these offsets |
| `done` | `id` | settled: its spool may go |
| `signal` | `id`, `signal: "TERM" \| "KILL"` | |
| `signed` | `id`, `signature` or `error` | the answer to `sign` |
| `call` | `id`, `method`, `params` | see below |
| `open` | `ch`, `kind: "devtools"`, `port` | a channel to `127.0.0.1:<port>` in the pod, the pod's Chrome |

Either way: `ack` (`ch`, `stream`, `offset`), `eof` (`ch`, `stream`) and `close` (`ch`, `error`, `code`).

### Calls

| `method` | Does, in the pod |
|---|---|
| `checkout` | Makes the task's checkout on the disk if it holds no `.git`: cloned from `rail::task` with the image's checkout as alternates, so only what the image lacks crosses the socket, then repacked so the alternates go, and the seed's ignored files (`deps`, `_build`, `node_modules`) copied in. Then checks out the branch, restoring `refs/rail/wip` over it when Rail has one, and moves a checkout that is behind Rail's branch up to it as before. |
| `sync` | Pushes `HEAD` to `refs/heads/<branch>`, `refs/ci-receipts/*` and a snapshot of uncommitted work to `refs/rail/wip`. |

### HTTP channels

The runner forwards a request's method, path and an allowlist of headers in `open`, its body on stream 0, then `eof`. Rail answers with `head`, the body, then `close`.

- **`claude`**: Rail forwards only `POST /v1/messages` and `/v1/messages/count_tokens`, for an agent process running in this sandbox, to `api.anthropic.com` with the OAuth token of the account the turn was placed on (`Rail.Tools.SandboxProxy`). Claude Code runs with `CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC=1`, so it sends nothing but messages.
- **`mcp`**: Rail's MCP server answers it, for a run token whose process runs in this sandbox.

**Claude's config and transcripts.** An agent's `CLAUDE_CONFIG_DIR` is `/tmp/rail-claude` in the pod. It is the `claude` folder on the task's own disk, so a conversation's transcript stays there between pods and `--resume` needs nothing from Rail. Each turn puts `.claude.json` there, trusting the checkout. Since no transcript belongs to an account, a resumed conversation runs on whichever account has the most usage to spare.

### Flow control

Per stream and per direction, a sender may have at most `window` bytes (1 MiB) sent past the receiver's last `ack`. Process output is acked once it is committed to Postgres.

### Heartbeats and reconnects

The runner pings every `ping_ms` (20 s), and reconnects with jittered backoff, 0.5 s doubling to 30 s, while commands keep running. On every connection it sends `hello` with every process it holds; Rail resumes, settles or ignores each.

### Signing and git

- The checkout's config has `gpg.format=ssh`, `gpg.ssh.program=rail-sign` and the ticket owner's identity. Rail signs only a commit or tag whose committer is the task's identity, with the owner's key, which never leaves Rail.
- For a `git` channel, Rail runs `git upload-pack` or `git receive-pack` on the task's repo, and refuses any pushed ref but `refs/heads/<branch>`, `refs/rail/wip` and `refs/ci-receipts/*`. A channel opened while Rail's disk has lost the repo waits for `Rail.Git.get_or_create_checkout/2` to make it again, holding what the runner sends unacked until git runs. When that fails, or git exits non-zero before writing anything, Rail sends an `ERR` pkt-line before closing, which git prints as `fatal: remote error: ...`.

## Rail's side

- `RailWeb.SandboxSocketController` checks the request and upgrades it to `Rail.Tools.RunnerSocket`, which registers the connection under the sandbox's id and runs `checkout` on each `hello` before anything else goes in.
- **The task's repo** is a bare repository Rail keeps, with the project's clone as alternates. Every git read Rail does about a task runs there, after asking a running sandbox to `sync`. Rail never runs git in a folder a sandbox can write. Both are caches on Rail's disk: a read that finds the repo gone queues `Rail.Git.Workers.RestoreTaskRepo`, which makes it again from `origin` (the branch as Rail last pushed it) and has the task's sandbox `sync` into it, starting a pod on its claim first when it has none.
- **The Follower** parses a process's output from the socket into the run's log and acks it after each commit. Its liveness check reads the sandbox row: a sandbox ended because its pod failed or vanished settles the process with the pod's note.
- **ReconcileSandboxes**, once a minute, compares the pods with the live sandboxes: a missing or failed pod ends its sandbox, a pod waiting to be scheduled updates its note and tells the running processes' runs, an idle sandbox stops, and a pod with no live sandbox is deleted.
- **Boot** adopts each live sandbox's running processes by starting their Followers, which wait for the runner's `hello`.

## The Mac

The Mac mini only lends its iOS simulator and Android emulator, one task at a time (docs/mac-host.md). The rest of the task stays in its pod.

- **A grant** (`mac_grants`) lends the Mac to one task's process until it expires or is released. An agent asks with the MCP tool `mac_connect`, which waits for the Mac, and gives it back with `mac_release`; a turn's grant ends with the turn. An iOS or Android CI command gets one before it starts and gives it back when it exits.
- **The certificate.** Rail is an SSH certificate authority (`ssh_authorities`). For each grant it makes a fresh ed25519 key and signs it with `ssh-keygen -s` for the task's macOS user, valid until the grant expires, and puts the key, the certificate, the Mac's pinned host key and an `ssh_config` into the pod under `/tmp/rail-mac`.
- **The tunnel.** `ssh -F /tmp/rail-mac/config mac` runs `rail-runner ssh-proxy`, which opens a `mac` channel. Rail opens it only while the task holds a live grant, and bridges it to a `tcp` channel on the Mac's control socket, which rail-host dials to the Mac's sshd on loopback. So `ssh mac`, `rsync` and `ssh -R` work from the pod, and the simulator reaches the task's app on its own localhost.
- **iOS and Android CI** commands run in the pod, which copies the checkout to the Mac with `rsync` and runs the command there over `ssh`.
- `run_device` drives the device with `priv/device/{ios,android}.sh` over the same SSH, and copies pictures and recordings back to the pod's scratch.
