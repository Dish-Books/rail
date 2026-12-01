#!/usr/bin/env bash
# Pulls the latest rail and rebuilds its stack on the rail VM. Run with sudo.
set -euo pipefail

cd "$(dirname "$0")/.."

# Bash reads this file as it runs, so restart on the pulled copy for its changes to apply now.
if [ -z "${RAIL_DEPLOY_PULLED:-}" ]; then
  git pull --ff-only
  RAIL_DEPLOY_PULLED=1 exec scripts/deploy.sh "$@"
fi

secret() { gcloud secrets versions access latest --project dishbooks-shared --secret "$1"; }

(
  umask 077
  {
    secret rail-env
    echo
    echo "TUNNEL_TOKEN=$(secret rail-tunnel-token)"
  } > .env

  secret rail-devhub-tunnel-config > devhub-tunnel.json
)
# The tunnel image runs as 65532.
chown 65532 devhub-tunnel.json

if grep -q '^POSTHOG_API_KEY=.' .env; then export COMPOSE_PROFILES=posthog; fi

# Compose adds the rail container to the docker group, so it can start sandboxes.
DOCKER_GID="$(getent group docker | cut -d: -f3)"
export DOCKER_GID

# Sandboxes are not compose containers, so neither --remove-orphans nor the image prune
# below touches them, and the image they run is only replaced for the ones started next.
docker build --target sandbox -t rail-sandbox:latest .

# Toolchains live in a volume sandboxes mount read-only, rather than in /srv/rail. Once, it takes
# what Rail had installed there.
if ! docker volume inspect rail-mise >/dev/null 2>&1; then
  docker volume create rail-mise
  docker run --rm --user 0:0 -v /srv/rail/mise:/from:ro -v rail-mise:/to rail-sandbox:latest cp -a /from/. /to/
fi

# Sandboxes are on a network of their own, rail-sandboxes, which Rail makes on its bridge of the same name. Of the host
# they reach only the sandbox socket's own listener on the bridge's gateway, so neither Rail's port, nor its Postgres,
# nor anything else the host serves. The rules go back in on every deploy, since a reboot drops them.
SANDBOX_BRIDGE=rail-sandboxes
SANDBOX_SOCKET_PORT=4001
iptables -C INPUT -i "$SANDBOX_BRIDGE" -j DROP 2>/dev/null || iptables -I INPUT 1 -i "$SANDBOX_BRIDGE" -j DROP
iptables -C INPUT -i "$SANDBOX_BRIDGE" -p tcp --dport "$SANDBOX_SOCKET_PORT" -j ACCEPT 2>/dev/null \
  || iptables -I INPUT 1 -i "$SANDBOX_BRIDGE" -p tcp --dport "$SANDBOX_SOCKET_PORT" -j ACCEPT
# Nor Cloud SQL, whose private IP is in this range (dishbooks .devops/terraform/shared/rail-cloud-sql.tf): sandbox
# traffic into the VPC is forwarded, not delivered to the host, so the INPUT rules above don't cover it. Rail itself is
# on the host's network.
CLOUD_SQL_RANGE=10.3.0.0/16
iptables -C DOCKER-USER -i "$SANDBOX_BRIDGE" -d "$CLOUD_SQL_RANGE" -j DROP 2>/dev/null \
  || iptables -I DOCKER-USER -i "$SANDBOX_BRIDGE" -d "$CLOUD_SQL_RANGE" -j DROP
if command -v ip6tables >/dev/null; then
  ip6tables -C INPUT -i "$SANDBOX_BRIDGE" -j DROP 2>/dev/null || ip6tables -I INPUT 1 -i "$SANDBOX_BRIDGE" -j DROP
fi

# Each sandbox has a browser of its own now, so the one every task shared goes.
docker rm -f rail-browser >/dev/null 2>&1 || true

echo "Agent runs, setup, CI and their browsers keep running in their sandboxes while rail restarts." >&2
docker compose up -d --build --remove-orphans
docker image prune -f
