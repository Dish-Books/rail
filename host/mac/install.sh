#!/bin/bash
# Installs rail-host as a root launchd daemon, or updates it. docs/mac-host.md.
#
#   sudo bash install.sh ./rail-host
#
# Run it from a copy of host/mac/ next to the rail-host binary. The first run
# puts an example config in /etc/rail-host/config.json, readable by root alone,
# and stops: fill it in, then run it again.
set -euo pipefail

[ "$(id -u)" = 0 ] || { echo "run it with sudo" >&2; exit 1; }
BIN=${1:?usage: sudo bash install.sh <path to the rail-host binary>}
HERE=$(cd "$(dirname "$0")" && pwd)
LABEL=com.dishbooks.rail-host
CONFIG=/etc/rail-host/config.json

# Rail's checkouts and scratch folders keep the paths they have on Rail's host,
# under /srv/rail. macOS's root is read-only, so /srv is a synthetic link to a
# folder on the data volume.
if [ ! -d /srv ]; then
  mkdir -p /System/Volumes/Data/srv
  grep -qs '^srv' /etc/synthetic.conf || printf 'srv\tSystem/Volumes/Data/srv\n' >>/etc/synthetic.conf
  /System/Library/Filesystems/apfs.fs/Contents/Resources/apfs.util -t || true
fi
[ -d /srv ] || { echo "/srv isn't there yet: restart the Mac, then run this again" >&2; exit 1; }
install -d -o root -g wheel -m 755 /srv/rail

install -d -o root -g wheel -m 755 /usr/local/libexec
install -o root -g wheel -m 755 "$BIN" /usr/local/libexec/rail-host

install -d -o root -g wheel -m 700 /etc/rail-host
if [ ! -f "$CONFIG" ]; then
  install -o root -g wheel -m 600 "$HERE/config.example.json" "$CONFIG"
  echo "Wrote $CONFIG. Fill in its tokens (sudo nano $CONFIG), then run this again."
  exit 0
fi
chown root:wheel "$CONFIG"
chmod 600 "$CONFIG"
# Says what it read, never the tokens.
/usr/local/libexec/rail-host -config "$CONFIG" -check

# colima, the Docker sandbox containers run in, as the admin who ran this, at boot. setup-toolchain.sh made it.
COLIMA=com.dishbooks.rail-colima
ADMIN=${SUDO_USER:?run it with sudo as the admin}
if [ -x /opt/homebrew/bin/colima ]; then
  sed "s/__ADMIN__/$ADMIN/g" "$HERE/$COLIMA.plist" >"/Library/LaunchDaemons/$COLIMA.plist"
  chown root:wheel "/Library/LaunchDaemons/$COLIMA.plist"
  chmod 644 "/Library/LaunchDaemons/$COLIMA.plist"
  # One the admin started by hand would hold the VM.
  sudo -u "$ADMIN" -H /opt/homebrew/bin/colima stop >/dev/null 2>&1 || true
  launchctl bootout "system/$COLIMA" 2>/dev/null || true
  launchctl bootstrap system "/Library/LaunchDaemons/$COLIMA.plist"
fi

install -o root -g wheel -m 644 "$HERE/$LABEL.plist" "/Library/LaunchDaemons/$LABEL.plist"
# Runners keep running while rail-host restarts; it takes them back.
launchctl bootout "system/$LABEL" 2>/dev/null || true
launchctl bootstrap system "/Library/LaunchDaemons/$LABEL.plist"
sleep 2
launchctl print "system/$LABEL" | grep -E '^\s+(state|pid) ='
echo "rail-host $(/usr/local/libexec/rail-host -version) is running. Its log: /var/log/rail-host.log"
