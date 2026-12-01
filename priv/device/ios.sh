#!/bin/bash
# Drives the sandbox user's own iOS simulator for Rail's QA and demo tools (Rail.Tools.run_device/3):
#   connect | shot <file.jpg> | record-start <file.mp4> | record-stop
# RAIL_DEVICE_STATE holds the simulator's id and the recording's pid; RAIL_DEVICE_APP is a built .app to install
# and launch, and RAIL_DEVICE_LINK a link to open on it, such as the account seed's sign-in link.
set -u
state=$RAIL_DEVICE_STATE
mkdir -p "$state"
id=$(cat "$state/udid" 2>/dev/null)

case "$1" in
connect)
  if [ -z "$id" ] || ! xcrun simctl list devices | grep -q "$id"; then
    # The newest general iOS runtime and an iPhone it supports, as docs/mac-host.md's user-test.sh proves boots.
    read -r rt dt < <(xcrun simctl list runtimes -j | /usr/bin/python3 -c "
import json, sys
rs = [r for r in json.load(sys.stdin)['runtimes'] if r['platform'] == 'iOS' and r['isAvailable']]
rs = [r for r in rs if r['identifier'].count('-') <= 3] or rs
for r in reversed(rs):
    ds = [d['identifier'] for d in r.get('supportedDeviceTypes', []) if d.get('productFamily') == 'iPhone']
    if ds:
        print(r['identifier'], ds[-1])
        break
")
    [ -n "${rt:-}" ] || { echo "No iOS runtime with an iPhone it supports is installed."; exit 1; }
    id=$(xcrun simctl create rail "$dt" "$rt") || exit 1
    echo "$id" > "$state/udid"
  fi
  xcrun simctl boot "$id" >/dev/null 2>&1
  xcrun simctl bootstatus "$id" -b >/dev/null || { echo "The simulator did not boot."; exit 1; }
  if [ -n "${RAIL_DEVICE_APP:-}" ]; then
    xcrun simctl install "$id" "$RAIL_DEVICE_APP" || exit 1
    app=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$RAIL_DEVICE_APP/Info.plist") || exit 1
    xcrun simctl terminate "$id" "$app" >/dev/null 2>&1
    xcrun simctl launch "$id" "$app" >/dev/null || exit 1
    echo "app: $app"
  fi
  if [ -n "${RAIL_DEVICE_LINK:-}" ]; then
    xcrun simctl openurl "$id" "$RAIL_DEVICE_LINK" || exit 1
  fi
  echo "device: $id"
  ;;
shot)
  mkdir -p "$(dirname "$2")"
  xcrun simctl io "$id" screenshot --type=jpeg "$2" >/dev/null
  ;;
record-start)
  # A new take replaces one still recording.
  if [ -f "$state/record.pid" ]; then kill -INT "$(cat "$state/record.pid")" 2>/dev/null; sleep 1; fi
  rm -f "$2"
  nohup xcrun simctl io "$id" recordVideo --codec=h264 --force "$2" >"$state/record.log" 2>&1 &
  echo $! > "$state/record.pid"
  # It writes nothing until the first frame, so the take starts once it says it is recording.
  for _ in $(seq 1 40); do grep -q "Recording started" "$state/record.log" && exit 0; sleep 0.25; done
  echo "The simulator did not start recording."; cat "$state/record.log"; exit 1
  ;;
record-stop)
  pid=$(cat "$state/record.pid" 2>/dev/null) || { echo "Nothing is recording."; exit 1; }
  kill -INT "$pid" 2>/dev/null
  for _ in $(seq 1 120); do kill -0 "$pid" 2>/dev/null || break; sleep 0.25; done
  rm -f "$state/record.pid"
  ;;
esac
