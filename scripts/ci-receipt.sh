#!/usr/bin/env bash
# Receipt plumbing shared by scripts/ci.sh and scripts/ci-lanes.sh (write) and
# scripts/ci-verify-receipt.sh (read). docs/local-ci.md.
set -euo pipefail

# Bump when the payload shape or the gate set changes; old receipts stop verifying.
# 2: a sha256 digest in place of the HMAC keyed with CI_RECEIPT_KEY.
# 3: the assets gate, which builds the JS bundle.
# 4: the runner gate, rail-runner's Go module.
# 5: base and unchanged, for lanes the pre-push hook skipped.
RECEIPT_SPEC_VERSION=5
RECEIPT_REF_PREFIX="refs/ci-receipts"

# A lane whose inputs match a commit on main is not run by the pre-push hook: main
# runs the full suite (tests.yaml). The receipt names that commit as `base` and the
# lane's gates as `unchanged`, and the verifier repeats the diff.
RECEIPT_MAIN_REF="origin/main"

ci_lanes() { echo "dev tests tooling credo runner host"; }

# The receipt ids each lane's gates write.
lane_gates() {
  case $1 in
  dev) echo "compile format credo deps.audit sobelow assets" ;;
  tests) echo "tests" ;;
  tooling) echo "biome" ;;
  credo) echo "credo_subproject" ;;
  runner) echo "runner" ;;
  host) echo "host" ;;
  *) return 1 ;;
  esac
}

# A lane's inputs, as git pathspecs. A change to the CI scripts or the toolchain
# touches every lane. The app's lanes read everything but the Go modules and prose;
# the credo/ subproject and assets/ are among their inputs, since mix credo loads
# one and the assets gate bundles the other.
lane_paths() {
  echo "scripts mise.toml .pre-commit-config.yaml"
  case $1 in
  dev | tests) echo ". :(exclude)runner :(exclude)host :(exclude)docs :(exclude).github :(exclude,glob)*.md" ;;
  tooling) echo "assets" ;;
  credo) echo "credo" ;;
  runner) echo "runner" ;;
  host) echo "host" ;;
  *) return 1 ;;
  esac
}

# Exit 0 when a lane's inputs differ between two tree-ishes, or git can't tell:
# only a clean "no difference" lets a lane go unrun.
lane_changed() {
  local lane=$1 from=$2 to=$3 paths
  # read, not word splitting, so the shell never globs *.md.
  read -ra paths <<<"$(lane_paths "$lane" | tr '\n' ' ')"
  if git diff --quiet "$from" "$to" -- "${paths[@]}" 2>/dev/null; then
    return 1
  fi
  return 0
}

# Where HEAD left main, or nothing when there is no main to compare with.
receipt_base() {
  git merge-base HEAD "$RECEIPT_MAIN_REF" 2>/dev/null || true
}

# Keyed on the tree, not the commit, so amend/rebase/reword of an unchanged tree
# keeps its receipt. Any tracked-file change invalidates it.
receipt_tree() {
  git rev-parse "${1:-HEAD}^{tree}"
}

# A digest, not a keyed signature: it catches a corrupt or hand-edited payload, not
# a forged one. Authenticity rests on who can push refs/ci-receipts to origin.
# openssl rather than sha256sum — the BSD and GNU flags differ, openssl's don't.
receipt_digest() {
  openssl dgst -sha256 -hex | awk '{print $NF}'
}

# The toolchain that actually ran, so a stale local install can't quietly attest to a
# tree the pinned toolchain would have rejected.
receipt_tool_versions() {
  local elixir otp node pnpm
  elixir=$(elixir -e 'IO.write(System.version())')
  otp=$(elixir -e 'IO.write(:erlang.system_info(:otp_release))')
  node=$(node --version | tr -d 'v')
  pnpm=$(pnpm --version)
  printf '%s|%s|%s|%s' "$elixir" "$otp" "$node" "$pnpm"
}
