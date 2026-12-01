#!/usr/bin/env bash
#
# Warms what a task's checkout of Rail builds, for Rail's sandbox image
# (.github/workflows/sandbox-images.yaml). It runs in a copy of the repo inside
# the image's build, and the image keeps deps, _build, credo's and the assets'
# node_modules in $RAIL_SANDBOX_CACHE, which scripts/setup-worktree.sh copies into
# each new checkout, plus Hex's package cache in the home folder. Hex and Rebar
# themselves go in with the toolchains (the workflow's toolchain-command).
set -euo pipefail

mix deps.get
# Dev for the agents' server, test for CI; tailwind and esbuild land in _build.
mix do compile + tailwind.install --if-missing + esbuild.install --if-missing
MIX_ENV=test mix compile
(cd assets && pnpm install --frozen-lockfile)
(cd credo && MIX_ENV=dev mix do deps.get + compile)
