# A Mac sandbox host (RAIL-230)

A Mac runs Rail's iOS and Android sandboxes directly, with no VM: each sandbox is a macOS user of its own, made for it and deleted with its home when it ends. `rail-host` (`host/`), a root launchd daemon, does that for Rail over its control socket (docs/sandbox-hosts.md). This is how to set a Mac up for it, keep it running, and update Xcode on it. The Mac in use is `DishBooks-Mac-Mini.local`, an M6 with 16 GB, with admin user `dishbooks`.

## What a sandbox gets

- **A user per sandbox.** Standard, never an admin, hidden from the login window, UID 700 to 799, its home (`/Users/rail<uid>`) readable by it alone. Its simulators, keychain and Android AVD all live in that home. `rail-host` keeps one user made ahead, so a task doesn't wait for one to be made. Users are made with `dscl`, not `sysadminctl`, whose `-UID` macOS 27 ignores.
- **Its runner, as that user, in its own launchd domain** (`launchctl asuser <uid> sudo -u <user> -H ...`), as a user who logged in would run it. `rail-host` fetches the runner from Rail (`/sandbox/socket/host/runner`, Rail's own darwin build), so it always speaks Rail's protocol.
- **Its socket through `rail-host`.** The runner's `RAIL_SANDBOX_UNIX_SOCKET` is a unix socket only its user can open. `rail-host` carries each WebSocket on it to Rail's sandbox socket, adding the host's token and its Cloudflare Access headers. No sandbox user can read either: they are in `rail-host`'s config, which is root's alone.
- **The containers its project asks for** in `.rail/sandbox.yml` (docs/org-setup.md), such as its Postgres, in the Mac's Docker (colima). `rail-host` starts them before the runner, each `ports` entry published on the Mac's `127.0.0.1`, and waits for each one's `ready` check and ports. They stop with the sandbox, and their volumes go when it ends. That works because the Mac runs one sandbox at a time: a container left by one whose runner isn't running is removed before the next starts, so it can't hold a port. Only root and the admin reach colima's socket; sandbox users can't.
- **The project's cache**, cloned into its home and its checkout as APFS clones, which take no disk until they change.
- **The internet, and nothing local.** A pf anchor (`com.apple/rail`) refuses TCP and UDP from sandbox UIDs to private, link-local, carrier-grade NAT and multicast addresses, IPv4 and IPv6. Names still resolve, through `mDNSResponder`. `rail-host` loads the anchor itself at every start and makes no user until it is loaded.
- **One at a time.** The Mac reports one slot, so Rail runs one sandbox there and queues any other until it's free. A sandbox that is stopped keeps its user and home until Rail ends it.

When a sandbox ends, `rail-host` stops the user's processes, takes its launchd domain down, deletes the user and its home, removes its checkout and scratch folders, and clears what it left in `/private/tmp` and `/private/var/folders`.

## 1. macOS settings

As `dishbooks`, once:

```bash
sudo pmset -a sleep 0 disksleep 0 displaysleep 0 autorestart 1 womp 1
```

```bash
sudo systemsetup -setremotelogin on
```

- `autorestart 1` restarts the Mac after a power failure. Check with `pmset -g`.
- **FileVault stays off**, so the Mac boots after a power cut with nobody to unlock it. `fdesetup status` says `FileVault is Off.`
- **Remote Login only for `dishbooks`.** In System Settings › General › Sharing › Remote Login, allow access for "Only these users" and add `dishbooks`. Sandbox users have passwords nobody knows, and this keeps them off SSH even so.
- Auto-login is not needed: no sandbox needs a logged-in user.

## 2. Toolchains

**Homebrew**, from brew.sh, as `dishbooks`.

**Xcode.** Install it from the App Store or developer.apple.com, signing in with the Apple ID (that part is yours), then:

```bash
sudo xcodebuild -license accept
```

```bash
xcodebuild -runFirstLaunch && xcodebuild -downloadPlatform iOS
```

**Everything sandbox users share** lives under `/opt/rail`, owned by `dishbooks`, so sandbox users read it and can't change it: mise with DishBooks' Erlang, Elixir and Node in `/opt/rail/mise`, Claude Code pinned in `/opt/rail/bin`, and the Android SDK, emulator and an arm64 system image in `/opt/rail/android`. colima and the `docker` CLI, Chrome, ffmpeg, a JDK and `cloudflared` come from Homebrew, and Maestro, which QA and the demo drive the apps with, goes in `/opt/rail/maestro`, linked as `/opt/rail/bin/maestro` (`MAESTRO` pins a release). `host/mac/setup-toolchain.sh` installs all of it, makes colima's VM (2 CPUs, 3 GB, 60 GB of disk; `COLIMA_CPUS`, `COLIMA_MEMORY` and `COLIMA_DISK` change them) and checks a container's port answers on the Mac, and checks the emulator boots; it needs no sudo. Homebrew reads stdin, so copy it over and run it from the file:

```bash
sudo install -d -o dishbooks -m 755 /opt/rail
```

```bash
scp host/mac/setup-toolchain.sh dishbooks@DishBooks-Mac-Mini.local: && ssh dishbooks@DishBooks-Mac-Mini.local 'bash setup-toolchain.sh < /dev/null'
```

**Prove a fresh user can boot both.** `host/mac/user-test.sh` makes a user that has never logged in, boots the iOS simulator and the Android emulator as it in its own launchd domain, and deletes it. On the Mac mini the simulator booted in 22 s and the emulator in about 25 s.

```bash
sudo bash user-test.sh
```

## 3. The host and its Access token

`rail-host` reaches Rail only through Cloudflare Access, as `wss://rail.dishbooks.com/sandbox/socket/...`. The Access application, its service-auth policy, the Mac's service token and the IP allowlist are Terraform in the DishBooks repo, in `.devops/terraform/shared/rail.tf`, next to Rail's tunnel. Take the client ID and secret from there; nothing about them is set up by hand, and this doc doesn't repeat them. The policy wants both the token and the Mac's public IP, so the token is no use anywhere else.

On Rail, Settings › Hosts › Add host: a Mac, connecting through Access, with the service token's **client ID**, offering iOS and Android. Leave web unticked for now: Rail places a web sandbox on any host offering web once its own is full, and a Mac sandbox has no browser for web QA yet. Rail shows the host's control token once; copy it.

Both go into `/etc/rail-host/config.json`, which `host/mac/install.sh` makes root's and mode 600 (`rail-host` refuses to start with anything looser). Its fields are in `host/config.go`; `host/mac/config.example.json` has what the Mac mini uses:

| Field | |
|---|---|
| `url` | `wss://rail.dishbooks.com/sandbox/socket` |
| `host_token` | the control token from Settings › Hosts |
| `access_client_id`, `access_client_secret` | the service token, from Terraform |
| `slots` | 1 |
| `docker`, `docker_host` | the `docker` CLI and colima's socket, for the containers projects ask for; without them a project that asks for any can't start a sandbox here |
| `developer_dir` | the Xcode sandboxes use; see "Updating Xcode" |
| `env` | `PATH`, `MISE_DATA_DIR`, `ANDROID_HOME`, `JAVA_HOME` for every sandbox command |

Others have defaults: `state_dir` `/var/rail-host`, `path_roots` `/srv/rail`, `uid_min`/`uid_max` 700/799, `cache_timeout_minutes` 60, and the cache paths. `rail-host -check` prints what it read, without the tokens. Never paste the secret anywhere but that file.

## 4. Installing rail-host

Build it on any machine with the repo, and copy it and `host/mac/` over:

```bash
mise exec -- make -C host build
```

```bash
scp -r host/dist/darwin-arm64/rail-host host/mac dishbooks@DishBooks-Mac-Mini.local:rail-host-install/
```

On the Mac:

```bash
cd ~/rail-host-install && sudo bash mac/install.sh ./rail-host
```

The first run writes the example config and stops; fill it in (`sudo nano /etc/rail-host/config.json`) and run it again. It:

- makes `/srv` (a `synthetic.conf` link to `/System/Volumes/Data/srv`, since the root volume is read-only; if `apfs.util -t` can't stitch it in, restart the Mac and run it again) and `/srv/rail`, root's. Rail's checkouts and scratch folders keep the paths they have on Rail's host, and `rail-host` makes each sandbox's under it, owned by that sandbox's user;
- installs the binary as `/usr/local/libexec/rail-host`, root's;
- installs `com.dishbooks.rail-colima` in `/Library/LaunchDaemons`, which runs colima as the admin who ran `install.sh`, at boot, with nobody logged in;
- installs `com.dishbooks.rail-host` in `/Library/LaunchDaemons` and starts it. It runs as root, at boot, and launchd restarts it if it stops.

Check it:

```bash
sudo tail -f /var/log/rail-host.log
```

```bash
sudo pfctl -a com.apple/rail -s rules
```

The log says `pf anchor com.apple/rail loaded`, `made sandbox user rail700` (the ready user) and `connected to Rail`, and the host shows as connected on Settings › Hosts. `docker --host unix://$HOME/.colima/default/docker.sock info`, as the admin, shows colima's Docker answering.

**Private images.** `rail-host` runs `docker` as root, which pulls a public image the first time a sandbox asks for it. For a private one, log root in to its registry once: `sudo docker --host unix:///Users/dishbooks/.colima/default/docker.sock login ghcr.io`, which keeps the credential in root's `~/.docker`, out of sandbox users' reach. Running `install.sh` again with a new binary updates it; a running sandbox's runner keeps running while `rail-host` restarts, and it takes it back.

| Where | What |
|---|---|
| `/var/log/rail-host.log` | `rail-host`'s log |
| `/var/log/rail-colima.log` | colima's log |
| `/var/rail-host/state.json` | the sandboxes it holds, and the ready user |
| `/var/rail-host/logs/<sandbox>.log` | each runner's output |
| `/var/rail-host/logs/cache-<project>.log` | each project's last cache build |
| `/var/rail-host/caches/<project>/<commit>/` | each project's cache |
| `/var/rail-host/relay/<sandbox>.sock` | each runner's socket |
| `/var/rail-host/bin/rail-runner` | the runner, from Rail |

## 5. Project caches

A project names **iOS's and Android's toolchain commands** on Settings › Projects › Platforms, such as `bin/setup` (they replaced RAIL-230's Mac setup command, which the migration copied into both). Rail runs iOS's, then Android's when it differs, as one command. Each time its default branch moves, Rail tells every Mac host to build its cache at that commit (and tells a host that connects of every project's):

1. `rail-host` waits until no sandbox runs, since the Mac is the task's. A sandbox that needs the Mac while a build runs stops it, and it goes back in line.
2. It makes a user for the build, fetches the default branch at that commit from Rail (`/sandbox/socket/host/archive`, a `git archive`; Rail serves only the commit it asked for), and unpacks it into the user's `~/checkout`, as the user.
3. It starts the containers the project's `.rail/sandbox.yml` asks for, as a sandbox's, and runs the command from `~/checkout` as the user, for up to `cache_timeout_minutes`. The containers and their volumes go when the build ends.
4. It keeps, as APFS clones: from the checkout, `deps` and `_build`; from the home, `Library/Developer/Xcode/DerivedData`, `Library/Caches/CocoaPods`, `Library/Caches/org.swift.swiftpm`, `.gradle/caches`, `.gradle/wrapper`, `.hex`, `.mix` and `.npm` (`cache_checkout` and `cache_home` change the list). A path reached through a symlink, or through a folder the user doesn't own, is skipped, and from what is kept it drops anything the user doesn't own, hard links and special files: root copies it, and must copy nothing of root's for the next user.
5. It deletes the build user, and tells Rail how it went (Rail logs a failure).

Each new sandbox user of the project gets the cache cloned into its home and its checkout's folder before the runner checks the task's branch out over it, so setup only tops up what changed. Caches built in one user's home carry that user's paths, so tools that key on absolute paths (DerivedData's module cache, for one) rebuild some of it; the package caches (CocoaPods, SwiftPM, Gradle, Hex, npm) and `deps` don't care.

## 6. Updating Xcode

Install the new Xcode beside the old one, rather than over it, under its own name:

```bash
sudo xcodebuild -license accept && DEVELOPER_DIR=/Applications/Xcode-27.3.app/Contents/Developer xcodebuild -runFirstLaunch
```

```bash
DEVELOPER_DIR=/Applications/Xcode-27.3.app/Contents/Developer xcodebuild -downloadPlatform iOS
```

Then point `developer_dir` in `/etc/rail-host/config.json` at it. `rail-host` reads its config again before each sandbox starts, so the next task uses the new Xcode and a running one keeps the old; nothing restarts. Once no sandbox uses the old Xcode, delete it. `xcode-select` isn't touched, so the admin's own Xcode stays as it was.

The other toolchains update the same way: run `setup-toolchain.sh` with the new versions, then change the paths in `env` if they moved.

## Tasks on the Mac (RAIL-231)

- **Which tasks come here.** A project maps paths to platforms on Settings › Projects › Platforms, one `glob platform` to a line, such as `mobile/ios/** ios` and `mobile/android/** android`; a path no rule matches is web's. A task spans the platforms its plan's cards and its diff touch, recomputed after each engineer turn, and any a person adds on the task page. The engineer works in the sandbox of the task's hardest platform, chosen at its first turn and kept: iOS or Android puts it here.
- **More than one sandbox per task.** A task has a sandbox per host it needs: its web one on Rail's Docker host, its iOS and Android one here. The engineer's sandbox is the only one Rail syncs the branch from. The others follow the branch: each command first resets the checkout to the commit it is for (the exec's `checkout`, docs/sandbox-socket.md), keeping ignored files, and runs the platform's setup script once, marked in the sandbox's scratch folder.
- **Per-platform settings.** iOS and Android each have a setup script, a toolchain command, a CI command and timeout, CPUs and memory to reserve, and env added to every command in their sandbox (`DEVELOPER_DIR`, `JAVA_HOME`, `ANDROID_HOME`), which Rail also sends with `start`. Web's are the project's own fields.
- **CI, QA and demos.** CI runs each platform's command in its own sandbox at once, and passes only when every platform passes; a fix re-runs only the platforms that failed or whose paths it touched. QA and the demo are one run per platform. The engineer has `run_platform_check(platform, command)` for a platform its sandbox can't build.
- **Devices.** Each sandbox user has a simulator and an emulator of its own, made the first time it's asked for (`priv/device/ios.sh` and `android.sh`, run through the runner as that user). `device_connect` boots it, installs the app the agent built, launches it and opens the account seed's sign-in link (`simctl openurl`, `adb shell am start -a VIEW`, with `adb reverse` for the server's port). `qa_shot` and `save_screen` use `simctl io screenshot` and `adb exec-out screencap`; the demo records with `simctl io recordVideo` or `adb screenrecord`, and the take is cut into frames that go through the same encode to WebM as a browser's. Agents drive taps and flows with Maestro.

## What the end-to-end setup needs (RAIL-231)

On top of sections 1 to 4:

- Run `setup-toolchain.sh` again, or just its Maestro step, so `/opt/rail/bin/maestro` exists; `/opt/rail/bin` is already first on the example config's `PATH`.
- In Settings › Projects for DishBooks: the platform paths, and iOS's and Android's CI commands, toolchain commands and env. `DEVELOPER_DIR` can stay in `rail-host`'s config, since a platform's env only adds to it.
- The DishBooks apps must handle the seed's sign-in link as a deep link (a universal link or an intent filter for its host), since that is how a device is signed in.
- On Settings › Hosts the Mac offers iOS and Android only: a Mac sandbox still has no browser for web QA, so a task's web QA and web CI stay on Rail's host.
- Not checked on the Mac yet, only against fakes: the device scripts end to end (the simulator's "Recording started" line, `apkanalyzer`, `sips`), Maestro's own needs on a never-logged-in user, and an app's deep link.
