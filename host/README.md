# rail-host

The root daemon on a Mac sandbox host. It holds `rail-host`'s control socket to Rail ([`docs/sandbox-hosts.md`](../docs/sandbox-hosts.md)) and, when Rail asks, makes a macOS user for a sandbox, starts `rail-runner` as that user, relays the runner's socket to Rail with the Cloudflare Access headers only it can read, and deletes the user when the sandbox ends. It also builds each project's cache. Setting a Mac up for it is [`docs/mac-host.md`](../docs/mac-host.md).

## Build and test

Go comes from the repo's `mise.toml` (`mise exec -- make ...` if `go` isn't on your PATH).

```sh
make build   # dist/darwin-arm64/rail-host
make test    # gofmt -l, go vet, go test -race, coverage held at 100% but main()
```

Everything that touches macOS goes through `System` (`system.go`): its users (`dscl`, `createhomedir`), pf, `launchctl asuser`, `pkill`. The tests stand a fake Mac in for it (`fake_test.go`) and a fake Rail (`rail_test.go`: the control socket, the sandbox socket the relay reaches, the archive and the runner), and use real files for state, relays and caches. They run as any user, on macOS or Linux.

## Files

| | |
|---|---|
| `control.go` | the control socket: hello, welcome, calls, replies, pings, reconnecting |
| `host.go` | sandboxes: `create`, `start`, `stop`, `delete`, the ready user, state across restarts |
| `users.go` | macOS users: make, delete, stop their processes, run as them |
| `relay.go` | each sandbox's `RAIL_SANDBOX_UNIX_SOCKET` |
| `pf.go` | the anchor that keeps sandbox users off the local network |
| `cache.go` | project caches: building on the default branch, keeping, cloning in |
| `runnerbin.go` | fetching Rail's darwin runner |
| `containers.go` | the containers a project's `.rail/sandbox.yml` asks for, in the Mac's Docker |
| `mac/` | the launchd daemon, its installer, an example config, the toolchain installer and the user-per-task proof |
