# rail-runner

The process inside every Rail sandbox: the main container of a task's pod, running as uid 1000. It holds one WebSocket to Rail and runs the task's commands and git for it. The design and the wire protocol are in [`docs/sandbox-socket.md`](../docs/sandbox-socket.md); this file covers building it and the choices the spec left open.

## Build and test

Go comes from the repo's `mise.toml` (`mise exec -- make ...` if `go` isn't on your PATH).

```sh
make build   # CGO_ENABLED=0 static binary: dist/linux-arm64/rail-runner
make test    # gofmt -l, go vet, go test -race ./...
```

`VERSION=...` sets the version the runner reports (`-X main.version`, default `git describe`, `dev` without ldflags).

The tests run the daemon in-process against a fake Rail (`fake_rail_test.go`: `httptest` plus `coder/websocket`) that serves git channels with a real `git upload-pack`/`receive-pack` on a bare repo and signs with a throwaway `ssh-keygen` key. `TestMain` builds the real binary so `git-remote-rail`, `rail-sign` and `rail-runner ssh-proxy` run for real. They need `git`, `cp` and `ssh-keygen` on PATH. The fake reads no message over 8 MB, as Rail's WebSocket server doesn't, and fails the test on any text frame from the runner over 1 MiB. `RAIL_RUNNER_TEST_BIN` names a prebuilt runner, for running a compiled test binary where there is no Go toolchain. `RUNNER_TEST_LOG=1` shows the daemon's log.

## One binary, three names

By the basename of `argv[0]`:

| Name | What it is |
|---|---|
| `rail-runner` | The daemon. As PID 1 it starts itself again as a child and stays as a minimal init (see Choices). `rail-runner ssh-proxy` is an OpenSSH `ProxyCommand` that reaches the Mac through Rail (see Mac channels). |
| `git-remote-rail` | Git's remote helper for `rail::` URLs. Offers only `connect`; hands the connection to the daemon over `$RAIL_RUNNER_STATE/runner.sock`. |
| `rail-sign` | Git's `gpg.ssh.program`. `-Y sign` goes to Rail through the daemon; anything else (`verify`, `find-principals`, `check-novalidate`) is passed to the real `ssh-keygen`. |

On start the daemon links all three names to itself in `$RAIL_RUNNER_STATE/bin` and puts that folder first on `PATH` for every command and for its own git, so `ProxyCommand rail-runner ssh-proxy` works from any command.

The runner runs everything, commands and its own git included, as its own user (the pod's uid 1000). It never switches users. Built only for `linux/arm64`.

`$RAIL_RUNNER_STATE` (in a pod, `/opt/rail/state`, an `emptyDir`; otherwise `~/.rail-runner`; mode 0755):

```
bin/                rail-runner, git-remote-rail, rail-sign -> the binary
runner.sock         0666
procs/              0700
  <id>/spec.json    the exec (argv, env, cwd, stderr, oom_before, claude_token)
  <id>/stdout       the command's stdout (and stderr with "merge")
  <id>/stderr
  <id>/pid
  <id>/exit.json    {code, signal, oom}
```

## Choices

Where `docs/sandbox-socket.md` left something open, this is the reading taken.

**Ids and messages**

- A process `id` is echoed back exactly as Rail sent it, number or string; its folder is its text form. An id that can't name a folder gets `close` on the exec's channel.
- `exit.signal` is `null` unless a signal killed the process, and then a name without `SIG` (`"TERM"`, `"KILL"`, ...). `oom` is `false` when `memory.events` can't be read (any non-Linux host).
- Before `exit`, the runner sends `eof` on streams 1 and 2 of the channel. `exit` goes out once both files are read to their end and sent (not acked), with those ends as `out`/`err`.
- A command that can't start (not on its PATH, bad cwd, files that can't be written) still settles: its reason goes on stderr, it exits with code 127, and there is no `started`.
- `exec` for a known id is ignored, channel included: Rail gets that process with `resume`.
- `resume` for an unknown id is answered with `close` and `"error": "unknown process"`.
- `close` from Rail on a proc channel stops sending; the process keeps running.
- `done` on a process still running kills its group first, then removes the folder.
- The runner never sends a text frame over 1 MiB (Rail's server drops the whole connection on a frame over its limit). A `close` whose `error` would make it bigger has the error cut to 64 KiB; a call's error is cut to 64 KiB too, and a reply still too big is sent as `ok: false` saying so. Anything else too big is logged and its channel fails instead (an HTTP request gets a 502).
- `sign` ids are integers counted per connection. `signature` is the armored text `ssh-keygen -Y sign` writes to `.sig`, and `rail-sign` writes it verbatim (adding a final newline if missing).
- The `close` the runner sends carries `error` only, except a `get` of a file that isn't there: `"error": "missing", "code": 404`.

**Connections**

- Pings are WebSocket ping frames every `ping_ms`. One unanswered within `max(ping_ms, 5 s)` drops the connection and the runner reconnects.
- Backoff is jittered between half and all of the current step (0.5 s doubling to 30 s), and resets after a connection Rail welcomed.
- `hello` is written before anything else on a connection. Shims (git, sign, ssh-proxy) are served only once Rail has sent `welcome`, and wait up to 30 s for one while the runner reconnects; a sign waits up to 2 minutes for `signed`.
- Calls answer on the connection they came in on; if it's gone, the reply is dropped. `checkout` and `sync` run one at a time; `put` and `get` don't wait for them.
- Control messages from Rail may be up to 16 MiB (a checkout's `files` are the biggest); binary frames are checked against the 64 KiB limit.
- The writer gives control messages priority. Each channel hands it one frame at a time on one unbuffered Go channel, whose blocked senders are served in order, so channels take turns.

**Git channels and shims**

- `git-remote-rail` prints git's blank line once it has connected to the daemon's socket and sent its line. The socket has no reply for `git`; if Rail can't be reached the daemon closes it and git reports the error. `option` lines get `unsupported`.
- Bytes are acked once written to the shim, at least every quarter window and whenever the queue empties. Frames sent twice are trimmed by offset; a gap closes the channel with `"missing bytes"`.
- The shim half-closing becomes `eof`; Rail's `eof` half-closes the socket, and Rail's `close` closes it once everything before it is written. The runner sends `close` itself only when the shim goes away first.

**Files: `put` and `get`**

No file goes inline in a control message. Both are channels Rail opens (odd numbers), the bytes on stream 0 in frames of at most 64 KiB, with the usual window, offsets and `ack`s.

- `put`: `{"t":"put","ch","path","mode","size","sha256"}`, the bytes, then `eof` on stream 0. `path` must be absolute; `mode` is a number or an octal string, 0644 when 0 or left out; `size` is required; `sha256` is lowercase or uppercase hex. The runner registers the channel as it reads `put`, so the frames straight behind it are queued. It writes to a temp file beside `path` (`.<name>.rail-put-*`, making missing folders 0755), acking as it writes (at least every quarter window and whenever its queue empties). On `eof` it checks the size and SHA-256, sets the mode, fsyncs, renames the file into place and fsyncs the folder, then sends `close`. Any failure (a gap in offsets, more bytes than `size`, fewer, a hash that doesn't match, a write error) is `close` with `error`, and the temp file goes; the file at `path` is untouched. Rail's own `close` part way abandons the put the same way, saying nothing back. A bad `put` (relative path, no `size`, a `sha256` that isn't one) is refused with `close` at once.
- `get`: `{"t":"get","ch","path"}`. A file that isn't there is `close` with `"error": "missing", "code": 404`; a folder, a relative path or a read error is `close` with the error. Otherwise the runner sends the file, then `{"t":"eof","ch","stream":0,"size","sha256"}`, the size and SHA-256 of the bytes it sent (a file still growing arrives as it was when read, and checks out), and waits for Rail's `close`.
- `exec` takes no files: Rail puts them first. Its `stdin_path`, when given, is opened as the command's stdin (relative to `cwd` if not absolute); otherwise stdin is `/dev/null`. An exec that comes while puts are still open on its connection starts once each of them is done, so Rail need not wait for their `close` before sending it. One whose `stdin_path` can't be opened exits 127 like any command that can't start.

**Mac channels**

- `rail-runner ssh-proxy` (as `ProxyCommand rail-runner ssh-proxy`; any arguments, such as `%h %p`, are ignored, since a sandbox reaches one Mac) connects to `runner.sock` and asks for a `mac` channel. The daemon opens it with `{"t":"open","ch":<even>,"kind":"mac"}` and bridges it as a git channel: ssh-proxy's stdin to stream 0, stream 0 to its stdout, acks and offsets as usual, ssh-proxy's stdin ending becomes `eof`.
- From the daemon to ssh-proxy the bytes are framed (a type byte, a big-endian u32 length, the bytes): `d` data, `x` a clean end (Rail's `eof`, or a `close` with no error), `e` an error. ssh-proxy exits 0 on `x`; on `e`, which is Rail's `close` with its `error` (for example no Mac grant for this sandbox), the runner not being connected to Rail, or the connection to Rail dropping, it prints the error to stderr and exits 1, as it does if the daemon goes away without either.

**Devtools channels**

- Rail opens one with `port`; the runner registers the channel before dialing `127.0.0.1:<port>`, so bytes Rail sends straight after `open` wait in its queue. A dial that fails gets `close` with the error.
- Bytes go both ways as on a git channel, acks and offsets included; the browser closing its side becomes `eof`, and Rail's `close` closes the connection.

**Commands and the runner's git**

- A command's environment is the daemon's own minus `RAIL_SANDBOX_TOKEN`, `RAIL_SANDBOX_URL`, `RAIL_RUNNER_HTTP` and `RAIL_ACCESS_CLIENT_*`, plus `RAIL_RUNNER_STATE` (the shims need it), then the exec's `env`, and finally `$RAIL_RUNNER_STATE/bin` put first on `PATH`. The runner's own git gets the same, plus `GIT_TERMINAL_PROMPT=0`.
- `argv[0]` is looked up on the command's own `PATH`.
- `oom` compares `oom_kill` with the value before the start, which is kept in `spec.json` so it survives a daemon restart.
- A process the daemon finds in `procs/` with no `exit.json` is polled by pid every 250 ms; when it's gone, or already gone at start, it gets `exit.json` with code -1 and signal `null`. A folder with no `spec.json` never started, and is removed, so Rail's next `exec` runs it.
- **PID 1.** As a pod container's entrypoint the runner is PID 1 and inherits orphaned processes. It can't reap them with `wait4(-1)` without stealing its commands' exit statuses, so PID 1 runs as a small init: it starts the daemon as its child (`RAIL_RUNNER_CHILD=1`), forwards signals to it, reaps everything, and restarts the daemon if it dies after running at least 10 s.

**Calls**

- `checkout` clones only when `path` has no `.git`. It uses `git init`, `remote add origin rail::task`, the `+refs/remotes/origin/*:refs/remotes/origin/*` refspec, `ls-remote`, then one `fetch`, rather than `git clone`. That works in a mount point that isn't empty and never fetches with git's default refspec. The branch comes from `refs/heads/<branch>` in Rail's repo, or failing that from `refs/remotes/origin/<branch>`. Otherwise the call fails.
- **Seed checkout.** When `RAIL_SEED_CHECKOUT` names an absolute folder holding a git checkout (the project image bakes one of `main`, with built dependencies, at `/workspace`), a fresh clone does what `git clone --reference-if-able <seed> --dissociate` would, inside the same init-and-fetch: after `git init` it writes the seed's objects folder to `.git/objects/info/alternates`, so the fetch counts the seed's refs as haves and only objects the seed lacks come over the socket; once the branch is checked out (and the wip restored) it runs `git repack -a -d` and removes `alternates`, so the checkout no longer needs the seed. If the clone fails part way, `alternates` stays, so what it fetched still finds the objects it builds on. Then each path `git ls-files --others --ignored --exclude-standard --directory` lists in the seed (`deps/`, `_build/`, `node_modules/`, `assets/node_modules/`, an ignored file) that the new checkout lacks is copied with `cp -a` to `<path>.rail-seed` and renamed into place; one whose folder the branch doesn't have is skipped, and one that fails to copy is logged and left out. Git runs in the seed with `-c safe.directory=<seed>`, in case the image's checkout belongs to another user. No `RAIL_SEED_CHECKOUT`, or one that isn't a git checkout (logged), clones as before. The same applies to a following sandbox's first clone.
- `refs/rail/wip` is restored (`git checkout <wip> -- .`, `git reset -q`) only on that first checkout, and only when its parent is the branch's head: a snapshot from an earlier head would undo the commits since. When `.git` already exists, `checkout` restores no snapshot and writes no `files`, so neither overwrites what is on the disk.
- When `.git` already exists and `head` names a commit the checkout's `HEAD` is an ancestor of, as when Rail fast-forwards a task's branch to the default branch before a Plan turn, `checkout` moves up to it: it fetches `rail::task`, snapshots the working tree as `sync` does, merges that onto `head` with `git merge-tree --write-tree --merge-base=<HEAD>`, then `git read-tree -u --reset <merged>`, `git update-ref HEAD <head> <old>` and `git reset -q`, so the work is uncommitted on the new head. A checkout ahead of `head` is left alone; one that has diverged from it, or whose work conflicts, is left alone and says so in `kept`. A following sandbox never advances, since its commands reset it anyway.
- `checkout` sets `config` keys in sorted order. A string is set as is, a `null` is skipped, and any other JSON value is set as its JSON text. Its `files` (`{path, data, mode}`, `data` base64, the only files still inline) are relative to `path`, written with `mode` (default 0644, a number or an octal string) and any missing folders (0755).
- `sync` always makes the wip snapshot, even with nothing uncommitted (its tree is then `HEAD`'s). Its temporary index is `.git/rail-wip-index`. Each snapshot first removes that index and its `.lock`: snapshots never overlap, since `checkout` and `sync` take turns, so either one is left by a git killed mid-snapshot, as when a sandbox's pod is deleted, and would otherwise fail every later snapshot. If the checkout has no `user.email`, the snapshot commit is made as `Rail <rail@localhost>`. It pushes with `--no-verify`, so the project's pre-push hooks don't run, in one `git push --force origin HEAD:refs/heads/<branch> refs/ci-receipts/*:refs/ci-receipts/* <wip>:refs/rail/wip`.
