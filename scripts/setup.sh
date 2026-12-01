#!/usr/bin/env bash
# Sets a task's checkout up in its sandbox, once. Its Postgres is the pod's own, on localhost (.rail/sandbox.yml), and
# the image already carries deps and _build built for main, so this fetches and compiles only what the branch changed.
set -euo pipefail

cd "$(dirname "${BASH_SOURCE[0]}")/.."

mise exec -- mix deps.get
mise exec -- mix ecto.setup
(cd assets && mise exec -- pnpm install --frozen-lockfile)
