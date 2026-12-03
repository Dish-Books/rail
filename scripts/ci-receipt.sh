#!/usr/bin/env bash
set -euo pipefail

RECEIPT_SPEC_VERSION=5
RECEIPT_REF_PREFIX="refs/ci-receipts"

RECEIPT_MAIN_REF="origin/main"

ci_lanes() { echo "dev tests tooling credo runner host chart"; }

lane_gates() {
  case $1 in
  dev) echo "compile format credo deps.audit sobelow assets" ;;
  tests) echo "tests" ;;
  tooling) echo "biome" ;;
  credo) echo "credo_subproject" ;;
  runner) echo "runner" ;;
  host) echo "host" ;;
  chart) echo "chart" ;;
  *) return 1 ;;
  esac
}

lane_paths() {
  echo "scripts mise.toml .pre-commit-config.yaml"
  case $1 in
  dev | tests) echo ". :(exclude)runner :(exclude)host :(exclude)charts :(exclude)docs :(exclude).github :(exclude,glob)*.md" ;;
  tooling) echo "assets" ;;
  credo) echo "credo" ;;
  runner) echo "runner" ;;
  host) echo "host" ;;
  chart) echo "charts" ;;
  *) return 1 ;;
  esac
}

lane_changed() {
  local lane=$1 from=$2 to=$3 paths
  read -ra paths <<<"$(lane_paths "$lane" | tr '\n' ' ')"
  if git diff --quiet "$from" "$to" -- "${paths[@]}" 2>/dev/null; then
    return 1
  fi
  return 0
}

receipt_base() {
  git merge-base HEAD "$RECEIPT_MAIN_REF" 2>/dev/null || true
}

receipt_tree() {
  git rev-parse "${1:-HEAD}^{tree}"
}

receipt_digest() {
  openssl dgst -sha256 -hex | awk '{print $NF}'
}

receipt_tool_versions() {
  local elixir otp node pnpm
  elixir=$(elixir -e 'IO.write(System.version())')
  otp=$(elixir -e 'IO.write(:erlang.system_info(:otp_release))')
  node=$(node --version | tr -d 'v')
  pnpm=$(pnpm --version)
  printf '%s|%s|%s|%s' "$elixir" "$otp" "$node" "$pnpm"
}
