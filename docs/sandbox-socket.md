# Sandboxes over one socket (RAIL-227)

Each sandbox runs `rail-runner`, which holds one WebSocket to Rail and reaches Rail over nothing else. The same binary runs in a Docker container on Rail's host, as a macOS user of its own on the Mac mini, and later in a k8s pod. This file is the design and the wire protocol; the plan it belongs to is "Rail sandboxes over an API".

## What a sandbox is

A sandbox is a task's **disk** and, while the task has work, its **compute**.

- **The disk** holds the task's checkout, `deps`, `_build` and all, so a sandbox comes back in seconds without running setup again. On Rail's Docker host it is a Docker volume, `rail-sandbox-<sandbox id>`, mounted at the task's `worktree_path`; on the Mac, the home folder of the task's own macOS user; in k8s, a PersistentVolumeClaim. It lives until the task's checkout is removed.
- **The compute** is a container (on the Mac, the task's user's processes; in k8s, a pod) running `rail-runner`. Rail starts it when one of the task's commands is admitted and stops it once the task has had nothing running for `idle_minutes` (2 by default; Boot looks once a minute, so it is 2 to 3 in practice). A restart is a new container, the runner's hello and a checkout that finds the disk already has one: seconds. Whatever the agent left running stops with it, as a turn's brief already says.
- Every command still gets its own `OsProcess` row, under the task's `sandboxes` row.

**Capacity.** Each command still reserves its role's CPUs while it runs, and the line admits oldest first, as now. Those reservations are what bound how many containers run at once, and an idle one stops after `idle_minutes`. A host that needs a hard cap as well sets `RAIL_MAX_SANDBOXES`: a command whose task has no running container then waits for a slot, and idle containers give theirs up first. The container's CPU shares are the sum of what its running commands reserve.

**No account's login** is in a sandbox (RAIL-228). Claude Code runs with `ANTHROPIC_BASE_URL` at the runner, which carries each request over the socket to Rail's Claude proxy (below), and Rail adds the credential of the account the turn was placed on. So turns on different accounts share one container, and only Rail refreshes a login.

**What is no longer mounted:** the checkout (now the volume), the project's clone, the account's login, the task's scratch folder, and the mise folder (a read-only `rail-mise` Docker volume instead, for projects with no image of their own; a project's own image carries its toolchains, below). No sandbox binds anything of Rail's disk, a pass's included (below).

**A network of its own.** Under Docker every sandbox, a pass's included, is on `rail-sandboxes`, a Docker bridge network Rail makes on its own bridge of that name (`Tools.ensure_sandbox_network/0`; `172.30.0.0/24` by default), with its sandboxes cut off from each other (`enable_icc=false`). Of the host they reach only the socket's own listener on the network's gateway, `172.30.0.1:4001`, which serves `/sandbox/socket` and nothing else (`RailWeb.SandboxListener`); `scripts/deploy.sh` firewalls the rest of the host from that bridge, so a sandbox reaches neither Rail's port nor the shared Postgres. A runner on that network is let into the socket by its peer address, as one on loopback is. A sandbox still reaches the internet, for its dependencies.

**Its own Postgres and browser.** Beside a task's container, in its network namespace, so on its loopback where a project's config looks:

- a Postgres of its own (`pgvector/pgvector:pg17-trixie`, `postgres`/`postgres`), its data on a volume beside the checkout's, started with the container, which Rail waits for before the sandbox is used;
- once an agent asks for a browser, a headless Chrome of its own, listening on `127.0.0.1:9222`, which reads the sandbox's scratch folder so a page an agent wrote there opens from its path. The agent's scripts drive it there. Rail drives it over `devtools` channels: `Rail.Tools.DevtoolsBridge` listens on a loopback port of Rail's own for the sandbox and carries each connection to it over a channel of its own, so `Rail.Tools.Browser` speaks to it as to a Chrome beside Rail.

Both go when the container does, and their volumes when the checkout's does. Rail beside a project's own checkout, with no Docker, keeps one Chrome for every task and the machine's Postgres.

**The design kit.** A design page loads Rail's design kit (Tailwind, Phosphor, the phone frames). A sandbox cannot reach Rail's port, so a Plan or Review lead turn gets a copy in `<scratch>/design-kit` with its `exec`, and its brief has the page load it from `file://` there; Rail serves either address as its own `/design-kit` when it shows a page.

**A pass's sandbox.** Triage, support, issue chat and curator passes (`Rail.Tools.run_agent/3`) run in a sandbox of their own: a `sandboxes` row of kind `:pass`, owned by no task, with its project, the account it runs on, where its checkout goes and the hash of its MCP token, and a container with the runner that lasts the one run.

- Its runner checks the project's default branch out with `checkout`, through a `git` channel Rail answers with `git upload-pack` on the clone of the default branch it made for the pass, with that clone's own branches hidden so the runner takes `origin`'s (`Git.pass_git_service/2`). It may not push, and Rail signs nothing for it. A pass that reads no code has no checkout, and is ready on its hello.
- The folders it reads and writes are in-memory folders of the container's own (`tmpfs`), at the paths its brief names. What Rail wrote in them (the thread, the conversation, the draft, the learnings files) goes in with its `exec` as `files`.
- It reaches Claude through the proxy as a turn does, its `exec` id being its sandbox's, on the account the pass picked.
- It hands its result in with the MCP tool `submit_result`, which writes it where the pass reads it on Rail's side (`result.json` in its folder there). The pass's token is good for that while the process waiting on it lives (`Mcp.register_pass/3`), and only from its own sandbox.
- Rail removes its container and ends its row when the run exits, times out or loses its runner. Reconciling, admission and the hosts page count task sandboxes only.

**The scratch folder.** A sandbox's scratch folder is a disk of its own, the Docker volume `rail-<sandbox id>-scratch`, mounted at the task's `scratch_path`, so every path a prompt names is where it was. Rail's scratch folder for the task stays on Rail's disk, never shared:

- The first time a sandbox starts, its scratch disk takes a copy of Rail's folder (for a task from before) and is given to the user commands run as.
- What Rail writes for its agents goes with each agent turn's `exec`, as `files`: the turn's system prompt file, `design/manifest.json` and `design/picked`, and `attachments/`, `fix_plans/`, `learnings/`, `qa/`, `reports/`, `reviews/` and `stages/` (`Rail.Tools.Utils.ScratchFiles`; a file over 10 MiB stays behind). During a turn, `browser_connect` writes its driver with the runner's `write` (`Tools.put_scratch_file/3`).
- What an agent writes that Rail reads, Rail fetches with the runner's `read` when the agent hands it in (`Tools.fetch_scratch_file/2`): a design option's page and screenshot on `save_design_option`, and the files a finding cites on `save_finding`.
- Everything else there is the agent's own, kept on its disk between containers, or Rail's alone: what Rail records of a run, the pictures it takes and the demo frames it records.
- Its disk goes when the task's checkout does.

## The runner

**Go**, one module in `runner/`, built with `CGO_ENABLED=0` for `linux/amd64`, `linux/arm64` and `darwin/arm64`: a static binary with no runtime to install.

- Rust would also give one static binary, but builds slower and asks more of whoever maintains it, and nothing here needs what it adds. An Elixir release carries ERTS per platform and puts a second BEAM in every sandbox.
- One dependency, `github.com/coder/websocket`; the rest is the standard library.
- It serves HTTP on a loopback port of the sandbox's own (`RAIL_RUNNER_HTTP`, a free port by default): `/v1/*` for Claude Code and `/mcp` for Rail's MCP server, each request carried over a channel (below).
- One binary, several names by `argv[0]`: `rail-runner` the daemon, `git-remote-rail` the remote helper, `rail-sign` the `gpg.ssh.program`. The daemon links the other two into `$RAIL_RUNNER_STATE/bin` and puts that first on every command's `PATH`.
- In a container it runs as root and runs every command, and its own git, as `RAIL_RUNNER_UID:RAIL_RUNNER_GID` (1000:1000), so a command cannot touch its spool. Started as an ordinary user, as on the Mac, it runs everything as that user and assumes no root, Linux path or container filesystem: its state folder and every path come from its environment.
- As a container's entrypoint it is PID 1: it reaps orphans, forwards signals, and starts the daemon again if it dies, so the container needs no init of Docker's.
- CI gets a `runner` lane: `gofmt -l`, `go vet`, `go test -race ./...`. `mise.toml` pins Go.
- Rail puts the binary into whatever image a sandbox uses before starting it, with Docker's `PUT /containers/{id}/archive` at `/opt/rail/rail-runner`, and makes it the entrypoint. The image needs nothing of Rail's. Rail's own image carries the binaries for `linux/amd64` and `linux/arm64` at `/app/runner/`. On the Mac, `rail-host` installs the `darwin/arm64` build and starts it as the task's user (RAIL-230).

### The runner's environment

| Variable | |
|---|---|
| `RAIL_SANDBOX_URL` | `ws://172.30.0.1:4001/sandbox/socket` on Rail's host, the socket's own listener on the sandbox network; in-cluster, the service's private address |
| `RAIL_SANDBOX_UNIX_SOCKET` | a unix socket to reach `RAIL_SANDBOX_URL` through: on the Mac, the one `rail-host` relays to Rail |
| `RAIL_SANDBOX_TOKEN` | this container's token |
| `RAIL_ACCESS_CLIENT_ID`, `RAIL_ACCESS_CLIENT_SECRET` | a Cloudflare Access service token, only where the runner itself goes through Cloudflare; on the Mac `rail-host` adds them and only root can read them |
| `RAIL_RUNNER_STATE` | its own folder: by default `/var/lib/rail-runner` as root in a container, `~/.rail-runner` as an ordinary user |
| `RAIL_RUNNER_UID`, `RAIL_RUNNER_GID` | who commands run as, default 1000 |
| `RAIL_RUNNER_HTTP` | the address its HTTP listener takes, default `127.0.0.1:0` |

Every command gets `RAIL_MCP_URL`, the listener's `/mcp`. A command whose `exec` says `claude` also gets `ANTHROPIC_BASE_URL`, the listener, and `CLAUDE_CODE_OAUTH_TOKEN`, a random token the runner made for that process alone. The token names the process to the runner, which keeps it in the process's spool so a restarted daemon still knows it, and is worth nothing anywhere else. It goes when Rail sends `done`.

## The wire protocol

One WebSocket: `GET /sandbox/socket`, with `X-Rail-Sandbox-Token: <token>` and `X-Rail-Runner: <version>`, plus `CF-Access-Client-Id` and `CF-Access-Client-Secret` when set. Rail refuses an unknown token before upgrading. The token is random, made each time a container is, and kept only as its SHA-256 on the sandbox row, the way the MCP run token is. It names one sandbox, so one task.

**Text frames** are JSON control messages, `{"t": "<type>", ...}`. **Binary frames** carry a channel's bytes:

```
| channel: u32 | stream: u8 | offset: u64 | payload |    big-endian, 13-byte header, payload at most 64 KiB
```

`stream` is 0 for a channel's one stream, or a process's 1 (stdout) and 2 (stderr). `offset` is where the payload starts in that stream, counted from the stream's start, so a frame sent twice, after a reconnect, is recognised and its old part dropped.

### Channels

A channel is a byte stream in each direction. Rail numbers the channels it opens odd and the runner even. Numbers last one connection; what outlives a reconnect is named by its own id (an `os_process_id`).

| Kind | Opened by | Carries |
|---|---|---|
| `proc` | Rail, with `exec` or `resume` | a command's stdout (1) and stderr (2) |
| `git` | runner, for `git-remote-rail` | `git-upload-pack` or `git-receive-pack` against Rail's repo for the task, stream 0 both ways |
| `claude` | runner, for a request to its HTTP listener's `/v1/*` | one HTTP request and its answer (below) |
| `mcp` | runner, for a request to its HTTP listener's `/mcp` | the same |
| `devtools` | Rail, with `port` | bytes both ways between a connection to Rail's `DevtoolsBridge` and one the runner dials to `127.0.0.1:<port>` in the sandbox, the sandbox's browser; stream 0 both ways, `eof` when the browser closes its side |

### Control messages

Runner to Rail:

| `t` | Fields | |
|---|---|---|
| `hello` | `runner`, `os`, `arch`, `procs: [{id, state: "running" \| "exited", out, err}]` | first, on every connection; `out`/`err` are the spool's sizes |
| `started` | `id`, `pid` | |
| `exit` | `id`, `code`, `signal`, `oom`, `out`, `err` | `code` is -1 when killed by `signal` (`"KILL"`); `oom` when the sandbox's cgroup killed something for memory meanwhile; `out`/`err` the final sizes |
| `open` | `ch`, `kind`; for `git` `service: "git-upload-pack" \| "git-receive-pack"`; for `claude` and `mcp` `method`, `path`, `headers: {name: [values]}`, and for `claude` `proc`, the process whose token the request carried | |
| `sign` | `id`, `payload` (base64) | a commit or tag to sign |
| `reply` | `id`, `ok`, `result` or `error` | the answer to a `call` |

Rail to runner:

| `t` | Fields | |
|---|---|---|
| `welcome` | `window`, `ping_ms` | after `hello` |
| `exec` | `id`, `ch`, `argv`, `env`, `cwd`, `files: [{path, data, mode}]`, `stdin`, `stderr: "merge" \| "separate"`, `claude`, `checkout` | `data` and `stdin` base64; `files` are written, as the command's user, before it starts; `claude: true` gives the command a token for the Claude proxy; `checkout: {path, branch, head}`, in a sandbox that follows the branch (RAIL-231), resets the checkout to `head`, or to the branch as Rail has it, before the command starts, keeping ignored files; known ids are ignored |
| `head` | `ch`, `status`, `headers: {name: [values]}` | the answer to an HTTP channel's request, before its body |
| `resume` | `id`, `ch`, `out`, `err` | send process `id` on `ch` again from these offsets |
| `done` | `id` | settled: its spool may go |
| `signal` | `id`, `signal: "TERM" \| "KILL"` | to the process's group |
| `signed` | `id`, `signature` or `error` | the answer to `sign` |
| `call` | `id`, `method`, `params` | see below |

Either way:

| `t` | Fields | |
|---|---|---|
| `ack` | `ch`, `stream`, `offset` | everything before `offset` is safe with the receiver |
| `eof` | `ch`, `stream` | the sender will write no more on that stream |
| `close` | `ch`, `error`, `code` | the channel is over |

### Calls

| `method` | `params` | Does, in the sandbox |
|---|---|---|
| `checkout` | `path`, `branch`, `config`, `files`, `follow` | Clones `rail::task` into `path` if it holds no `.git`, with `origin` as that URL and `+refs/remotes/origin/*:refs/remotes/origin/*` as its fetch refspec, and checks out `branch`, restoring `refs/rail/wip` over it when Rail has one, unless `follow` says the sandbox is not the engineer's. Writes `files` only then, so a later connection never undoes a change to them; sets each `config` key with `git config` every time. Returns `{created}`. |
| `sync` | `path`, `branch` | Pushes `HEAD` to `refs/heads/<branch>`, `refs/ci-receipts/*`, and a snapshot of uncommitted work (tracked and untracked, ignored left out, built with a temporary index) to `refs/rail/wip`, all forced. Returns `{head, wip}`. |
| `write` | `files` | Writes files, as the command's user, making their folders. |
| `read` | `path` | Returns `{data}` (base64), or `{missing: true}` when there is no such file. |

### HTTP channels

The runner forwards a request's `method`, `path` and an allowlist of headers (no cookies, nothing hop-by-hop) in `open`, its body on stream 0, then `eof`. Rail answers with `head`, the body on stream 0, then `close` with no `error`. A `close` with an `error` before `head` is answered to the caller as a 502 carrying that error; one after it cuts the body short. The runner writes and flushes each frame as it comes, so a server-sent stream reaches Claude Code as Claude sends it.

- **`claude`**: Rail forwards only `POST /v1/messages` and `/v1/messages/count_tokens`, only for an agent process running in this sandbox whose token the runner vouched for, to `api.anthropic.com` with the OAuth token of the account the turn was placed on (`Rail.Tools.SandboxProxy`, `Rail.Tools.Claude.access_token/1`). A token about to expire is refreshed first by running the CLI beside Rail; a 401 is answered by refreshing once and asking again. Anything else gets a 403 or 401 in Claude's error shape. Claude Code runs with `CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC=1`: with it, the pinned version (2.1.330) sends nothing but messages, and all of them to its base URL; without it, it also calls feature flags, its bootstrap, event logging and a server list on `api.anthropic.com` directly. Its own retries on 5xx and 529 go through the proxy like any request.
- **`mcp`**: Rail's MCP server answers it (`Rail.Mcp.handle_rpc/2`, as `/mcp/internal` does for an agent beside Rail), for a run token whose process runs in this sandbox.

**Claude's config and transcripts.** An agent's `CLAUDE_CONFIG_DIR` is `/tmp/rail-claude`, in the container. Its `exec` writes `.claude.json` there, trusting the checkout, and, for a turn that resumes a conversation, the conversation's transcript at the path the CLI reads for the checkout (`Backend.sandbox_session_dir/1`). After each turn the Follower reads the transcript back with `read` and keeps it in the account's session folder (`Backend.session_dir/2`, RAIL-219), where the next turn on that account takes it from. A new container on the same disk resumes with it.

### Flow control

Per stream and per direction, a sender may have at most `window` bytes (1 MiB) sent past the receiver's last `ack`. The receiver acks once what it got is safe: process output once the batch is committed to Postgres, so the ack is also the durability point. It acks at least every quarter window. The runner's writer takes frames from channels in turn, so a chatty CI run never holds up a push.

### Heartbeats and reconnects

- The runner pings every `ping_ms` (20 s); Cloudflare closes a WebSocket idle for 100 s. Rail closes a socket it has heard nothing on for 60 s.
- The runner reconnects with jittered backoff, 0.5 s doubling to 30 s, for as long as it lives. Commands keep running meanwhile.
- On every connection it sends `hello` with every process it holds. For each, Rail sends `resume` from what it has, `signal` and `done` for one Rail has settled, or, for one it never heard of, nothing. A process Rail expected but `hello` lacks gets its `exec` again.

### Durability

The runner starts each command with its stdout and stderr going straight to files in `$RAIL_RUNNER_STATE/procs/<id>/`, and reads them back to send them, so a command never waits on the socket. It records the exit in `exit.json` there. The spool stays until `done`, which Rail sends once the exit is settled, so a Follower that restarts gets the whole process again from the runner, as it reads the whole stream file today.

### Signing and git

- `git-remote-rail` and `rail-sign` reach the daemon over `$RAIL_RUNNER_STATE/runner.sock`, which any user in the sandbox may use: one JSON line, then bytes.
- The checkout's config, set by `checkout`, has `gpg.format=ssh`, `gpg.ssh.program=rail-sign` (found on the command's `PATH`), `user.signingkey=key::<public key>`, `commit.gpgsign=true`, and the ticket owner's name and email. Git runs `rail-sign -Y sign -n git -f <key> -U <file>`; the shim sends the file as `sign` and writes `<file>.sig`.
- Rail signs only a commit or tag whose committer is the task's identity, with the owner's key, which never leaves Rail (`ssh-keygen -Y sign -n git`).
- For a `git` channel, Rail runs `git upload-pack` or `git receive-pack` on the task's repo with its hardened environment. Before receive-pack sees a push, Rail reads its commands and refuses any ref but `refs/heads/<branch>`, `refs/rail/wip` and `refs/ci-receipts/*`.

## Rail's side

- `RailWeb.SandboxSocketController` at `/sandbox/socket` checks the request (above) and upgrades it to `Rail.Tools.RunnerSocket`, a `WebSock`, which authenticates the token, registers the connection under the sandbox's id, decodes frames, and on each `hello` runs `checkout` before anything else goes in.
- **The task's repo** is a bare repository Rail keeps beside where the checkout used to be, `<worktree_path>.git`, with Rail's config and the project clone's objects as alternates. It holds the branch as the sandbox last pushed it, `refs/rail/wip`, CI receipts, and `refs/remotes/origin/*` as Rail fetched them. Every git read Rail does about a task (the diff, history, fingerprints, base status, the push to GitHub) runs there, after asking a running sandbox to `sync`. Rail never runs git in a folder a sandbox can write.
- **The Follower** keeps its job and, for a sandboxed process, its input comes from the socket instead of a file: it parses stdout into the run's log as now, and acks `stream_offset` after each commit. The exit comes from `exit`. Liveness is the runner's word, or Docker's while the socket is down.
- **Boot** adopts a sandbox's container by its label, and each running process by starting its Follower, which waits for the runner's `hello`. A container that is gone settles its processes from what was logged, as a process adopted dead does today, and leaves its volume.
- **The `:local` runtime** (dev and the suite) has no isolation and no runner: commands run beside Rail and write their stream files as now. Rail makes the same task repo and gets the checkout from it, and `sync` is Rail running the same pushes in the checkout itself, so everything that reads git reads the task repo either way.

## Project images

- A project may name an image, a Docker reference, for its Linux sandboxes. Without one they use `rail-sandbox`. Images are Docker only: on the Mac a project's setup command builds a cache that `rail-host` copies into each task's home with APFS copy-on-write (RAIL-230). The runner does not care where a cache came from.
- The project's own repo builds it on every push to its default branch with Rail's reusable workflow, `.github/workflows/project-sandbox-image.yaml`: `FROM` Rail's sandbox image, then the project's mise toolchains (`mise install`, as root, so sandbox commands read them and can't change them), then its dependencies fetched and compiled into `$RAIL_SANDBOX_CACHE` (`/opt/rail-cache`), which its setup script copies into a task's checkout. The toolchain layer comes first and changes only with the toolchain files. It is tagged with the commit and `main`. Rail's own `sandbox-images.yaml` builds Rail's sandbox image (`rail-sandbox`) and then Rail's project image on it. How a project adopts it is in docs/org-setup.md, step 4.
- **Pinned for life.** A new sandbox pulls the project's image as named (`…/foo:main`) and keeps it by the digest it got (`…/foo@sha256:…`) in `sandboxes.image`, with `project_image` set, so a task keeps one toolchain however often `main` moves. A later container for the sandbox starts from that digest, pulling it again if Docker pruned it. A name with no registry in it (an image the host built) is pinned by its id. Rail pulls from Artifact Registry as its own Google identity (Goth), handed to Docker as `X-Registry-Auth`.
- **No shared toolchain.** A sandbox on its project's image mounts no `rail-mise` volume, and Rail's own `MISE_*_DIR` settings (`MISE_DATA_DIR`) are left out of its commands' environment, so mise finds the image's toolchains. A project with no image keeps Rail's image and the volume, as before; a k8s host has no volume to give, so a project needs an image to run there.
- **Registry: Google Artifact Registry**, `us-central1-docker.pkg.dev/dishbooks-shared/rail-sandboxes`. A project's GitHub Actions push with Workload Identity Federation, so GitHub stores no key: as an account of the repo's own, allowed only from `refs/heads/main` and only in a job of one of Rail's workflows. Rail's VM pulls as its own service account, which reads the repository. The Terraform is `docs/terraform/rail-sandbox-images.tf`, for DishBooks' `.devops/terraform/shared/`. (GHCR would need a GitHub credential on every host to pull private images.)

## The hostname

**`rail.dishbooks.com/sandbox/socket`**, on the hostname and tunnel Rail already has. Cloudflare Access takes an application scoped to a path, and the most specific path wins, so `/sandbox/socket` gets one of its own that allows only Service Auth (a service token per host) from the hosts' IP allowlist, while the rest of `rail.dishbooks.com` keeps its sign-in for people. Rail checks it too: a request that came through Cloudflare (it carries `Cf-Ray`) must also carry a `Cf-Access-Jwt-Assertion` the team signed for that app's audience tag (`CF_ACCESS_SANDBOX_AUD`), and one without `Cf-Ray` is let in only from a loopback peer or one in `RAIL_PRIVATE_NETWORKS`, the socket's own address, not a forwarded one. Anything else is refused before the sandbox token is looked at, so a request that reached Rail's port some other way gets nowhere. Sandboxes on Rail's own host dial the socket's own listener on their network's gateway, `ws://172.30.0.1:4001/sandbox/socket`, and in-cluster hosts the service's private address. On the Mac the runner dials `rail-host`'s local socket, and `rail-host` relays it through the tunnel's path with the host's service token and its own control token, which Rail requires beside the sandbox's for a sandbox on that host (docs/sandbox-hosts.md).

## Left to other tickets

- RAIL-230 and RAIL-231: the same isolation on the Mac's `rail-host` and in k8s.
- RAIL-229 (docs/sandbox-hosts.md): hosts as rows with their engine and platforms, placement by platform, and Rail's side of `rail-host`'s control socket. RAIL-230 builds `rail-host`; a k8s engine comes later.
