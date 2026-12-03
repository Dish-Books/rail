# rail-host

The root daemon on the Mac that lends Rail's tasks its iOS Simulator and Android emulator. Every task's checkout and agent live in a Kubernetes pod; when an agent, or a CI script in the pod, needs a simulator, Rail gives it short-lived SSH access to a macOS user of the task's own on the Mac, and it runs `ssh mac ...`, `rsync` and `ssh -R` (so the simulator reaches the app in the pod) from there. Nothing of Rail's runs on the Mac but `rail-host`.

`rail-host` holds the control socket to Rail ([`docs/sandbox-hosts.md`](../docs/sandbox-hosts.md)) and, when Rail asks, makes the task's user and home, ends its processes when a grant ends, and deletes it when the task ends. It carries each SSH connection Rail tunnels for a task to sshd on `127.0.0.1:22`, keeps Rail's SSH certificate authority where sshd trusts it, and builds each project's cache. Setting a Mac up for it is [`docs/mac-host.md`](../docs/mac-host.md).

## How a task reaches the Mac

```
agent in the pod ── ssh ──> runner socket ──> Rail ── control socket, tcp channel ──> rail-host ──> sshd on 127.0.0.1:22
```

- **The user.** `create` makes the task's macOS user (`rail700` and up: standard, hidden, its home its own) in the `rail-sandbox` group, clones the project's cache into its home, and writes `/etc/rail-host/principals/<user>` holding the user's name. It writes the user's `~/.zshenv`, as the user, with the config's `env` and `DEVELOPER_DIR` and a line that reads `~/.rail-env`, where Rail puts the platform's env, so an SSH session gets what a command of the user's always did. `stop` kills the user's processes and ends its tcp channels, keeping the user and home, when a grant ends. `delete` removes the user, its home, its folders and its principals file.
- **Who may log in.** Rail is the SSH certificate authority, and signs a fresh key for the task's user per grant. `rail-host` fetches Rail's CA (`GET /sandbox/socket/host/ssh-ca`) at start and on each reconnect, and writes it to `/etc/rail-host/ssh_ca.pub`, root's and mode 644, when it changed. sshd (`mac/sshd-rail-host.conf`, installed as `/etc/ssh/sshd_config.d/010-rail-host.conf`) trusts that CA, lets a certificate in only as a user whose principals file names it, and lets `rail-sandbox` users in only from loopback, only with a certificate: no password, no keys of their own, no agent forwarding; TCP forwarding is allowed. `hello` carries sshd's ed25519 host key, so Rail can pin it.
- **The connection.** Rail opens a `tcp` channel on the control socket for each SSH connection, and `rail-host` dials `127.0.0.1:22` for it. Bytes go both ways as binary frames, with the runner protocol's flow control. All channels close when the control socket drops.
- **The network.** A pf anchor (`com.apple/rail`) keeps sandbox users' TCP and UDP off private, link-local and multicast addresses; loopback and the internet stay open.
- **One at a time.** The Mac reports one slot. No cache build runs while a sandbox is active, from its `create` or a tcp channel for it until its `stop`; a build that runs gives way.

macOS starts sshd from launchd, which listens on port 22 on every interface itself, so `ListenAddress` can't keep sshd to loopback: the drop-in's `Match` blocks refuse `rail-sandbox` users from anywhere else instead, and the admin's Remote Login works as before. `mac/install.sh` makes the group, adds it to Remote Login's "only these users" list when there is one, installs the drop-in and checks it with `sshd -t`.

## The control socket's tcp channel

Rail to `rail-host`, text:

```json
{"t":"open","ch":7,"kind":"tcp","sandbox":"sbx_..."}
```

`rail-host` dials `127.0.0.1:22`. On failure, or for a `kind` other than `tcp`, a sandbox it doesn't hold, or a channel number in use, it answers `{"t":"close","ch":7,"error":"..."}`. Frames Rail sends straight after `open` wait for the connection.

Then, both ways, on stream 0:

- binary frames, `channel: u32 | stream: u8 | offset: u64 | payload`, big-endian, payload at most 64 KiB, `offset` counted from the stream's start;
- `{"t":"ack","ch":7,"stream":0,"offset":o}`: everything before `o` is written on. A sender stays within 1 MiB past the receiver's last ack, and the receiver acks at least every quarter of that (`rail-host` acks once that much is written to sshd);
- `{"t":"eof","ch":7,"stream":0}`: no more bytes that way. `rail-host` half-closes its connection on Rail's, and sends its own when sshd's side ends;
- `{"t":"close","ch":7}` either way ends the channel and closes the connection; `rail-host` sends one with no `error` once both sides have sent eof, and with `error` when something failed (`stop` and `delete` send `"the sandbox stopped"` and `"the sandbox was deleted"`).

`rail-host` drops a frame for a channel it doesn't have, and what of a frame it got already; it ends a channel, with a `close` saying why, on a gap, a stream other than 0, a payload over 64 KiB, bytes after eof or past the window. It never sends a text frame over 1 MiB: a reply that would be goes as `{"t":"reply","id":...,"ok":false,"error":"the reply was over 1 MiB"}`.

## Build and test

Go comes from the repo's `mise.toml` (`mise exec -- make ...` if `go` isn't on your PATH).

```sh
make build   # dist/darwin-arm64/rail-host
make test    # gofmt -l, go vet, go test -race, coverage held at 100% but main()
```

Everything that touches macOS goes through `System` (`system.go`): its users (`dscl`, `dseditgroup`, `createhomedir`), pf, `launchctl asuser`, `pkill`. The tests stand a fake Mac in for it (`fake_test.go`), a fake Rail (`rail_test.go`: the control socket, the archive and the SSH CA) and a TCP echo server for sshd (`tcp_test.go`), and use real files for state, principals, the CA and caches, under paths the tests set (`principalsDir`, `caPath`, `sshHostKeyPath`, `sshAddr`). They run as any user, on macOS or Linux.

## Files

| | |
|---|---|
| `control.go` | the control socket: hello, welcome, calls, replies, pings, reconnecting |
| `tcp.go` | the control socket's tcp channels to sshd |
| `sshca.go` | fetching Rail's SSH CA for sshd |
| `host.go` | sandboxes: `create`, `stop`, `delete`, principals files, the ready user, state across restarts |
| `users.go` | macOS users: make, delete, stop their processes, run as them |
| `pf.go` | the anchor that keeps sandbox users off the local network |
| `cache.go` | project caches: building on the default branch, keeping, cloning in |
| `mac/` | the launchd daemon, its installer, sshd's drop-in, an example config, the toolchain installer and the user-per-task proof |

| On the Mac | |
|---|---|
| `/etc/rail-host/config.json` | the config, root's alone |
| `/etc/rail-host/ssh_ca.pub` | Rail's SSH CA, sshd's `TrustedUserCAKeys` |
| `/etc/rail-host/principals/<user>` | the principal a certificate for that user must carry, sshd's `AuthorizedPrincipalsFile` |
| `/etc/ssh/sshd_config.d/010-rail-host.conf` | sshd's rules for sandbox users |
| `/var/rail-host/state.json` | the sandboxes it holds, and the ready user |
| `/var/rail-host/caches/<project>/<commit>/` | each project's cache |
| `/var/rail-host/logs/cache-<project>.log` | each project's last cache build |

A Mac that ran the old `rail-host` may still have `/var/rail-host/relay` and `/var/rail-host/bin`; nothing uses them now, and they can go.
