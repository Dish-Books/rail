#!/bin/bash
set -euo pipefail

[ "$(id -u)" = 0 ] || { echo "run it with sudo" >&2; exit 1; }
BIN=${1:?usage: sudo bash install.sh <path to the rail-host binary>}
HERE=$(cd "$(dirname "$0")" && pwd)
LABEL=com.dishbooks.rail-host
CONFIG=/etc/rail-host/config.json

if [ ! -d /srv ]; then
  mkdir -p /System/Volumes/Data/srv
  grep -qs '^srv' /etc/synthetic.conf || printf 'srv\tSystem/Volumes/Data/srv\n' >>/etc/synthetic.conf
  /System/Library/Filesystems/apfs.fs/Contents/Resources/apfs.util -t || true
fi
[ -d /srv ] || { echo "/srv isn't there yet: restart the Mac, then run this again" >&2; exit 1; }
install -d -o root -g wheel -m 755 /srv/rail

install -d -o root -g wheel -m 755 /usr/local/libexec
install -o root -g wheel -m 755 "$BIN" /usr/local/libexec/rail-host

install -d -o root -g wheel -m 755 /etc/rail-host /etc/rail-host/principals
if [ ! -f "$CONFIG" ]; then
  install -o root -g wheel -m 600 "$HERE/config.example.json" "$CONFIG"
  echo "Wrote $CONFIG. Fill in its tokens (sudo nano $CONFIG), then run this again."
  exit 0
fi
chown root:wheel "$CONFIG"
chmod 600 "$CONFIG"
/usr/local/libexec/rail-host -config "$CONFIG" -check

GROUP=rail-sandbox
dscl . -read "/Groups/$GROUP" >/dev/null 2>&1 || dseditgroup -o create -r "Rail sandbox users" "$GROUP"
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
for _ in $(seq 1 20); do launchctl print "system/$LABEL" >/dev/null 2>&1 || break; sleep 0.5; done
for try in 1 2 3; do
  launchctl bootstrap system "/Library/LaunchDaemons/$LABEL.plist" && break
  [ "$try" = 3 ] && { echo "launchd would not start $LABEL" >&2; exit 1; }
  sleep 2
done
sleep 2
launchctl print "system/$LABEL" | grep -E '^\s+(state|pid) ='
echo "rail-host $(/usr/local/libexec/rail-host -version) is running. Its log: /var/log/rail-host.log"
