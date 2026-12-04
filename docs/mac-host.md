# A Mac host

The Mac mini lends its iOS simulator and Android emulator to one task at a time. Everything else about a task (its checkout, its agents, its Postgres and Chrome) stays in the task's pod in the cluster. When an agent or an iOS or Android CI command needs a device, Rail lends the Mac to that task: it makes a macOS user for the task and gives the pod a short-lived SSH certificate for that user, and the pod reaches the Mac's sshd through Rail (docs/sandbox-socket.md, "The Mac"). `rail-host` (`host/`, a root launchd daemon) does the Mac's side over its control socket (docs/sandbox-hosts.md). This is how to set a Mac up for it, keep it running, and update Xcode on it. The Mac in use is `DishBooks-Mac-Mini.local`, an M6 with 16 GB, with admin user `dishbooks`.

## What a task gets

- **A user per task.** Standard, never an admin, hidden from the login window, UID 700 to 799, in the `rail-sandbox` group, its home (`/Users/rail<uid>`) readable by it alone. Its simulators, keychain and Android AVD live in that home. `rail-host` keeps one user made ahead. Users are made with `dscl`, not `sysadminctl`, whose `-UID` macOS 27 ignores. Its `~/.zshenv` sets the config's `env` (and `DEVELOPER_DIR`), then reads `~/.rail-env`, the platform's env Rail writes when it lends the Mac.
- **SSH, from its pod only.** sshd trusts Rail's certificate authority for `rail-sandbox` users, from loopback only, with a certificate naming the user and nothing else: no password and no keys of their own. Each grant's certificate lasts until the grant expires. Rail reaches loopback through `rail-host`'s control socket, so nothing new is open on the network.
- **The project's cache**, cloned into its home and its checkout's folder as APFS clones, which take no disk until they change.
- **The internet, and nothing local.** A pf anchor (`com.apple/rail`) refuses TCP and UDP from sandbox UIDs to private, link-local, carrier-grade NAT and multicast addresses. Loopback stays open, so `ssh -R` brings the task's app server from its pod to the simulator's localhost.
- **One at a time.** Rail lends the Mac to one task until its grant is released or expires; another waits. When the grant ends, `rail-host` stops the user's processes and keeps its home for the task's next grant. When the task ends, it deletes the user, its home and its folders.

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
- **Remote Login for `dishbooks` and the `rail-sandbox` group.** In System Settings › General › Sharing › Remote Login, allow access for "Only these users" and add `dishbooks`; `install.sh` adds the group. sshd refuses a sandbox user from anywhere but loopback, and without Rail's certificate.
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

**Everything sandbox users share** lives under `/opt/rail`, owned by `dishbooks`, so sandbox users read it and can't change it: mise with DishBooks' Erlang, Elixir and Node in `/opt/rail/mise`, and the Android SDK, emulator, an arm64 system image and the platform and build-tools the apps compile against (`ANDROID_COMPILE` and `BUILD_TOOLS`) in `/opt/rail/android`. A build user can't write there, so a project whose Gradle wants a platform or build-tools the Mac lacks fails its cache build with "The SDK directory is not writable" until they are installed. rsync (macOS's own lacks the filters Rail's copy uses), ffmpeg and a JDK come from Homebrew, and Maestro, which QA and the demo drive the apps with, goes in `/opt/rail/maestro`, linked as `/opt/rail/bin/maestro` (`MAESTRO` pins a release). No agent, Postgres or Chrome runs on the Mac. `host/mac/setup-toolchain.sh` installs all of it and checks the emulator boots; it needs no sudo. Homebrew reads stdin, so copy it over and run it from the file:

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

On Rail, Settings › Hosts › Add host: a Mac, connecting through Access, with the service token's **client ID**, offering iOS and Android. Rail shows the host's control token once; copy it.

Both go into `/etc/rail-host/config.json`, which `host/mac/install.sh` makes root's and mode 600 (`rail-host` refuses to start with anything looser). Its fields are in `host/config.go`; `host/mac/config.example.json` has what the Mac mini uses:

| Field | |
|---|---|
| `url` | `wss://rail.dishbooks.com/sandbox/socket` |
| `host_token` | the control token from Settings › Hosts |
| `access_client_id`, `access_client_secret` | the service token, from Terraform |
| `slots` | 1 |
| `developer_dir` | the Xcode tasks use; see "Updating Xcode" |
| `env` | `PATH`, `MISE_DATA_DIR`, `ANDROID_HOME`, `JAVA_HOME`, written into each task user's `~/.zshenv` |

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

- makes `/srv` (a `synthetic.conf` link to `/System/Volumes/Data/srv`, since the root volume is read-only; if `apfs.util -t` can't stitch it in, restart the Mac and run it again) and `/srv/rail`, root's. A task's checkout and scratch folders keep the paths they have in its pod, so Rail's `RAIL_CACHE_ROOT`, which holds both (`tasks/` and `scratch/`), must be under `/srv/rail`, and `rail-host` makes each task's under it, owned by its user;
- makes the `rail-sandbox` group, adds it to Remote Login, and installs `mac/sshd-rail-host.conf` as `/etc/ssh/sshd_config.d/010-rail-host.conf`, checked with `sshd -t`;
- signs the binary with its own self-signed identity, `rail-host signing`, which it makes the first time in `/etc/rail-host/signing`, and installs it as `/usr/local/libexec/rail-host`, root's. A fixed identity keeps the binary's designated requirement the same from one build to the next, so the Full Disk Access below is granted once;
- installs `com.dishbooks.rail-host` in `/Library/LaunchDaemons` and starts it. It runs as root, at boot, and launchd restarts it if it stops.

**Full Disk Access, once.** macOS 27 refuses a launchd daemon, even root's, to delete a user (`dscl . -delete` answers `eDSPermissionError`) or to remove the protected folders in its home (Desktop, Documents, `Library/Containers`). Without it every task user and build user stays, and the UIDs run out. In System Settings › Privacy & Security › Full Disk Access, over Screen Sharing, add `/usr/local/libexec/rail-host` (⌘⇧G types the path) and turn it on, then restart it (`sudo launchctl kickstart -k system/com.dishbooks.rail-host`). Its log then says `deleted sandbox user rail7NN` when a task ends.

Check it:

```bash
sudo tail -f /var/log/rail-host.log
```

```bash
sudo pfctl -a com.apple/rail -s rules
```

The log says `pf anchor com.apple/rail loaded`, `made sandbox user rail700` (the ready user) and `connected to Rail`, `/etc/rail-host/ssh_ca.pub` holds Rail's CA, and the host shows as connected on Settings › Hosts. Running `install.sh` again with a new binary updates it; an SSH session open through it drops, and the agent connects again.

| Where | What |
|---|---|
| `/var/log/rail-host.log` | `rail-host`'s log |
| `/var/rail-host/state.json` | the task users it holds, and the ready user |
| `/var/rail-host/logs/cache-<project>.log` | each project's last cache build |
| `/var/rail-host/caches/<project>/<commit>/` | each project's cache |
| `/etc/rail-host/ssh_ca.pub` | Rail's SSH certificate authority, sshd's `TrustedUserCAKeys` |
| `/etc/rail-host/principals/<user>` | who each task user's certificate may name |

## 5. Project caches

A project names **iOS's and Android's toolchain commands** on Settings › Projects › Platforms, such as `bin/setup` (they replaced RAIL-230's Mac setup command, which the migration copied into both). Rail runs iOS's, then Android's when it differs, as one command. Each time its default branch moves, Rail tells every Mac host to build its cache at that commit (and tells a host that connects of every project's):

1. `rail-host` waits until no task holds the Mac. A task that needs the Mac while a build runs stops it, and it goes back in line.
2. It makes a user for the build, fetches the default branch at that commit from Rail (`/sandbox/socket/host/archive`, a `git archive`; Rail serves only the commit it asked for), and unpacks it into the user's `~/checkout`, as the user.
3. It runs the command from `~/checkout` as the user, for up to `cache_timeout_minutes`.
4. It keeps, as APFS clones: from the checkout, `deps` and `_build`; from the home, `Library/Developer/Xcode/DerivedData`, `Library/Caches/CocoaPods`, `Library/Caches/org.swift.swiftpm`, `.gradle/caches`, `.gradle/wrapper`, `.hex`, `.mix` and `.npm` (`cache_checkout` and `cache_home` change the list). A path reached through a symlink, or through a folder the user doesn't own, is skipped, and from what is kept it drops anything the user doesn't own, hard links and special files: root copies it, and must copy nothing of root's for the next user.
5. It deletes the build user, and tells Rail how it went (Rail logs a failure).

Each new task user of the project gets the cache cloned into its home and its checkout's folder. Rail's copy of the checkout from the pod leaves what git ignores, so builds only top up what changed. Caches built in one user's home carry that user's paths, so tools that key on absolute paths (DerivedData's module cache, for one) rebuild some of it; the package caches (CocoaPods, SwiftPM, Gradle, Hex, npm) and `deps` don't care.

## 6. Updating Xcode

Install the new Xcode beside the old one, rather than over it, under its own name:

```bash
sudo xcodebuild -license accept && DEVELOPER_DIR=/Applications/Xcode-27.3.app/Contents/Developer xcodebuild -runFirstLaunch
```

```bash
DEVELOPER_DIR=/Applications/Xcode-27.3.app/Contents/Developer xcodebuild -downloadPlatform iOS
```

Then point `developer_dir` in `/etc/rail-host/config.json` at it. `rail-host` writes it into each new task user's `~/.zshenv`, so the next task uses the new Xcode and one that has its user already keeps the old; nothing restarts. Once no task uses the old Xcode, delete it. `xcode-select` isn't touched, so the admin's own Xcode stays as it was.

The other toolchains update the same way: run `setup-toolchain.sh` with the new versions, then change the paths in `env` if they moved.

## iOS and Android in a task

- **Which tasks need the Mac.** A project maps paths to platforms on Settings › Projects › Platforms, one `glob platform` to a line, such as `mobile/ios/** ios`. A task spans the platforms its plan's cards and its diff touch, and any a person adds on the task page.
- **Per-platform settings.** iOS and Android each have a toolchain command (the cache build above), a CI command and timeout, and env (`DEVELOPER_DIR`, `JAVA_HOME`, `ANDROID_HOME`) for their commands on the Mac. They set no CPUs or memory: the Mac is lent to one task at a time, whole, and the pod that hands a command to it asks for its role's.
- **CI.** A platform's CI command waits for the Mac, then runs in the task's pod as: copy the checkout to the Mac with `rsync`, then run the command there over `ssh`, with the platform's env. The Mac goes back when it exits.
- **Agents.** `mac_connect` lends the Mac to the agent's task and puts its SSH files in the pod, so the agent runs `ssh -F /tmp/rail-mac/config mac ...`, `rsync` and `ssh -R`; `mac_release` gives it back, and the turn's end does too. `run_platform_check` runs a platform's CI the same way.
- **Devices.** Each task user has a simulator and an emulator of its own, made the first time it is asked for (`priv/device/ios.sh` and `android.sh`, run over SSH). `device_connect` borrows the Mac, boots the device, installs the app the agent built, launches it and opens the account seed's sign-in link, with an `ssh -R` forward for the server's port. `qa_shot`, `save_screen` and the demo's recordings are copied back to the pod's scratch folder with `scp`. Agents drive taps and flows with Maestro.

Not checked on the Mac yet, only against fakes: sshd with the drop-in on macOS 27, a certificate login through the tunnel, the device scripts end to end, Maestro on a never-logged-in user, and an app's deep link.
