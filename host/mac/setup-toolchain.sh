#!/bin/bash
# Installs what every sandbox user on a Mac host shares, as the Mac's admin,
# without sudo. docs/mac-host.md.
#
# /opt/rail must exist and be the admin's (sudo install -d -o "$USER" -m 755 /opt/rail);
# sandbox users read it and can't write to it. Homebrew and Xcode come first.
#
# Homebrew reads stdin, so run it from a file, never piped into ssh:
#   scp setup-toolchain.sh mac: && ssh mac 'bash setup-toolchain.sh < /dev/null'
#
# The versions are DishBooks': set ERLANG, ELIXIR, NODE, CLAUDE, ANDROID_API or MAESTRO to change one.
# COLIMA_CPUS, COLIMA_MEMORY and COLIMA_DISK (GB) size the VM sandbox containers run in.
set -u
ERLANG=${ERLANG:-29.1.2}
ELIXIR=${ELIXIR:-1.20.5-otp-29}
NODE=${NODE:-26.13.1}
CLAUDE=${CLAUDE:-2.1.330}
ANDROID_API=${ANDROID_API:-36}
COLIMA_CPUS=${COLIMA_CPUS:-2}
COLIMA_MEMORY=${COLIMA_MEMORY:-3}
COLIMA_DISK=${COLIMA_DISK:-60}

export PATH=/opt/homebrew/bin:/opt/homebrew/sbin:$PATH HOMEBREW_NO_AUTO_UPDATE=1 NONINTERACTIVE=1
FAILED=0
step() { echo; echo "===== $* ($(date +%H:%M:%S))"; }
check() { if [ "$1" -ne 0 ]; then echo "FAILED: $2 (exit $1)"; FAILED=1; fi; }

step prerequisites
command -v brew >/dev/null || { echo "no Homebrew: install it first"; exit 1; }
[ -w /opt/rail ] || { echo "/opt/rail is missing or not yours: sudo install -d -o \"$USER\" -m 755 /opt/rail"; exit 1; }
xcode-select -p
xcodebuild -version 2>&1 | head -2
xcrun simctl list runtimes 2>&1 | grep -i ios | head -3

step brew formulae
brew install openjdk@21 mise cloudflared ffmpeg colima docker autoconf openssl@3 >/tmp/rail-brew.log 2>&1
check $? "brew formulae, see /tmp/rail-brew.log"

step brew casks
brew install --cask android-commandlinetools google-chrome >/tmp/rail-cask.log 2>&1
check $? "brew casks, see /tmp/rail-cask.log"

step "mise toolchains into /opt/rail/mise"
mkdir -p /opt/rail/bin /opt/rail/mise
export MISE_DATA_DIR=/opt/rail/mise MISE_YES=1
export KERL_CONFIGURE_OPTIONS="--without-javac --without-wx --without-odbc --with-ssl=$(brew --prefix openssl@3)"
mise install "erlang@$ERLANG" "elixir@$ELIXIR" "node@$NODE" 2>&1 | tail -4
check "${PIPESTATUS[0]}" "mise install"

step "Claude Code $CLAUDE into /opt/rail/bin"
curl -fsSL https://claude.ai/install.sh | bash -s -- "$CLAUDE" >/tmp/rail-claude.log 2>&1
check $? "Claude Code, see /tmp/rail-claude.log"
cp -L "$HOME/.local/bin/claude" /opt/rail/bin/claude && /opt/rail/bin/claude --version

step "Android SDK into /opt/rail/android"
export JAVA_HOME=/opt/homebrew/opt/openjdk@21 ANDROID_HOME=/opt/rail/android
mkdir -p "$ANDROID_HOME"
SDK="sdkmanager --sdk_root=$ANDROID_HOME"
yes | $SDK --licenses >/dev/null 2>&1
IMG="system-images;android-$ANDROID_API;google_apis;arm64-v8a"
$SDK "cmdline-tools;latest" "platform-tools" "emulator" "platforms;android-$ANDROID_API" "$IMG" >/tmp/rail-sdk.log 2>&1
check $? "the Android SDK, see /tmp/rail-sdk.log"

step "Maestro into /opt/rail/maestro"
# QA and the demo drive the simulator and the emulator with it (RAIL-231). MAESTRO pins a release, such as 2.0.10.
if [ -n "${MAESTRO:-}" ]; then RELEASE=download/cli-$MAESTRO; else RELEASE=latest/download; fi
URL=https://github.com/mobile-dev-inc/maestro/releases/$RELEASE/maestro.zip
rm -rf /opt/rail/maestro /tmp/rail-maestro.zip
curl -fsSL -o /tmp/rail-maestro.zip "$URL" && unzip -q /tmp/rail-maestro.zip -d /opt/rail
check $? "Maestro from $URL"
ln -sf /opt/rail/maestro/bin/maestro /opt/rail/bin/maestro && JAVA_HOME=/opt/homebrew/opt/openjdk@21 /opt/rail/bin/maestro --version

step "the emulator boots"
export PATH=$ANDROID_HOME/cmdline-tools/latest/bin:$ANDROID_HOME/emulator:$ANDROID_HOME/platform-tools:$PATH
echo no | avdmanager create avd -n rail-check -k "$IMG" -d pixel_7 --force >/tmp/rail-avd.log 2>&1
check $? "avdmanager, see /tmp/rail-avd.log"
emulator -avd rail-check -no-window -no-audio -no-snapshot -no-boot-anim -gpu swiftshader_indirect >/tmp/rail-emu.log 2>&1 &
BOOTED=no
for i in $(seq 1 60); do
  if [ "$(adb shell getprop sys.boot_completed 2>/dev/null | tr -d '\r')" = 1 ]; then
    echo "booted after about $((i * 5))s, Android $(adb shell getprop ro.build.version.release | tr -d '\r')"
    BOOTED=yes
    break
  fi
  sleep 5
done
[ $BOOTED = yes ] || { echo "FAILED: did not boot in 5 minutes"; tail -6 /tmp/rail-emu.log; FAILED=1; }
adb emu kill >/dev/null 2>&1
sleep 3
pkill -f "emulator -avd rail-check" 2>/dev/null
adb kill-server 2>/dev/null
avdmanager delete avd -n rail-check >/dev/null 2>&1

step "colima, the Docker sandbox containers run in"
# Made once here, so its size is saved in ~/.colima; the rail-colima daemon (install.sh) runs it from then on.
if ! colima list 2>/dev/null | grep -q '^default'; then
  colima start --vm-type vz --runtime docker --cpu "$COLIMA_CPUS" --memory "$COLIMA_MEMORY" --disk "$COLIMA_DISK" >/tmp/rail-colima.log 2>&1
  check $? "colima start, see /tmp/rail-colima.log"
  docker run --rm -p 127.0.0.1:55432:5432 -e POSTGRES_PASSWORD=x -d --name rail-check pgvector/pgvector:pg17-trixie >/dev/null
  check $? "a container in colima"
  for i in $(seq 1 30); do nc -z 127.0.0.1 55432 && break; sleep 1; done
  nc -z 127.0.0.1 55432
  check $? "a container's published port on the Mac's loopback"
  docker rm -f rail-check >/dev/null
  colima stop >/dev/null 2>&1
fi
ls -l "$HOME/.colima/default/docker.sock" 2>/dev/null

step what is there
for t in mise cloudflared ffmpeg colima docker sdkmanager /opt/rail/bin/maestro; do printf "%s: " "$t"; command -v "$t" || echo missing; done
ls -d "/Applications/Google Chrome.app"
MISE_DATA_DIR=/opt/rail/mise mise ls 2>&1 | head -5
du -sh /opt/rail/* 2>/dev/null
df -h / | tail -1
[ $FAILED = 0 ] && echo "done" || { echo "something failed: see above"; exit 1; }
