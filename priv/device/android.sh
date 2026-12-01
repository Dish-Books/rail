#!/bin/bash
# Drives the sandbox user's own Android emulator for Rail's QA and demo tools (Rail.Tools.run_device/3):
#   connect | shot <file.jpg> | record-start <file.mp4> | record-stop <file.mp4>
# RAIL_DEVICE_STATE holds the emulator's log and what it recorded; RAIL_DEVICE_APP is a built .apk to install and
# launch, RAIL_DEVICE_LINK a link to open on it, such as the account seed's sign-in link, and RAIL_DEVICE_PORT the
# port of the app server on the sandbox's loopback, which the emulator reaches as its own localhost.
set -u
ANDROID_HOME=${ANDROID_HOME:-/opt/rail/android}
export PATH=$ANDROID_HOME/emulator:$ANDROID_HOME/platform-tools:$ANDROID_HOME/cmdline-tools/latest/bin:$PATH
state=$RAIL_DEVICE_STATE
mkdir -p "$state"
booted() { [ "$(adb shell getprop sys.boot_completed 2>/dev/null | tr -d '\r')" = 1 ]; }

case "$1" in
connect)
  if ! booted; then
    if ! avdmanager list avd -c 2>/dev/null | grep -qx rail; then
      # The newest arm64 Google APIs image, as docs/mac-host.md's user-test.sh proves boots.
      img=$(cd "$ANDROID_HOME" && ls -d system-images/android-*/google_apis/arm64-v8a 2>/dev/null |
        sed -E "s/^system-images\/android-([0-9]+)\/.*/\1 &/" | sort -n | tail -1 | cut -d" " -f2 | tr / ";")
      [ -n "$img" ] || { echo "No system image is installed in $ANDROID_HOME."; exit 1; }
      echo no | avdmanager create avd -n rail -k "$img" -d pixel_7 --force >/dev/null 2>&1 || { echo "avdmanager failed."; exit 1; }
    fi
    nohup emulator -avd rail -no-window -no-audio -no-snapshot -no-boot-anim -gpu swiftshader_indirect \
      >"$state/emulator.log" 2>&1 &
    for _ in $(seq 1 60); do booted && break; sleep 5; done
    booted || { echo "The emulator did not boot."; tail -5 "$state/emulator.log"; exit 1; }
  fi
  if [ -n "${RAIL_DEVICE_PORT:-}" ]; then
    adb reverse "tcp:$RAIL_DEVICE_PORT" "tcp:$RAIL_DEVICE_PORT" >/dev/null || exit 1
  fi
  app=
  if [ -n "${RAIL_DEVICE_APP:-}" ]; then
    adb install -r "$RAIL_DEVICE_APP" >/dev/null || exit 1
    app=$(apkanalyzer manifest application-id "$RAIL_DEVICE_APP") || exit 1
    adb shell am force-stop "$app"
    adb shell monkey -p "$app" -c android.intent.category.LAUNCHER 1 >/dev/null 2>&1 || exit 1
    echo "app: $app"
  fi
  if [ -n "${RAIL_DEVICE_LINK:-}" ]; then
    adb shell am start -W -a android.intent.action.VIEW -d "'$RAIL_DEVICE_LINK'" $app >/dev/null || exit 1
  fi
  echo "device: $(adb get-serialno)"
  ;;
shot)
  mkdir -p "$(dirname "$2")"
  adb exec-out screencap -p > "$state/shot.png" || exit 1
  sips -s format jpeg "$state/shot.png" --out "$2" >/dev/null
  ;;
record-start)
  # A new take replaces one still recording.
  adb shell pkill -INT screenrecord >/dev/null 2>&1 && sleep 1
  adb shell rm -f /sdcard/rail-demo.mp4
  nohup adb shell screenrecord --time-limit 180 /sdcard/rail-demo.mp4 >"$state/record.log" 2>&1 &
  echo $! > "$state/record.pid"
  sleep 1
  ;;
record-stop)
  adb shell pkill -INT screenrecord
  pid=$(cat "$state/record.pid" 2>/dev/null)
  for _ in $(seq 1 40); do kill -0 "$pid" 2>/dev/null || break; sleep 0.25; done
  sleep 1
  adb pull /sdcard/rail-demo.mp4 "$2" >/dev/null || exit 1
  rm -f "$state/record.pid"
  ;;
esac
