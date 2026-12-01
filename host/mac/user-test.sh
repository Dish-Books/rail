#!/bin/bash
# Can a macOS user who has never logged in boot an iOS simulator and the
# Android emulator, started in its own launchd domain the way rail-host starts
# a runner? It makes a throwaway non-admin user the way rail-host does (dscl, on
# a UID in its range), tries both, and deletes it.
# docs/mac-host.md.
#
#   sudo bash user-test.sh
set -u
[ "$(id -u)" = 0 ] || { echo "run it with sudo" >&2; exit 1; }

U=railtest
UID_=${TEST_UID:-799}
ANDROID_HOME=${ANDROID_HOME:-/opt/rail/android}
JAVA_HOME=${JAVA_HOME:-/opt/homebrew/opt/openjdk@21}
SIM=no
EMU=no

cleanup() {
  echo "== cleanup"
  pkill -u "$U" 2>/dev/null
  sleep 2
  pkill -9 -u "$U" 2>/dev/null
  dscl . -delete "/Users/$U"
  rm -rf "/Users/$U"
  if dscl . -read "/Users/$U" >/dev/null 2>&1; then echo "WARNING: $U is still there"; else echo "$U deleted"; fi
}
trap cleanup EXIT

echo "== make $U, not an admin, with UID $UID_"
dscl . -list /Users UniqueID | awk -v u="$UID_" -v n="$U" '$2 == u && $1 != n { exit 1 }' || { echo "UID $UID_ is taken"; exit 1; }
dscl . -delete "/Users/$U" 2>/dev/null
R=/Users/$U
dscl . -create "$R"
dscl . -create "$R" UniqueID "$UID_"
dscl . -create "$R" PrimaryGroupID 20
dscl . -create "$R" UserShell /bin/zsh
dscl . -create "$R" RealName "Rail test"
dscl . -create "$R" NFSHomeDirectory "/Users/$U"
dscl . -create "$R" IsHidden 1
dscl . -passwd "$R" "$(openssl rand -hex 24)"
createhomedir -c -u "$U" >/dev/null 2>&1
chmod 700 "/Users/$U"
dscl . -read "$R" UniqueID

as_user() {
  launchctl asuser "$UID_" sudo -u "$U" -H env HOME="/Users/$U" \
    PATH="/opt/homebrew/bin:/usr/bin:/bin:/usr/sbin:/sbin" "$@"
}

echo
echo "== iOS simulator as $U"
as_user bash -c '
  set -u
  # The newest general iOS runtime (not a device-specific variant such as
  # iOS-27-2-iPhone19-4), and an iPhone that runtime says it supports.
  read -r RT DT < <(xcrun simctl list runtimes -j | /usr/bin/python3 -c "
import json, sys
rs = [r for r in json.load(sys.stdin)[\"runtimes\"] if r[\"platform\"] == \"iOS\" and r[\"isAvailable\"]]
rs = [r for r in rs if r[\"identifier\"].count(\"-\") <= 3] or rs
for r in reversed(rs):
    ds = [d[\"identifier\"] for d in r.get(\"supportedDeviceTypes\", []) if d.get(\"productFamily\") == \"iPhone\"]
    if ds:
        print(r[\"identifier\"], ds[-1])
        break
")
  [ -n "${RT:-}" ] || { echo "no iOS runtime with an iPhone it supports"; exit 1; }
  echo "runtime $RT, device $DT"
  ID=$(xcrun simctl create rail-test "$DT" "$RT") || exit 1
  xcrun simctl boot "$ID" || exit 1
  START=$(date +%s)
  xcrun simctl bootstatus "$ID" -b >/dev/null && echo "booted in $(( $(date +%s) - START ))s"
  xcrun simctl io "$ID" screenshot "$HOME/sim.png" >/dev/null 2>&1 && echo "took a screenshot"
  xcrun simctl shutdown "$ID"
  xcrun simctl delete "$ID"
' && SIM=yes

echo
echo "== Android emulator as $U"
as_user env ANDROID_HOME="$ANDROID_HOME" JAVA_HOME="$JAVA_HOME" bash -c '
  set -u
  export PATH=$ANDROID_HOME/cmdline-tools/latest/bin:$ANDROID_HOME/emulator:$ANDROID_HOME/platform-tools:$PATH
  IMG=$(cd "$ANDROID_HOME" && ls -d system-images/android-*/google_apis/arm64-v8a 2>/dev/null |
    sed -E "s/^system-images\/android-([0-9]+)\/.*/\1 &/" | sort -n | tail -1 | cut -d" " -f2 | tr / ";")
  [ -n "$IMG" ] || { echo "no system image in $ANDROID_HOME"; exit 1; }
  echo "image $IMG"
  echo no | avdmanager create avd -n rail-test -k "$IMG" -d pixel_7 --force >/dev/null 2>&1 || { echo "avdmanager failed"; exit 1; }
  emulator -avd rail-test -no-window -no-audio -no-snapshot -no-boot-anim -gpu swiftshader_indirect >"$HOME/emu.log" 2>&1 &
  for i in $(seq 1 60); do
    [ "$(adb shell getprop sys.boot_completed 2>/dev/null | tr -d "\r")" = 1 ] && { echo "booted after about $((i * 5))s"; break; }
    sleep 5
  done
  [ "$(adb shell getprop sys.boot_completed 2>/dev/null | tr -d "\r")" = 1 ] || { echo "did not boot"; tail -5 "$HOME/emu.log"; exit 1; }
  adb emu kill >/dev/null 2>&1
  adb kill-server >/dev/null 2>&1
' && EMU=yes

echo
echo "== simulator $SIM, emulator $EMU"
[ $SIM = yes ] && [ $EMU = yes ]
