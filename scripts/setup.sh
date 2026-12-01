#!/usr/bin/env bash
set -euo pipefail

cd "$(dirname "${BASH_SOURCE[0]}")/.."

mise exec -- mix deps.get
mise exec -- mix ecto.setup
(cd assets && mise exec -- pnpm install --frozen-lockfile)
