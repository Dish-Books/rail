#!/bin/bash
# Installs rail-host as a root launchd daemon, or updates it, and sets sshd up
# for the SSH Rail tunnels to sandbox users. host/README.md, docs/mac-host.md.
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

# Readable by all, since sshd reads a user's principals file as that user; the
# config in it stays root's alone.
install -d -o root -g wheel -m 755 /etc/rail-host /etc/rail-host/principals
if [ ! -f "$CONFIG" ]; then
  install -o root -g wheel -m 600 "$HERE/config.example.json" "$CONFIG"
  echo "Wrote $CONFIG. Fill in its tokens (sudo nano $CONFIG), then run this again."
  exit 0
fi
chown root:wheel "$CONFIG"
chmod 600 "$CONFIG"
# Says what it read, never the tokens.
/usr/local/libexec/rail-host -config "$CONFIG" -check

# sshd. Every sandbox user is in rail-sandbox, which mac/sshd-rail-host.conf
# keeps to loopback and to certificates Rail signs. macOS's sshd reads
# sshd_config.d at each connection, so nothing restarts.
GROUP=rail-sandbox
dscl . -read "/Groups/$GROUP" >/dev/null 2>&1 || dseditgroup -o create -r "Rail sandbox users" "$GROUP"
# Remote Login for "only these users" is com.apple.access_ssh: the group joins
# it, so its users get past it, and the admin stays in it.
if dscl . -read /Groups/com.apple.access_ssh >/dev/null 2>&1; then
  guid=$(dscl . -read "/Groups/$GROUP" GeneratedUID | awk '{print $2}')
  dscl . -read /Groups/com.apple.access_ssh NestedGroups 2>/dev/null | grep -q "$guid" ||
    dseditgroup -o edit -a "$GROUP" -t group com.apple.access_ssh
fi
grep -qE '^Include /etc/ssh/sshd_config\.d/\*' /etc/ssh/sshd_config ||
  { echo "/etc/ssh/sshd_config doesn't include /etc/ssh/sshd_config.d/*" >&2; exit 1; }
SSHD_CONF=/etc/ssh/sshd_config.d/010-rail-host.conf
install -o root -g wheel -m 644 "$HERE/sshd-rail-host.conf" "$SSHD_CONF"
/usr/sbin/sshd -t || { rm -f "$SSHD_CONF"; echo "sshd refused $SSHD_CONF; it is removed" >&2; exit 1; }
[ -f /etc/ssh/ssh_host_ed25519_key.pub ] || echo "warning: no /etc/ssh/ssh_host_ed25519_key.pub, so Rail can't pin sshd's key" >&2

install -o root -g wheel -m 644 "$HERE/$LABEL.plist" "/Library/LaunchDaemons/$LABEL.plist"
launchctl bootout "system/$LABEL" 2>/dev/null || true
launchctl bootstrap system "/Library/LaunchDaemons/$LABEL.plist"
sleep 2
launchctl print "system/$LABEL" | grep -E '^\s+(state|pid) ='
echo "rail-host $(/usr/local/libexec/rail-host -version) is running. Its log: /var/log/rail-host.log"
