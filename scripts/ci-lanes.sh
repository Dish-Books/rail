#!/usr/bin/env bash
set -euo pipefail

cd "$(dirname "${BASH_SOURCE[0]}")/.."

unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_COMMON_DIR GIT_PREFIX

if [[ -z ${CI_LANES_REEXEC:-} ]] &&
  ! command -v elixir >/dev/null 2>&1 &&
  command -v mise >/dev/null 2>&1; then
  CI_LANES_REEXEC=1 exec mise exec -- bash scripts/ci-lanes.sh "$@"
fi

if [[ -n ${CI_LANES_ACTIVE:-} ]]; then
  echo "already inside a local CI run — nothing to do"
  exit 0
fi
export CI_LANES_ACTIVE=1

source scripts/ci-receipt.sh
source scripts/ci-postgres.sh

TREE=$(receipt_tree)
STATE="_build/ci-lanes/$TREE"
COVERED="$STATE/covered"

LANES=$(ci_lanes)

unchanged() { [[ -e $STATE/unchanged.$1 ]]; }

slug() { printf '%s' "$1" | tr -cs 'a-zA-Z0-9' '_'; }

step() {
  local log=$1 name=$2
  shift 2
  echo "→ $name"
  if "$@" >>"$log" 2>&1; then
    echo "✓ $name"
  else
    echo "✗ $name"
    return 1
  fi
}

gate() {
  local id=$1
  shift
  local log="$STATE/$(slug "$id").log"
  : >"$log"
  if step "$log" "$id" "$@"; then
    echo "pass $id" >>"$STATE/results.$LANE"
  else
    echo "FAIL $id" >>"$STATE/results.$LANE"
  fi
}

staged_gate() {
  local id=$1
  shift
  local log="$STATE/$(slug "$id").log"
  : >"$log"
  local status=pass
  while [[ $# -gt 0 ]]; do
    local name=$1 cmd=$2
    shift 2
    if ! step "$log" "$name" bash -c "$cmd"; then
      status=FAIL
      break
    fi
  done
  echo "$status $id" >>"$STATE/results.$LANE"
}

skip_gate() {
  echo "skip $1" >>"$STATE/results.$LANE"
  echo "– $1 (skipped)"
  : >"$STATE/$(slug "$1").log"
}

lane_dev() {
  export MIX_ENV=dev
  if [[ ${CI_FAST:-0} -eq 0 ]]; then
    if ! step "$STATE/clean.log" clean mix clean --only dev; then
      cat "$STATE/clean.log"
      exit 1
    fi
  fi
  gate compile mix compile --warnings-as-errors
  if grep -q '^FAIL' "$STATE/results.$LANE"; then
    for g in format credo deps.audit sobelow assets; do skip_gate "$g"; done
    return
  fi
  gate format mix format --check-formatted
  gate credo mix credo --strict
  gate deps.audit mix deps.audit
  gate sobelow mix sobelow --skip --private
  staged_gate assets \
    "esbuild.install" "mix esbuild.install --if-missing" \
    "esbuild" "mix esbuild rail --minify" \
    "esbuild overlay" "mix esbuild design_overlay --minify" \
    "esbuild design kit" "mix esbuild design_kit --minify"
}

lane_tests() {
  export MIX_ENV=test
  staged_gate tests \
    "compile" "mix compile" \
    "ecto.create" "mix ecto.create --quiet" \
    "ecto.migrate" "mix ecto.migrate --quiet" \
    "coveralls" "mix coveralls.json --warnings-as-errors" \
    "coverage" "scripts/ci-coverage-100.sh cover/excoveralls.json app"
}

lane_tooling() {
  staged_gate biome \
    "assets.test" "cd assets && pnpm test" \
    "biome" "cd assets && pnpm exec biome ci ."
}

lane_credo() {
  staged_gate credo_subproject \
    "deps.get" "cd credo && MIX_ENV=dev mix deps.get" \
    "compile" "cd credo && MIX_ENV=dev mix compile --warnings-as-errors" \
    "format" "cd credo && MIX_ENV=dev mix format --check-formatted" \
    "credo" "cd credo && MIX_ENV=dev mix credo --strict" \
    "deps.audit" "cd credo && MIX_ENV=dev mix deps.audit" \
    "coveralls" "cd credo && MIX_ENV=test mix coveralls.json" \
    "coverage" "scripts/ci-coverage-100.sh credo/cover/excoveralls.json credo/"
}

lane_runner() {
  staged_gate runner \
    "gofmt" "cd runner && test -z \"\$(gofmt -l .)\"" \
    "vet" "cd runner && go vet ./..." \
    "test" "cd runner && go test -race ./..."
}

lane_host() {
  staged_gate host \
    "gofmt" "cd host && test -z \"\$(gofmt -l .)\"" \
    "vet" "cd host && go vet ./..." \
    "test" "cd host && ./coverage.sh"
}

lane_chart() {
  staged_gate chart \
    "lint" "helm lint charts/rail --strict --set host=rail.example.com,existingSecret=rail-env" \
    "unittest.install" "scripts/ci-helm-unittest.sh" \
    "unittest" "helm unittest charts/rail"
}

usage() {
  echo "usage: ci-lanes.sh prelude | lane <dev|tests|tooling|credo|runner|host|chart> | receipt" >&2
  exit 2
}

case ${1:-} in
prelude)
  mkdir -p "$STATE"
  if out=$(scripts/ci-verify-receipt.sh "$TREE" 2>&1); then
    touch "$COVERED"
    echo "$out"
    echo "every later hook is a no-op"
    exit 0
  fi
  echo "$out" >&2

  if [[ ${CI_FAST:-0} -eq 0 && -n "$(git status --porcelain)" ]]; then
    echo "error: working tree is dirty — the gates would test a tree other than $TREE" >&2
    git status --short >&2
    exit 1
  fi

  rm -rf "$STATE"
  mkdir -p "$STATE"

  base=$(receipt_base)
  if [[ -n $base ]]; then
    echo "$base" >"$STATE/base"
    skipped=()
    for lane in $LANES; do
      if ! lane_changed "$lane" "$base" "$TREE"; then
        touch "$STATE/unchanged.$lane"
        skipped+=("$lane")
      fi
    done
    if [[ ${#skipped[@]} -gt 0 ]]; then
      echo "unchanged since main at ${base:0:12}, not run: ${skipped[*]}"
    fi
  fi

  log="$STATE/prelude.log"
  : >"$log"
  ok=1
  if ! unchanged dev || ! unchanged tests; then
    step "$log" "postgres" wait_for_postgres && step "$log" "deps.get" mix deps.get || ok=0
  fi
  if [[ $ok -eq 1 ]] && { ! unchanged dev || ! unchanged tooling; }; then
    step "$log" "pnpm install" bash -c 'cd assets && pnpm install --frozen-lockfile' || ok=0
  fi
  if [[ $ok -eq 0 ]]; then
    cat "$log"
    exit 1
  fi
  ;;

lane)
  LANE=${2:-}
  [[ -n $LANE ]] || usage
  [[ $(type -t "lane_$LANE") == function ]] || usage
  [[ -e $COVERED ]] && exit 0
  mkdir -p "$STATE"

  if unchanged "$LANE"; then
    for g in $(lane_gates "$LANE"); do
      echo "unchanged $g" >>"$STATE/results.$LANE"
    done
    echo "– unchanged since main at $(cut -c1-12 "$STATE/base"), not run"
    exit 0
  fi

  "lane_$LANE"

  results="$STATE/results.$LANE"
  [[ -f $results ]] || { echo "lane $LANE recorded nothing" >&2; exit 1; }
  if grep -q '^FAIL' "$results"; then
    while read -r status id; do
      [[ $status == FAIL ]] || continue
      printf '\n── %s\n' "$id"
      cat "$STATE/$(slug "$id").log"
    done <"$results"
    exit 1
  fi
  ;;

receipt)
  if [[ -e $COVERED ]]; then
    ref="$RECEIPT_REF_PREFIX/$TREE"
    if [[ -n $(git ls-remote origin "$ref" 2>/dev/null) ]]; then
      exit 0
    fi
    git rev-parse --quiet --verify "$ref" >/dev/null ||
      { echo "receipt for $TREE is on neither origin nor this clone" >&2; exit 1; }
    echo "→ receipt was local only, publishing it"
    git push --no-verify --force origin "$ref:$ref"
    exit 0
  fi

  results=()
  for lane in $LANES; do
    f="$STATE/results.$lane"
    [[ -f $f ]] || { echo "no receipt written — lane $lane left no result" >&2; exit 1; }
    results+=("$f")
  done

  incomplete=$(awk '$1 != "pass" && $1 != "unchanged" { print $2 }' "${results[@]}" | sort -u | tr '\n' ' ')
  if [[ -n ${incomplete// /} ]]; then
    echo "no receipt written — did not pass: $incomplete" >&2
    exit 1
  fi

  if [[ ${CI_FAST:-0} -eq 1 ]]; then
    echo "no receipt (CI_FAST skips the clean rebuild)"
    exit 0
  fi

  IFS='|' read -r ELIXIR_V OTP_V NODE_V PNPM_V <<<"$(receipt_tool_versions)"

  jq -n \
    --argjson spec "$RECEIPT_SPEC_VERSION" \
    --arg tree "$TREE" \
    --arg commit "$(git rev-parse HEAD)" \
    --arg ran_at "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
    --arg ran_by "$(git config user.email)" \
    --arg elixir "$ELIXIR_V" \
    --arg otp "$OTP_V" \
    --arg node "$NODE_V" \
    --arg pnpm "$PNPM_V" \
    --arg gates "$(awk '$1 == "pass" { print $2 }' "${results[@]}" | sort -u)" \
    --arg unchanged "$(awk '$1 == "unchanged" { print $2 }' "${results[@]}" | sort -u)" \
    --arg base "$(cat "$STATE/base" 2>/dev/null || true)" \
    '{spec: $spec, tree: $tree, commit: $commit, ran_at: $ran_at, ran_by: $ran_by,
      tools: {elixir: $elixir, otp: $otp, node: $node, pnpm: $pnpm},
      gates: ($gates | split("\n") | map(select(length > 0))),
      base: (if $base == "" then null else $base end),
      unchanged: ($unchanged | split("\n") | map(select(length > 0)))}' >"$STATE/payload.json"

  receipt_digest <"$STATE/payload.json" >"$STATE/sig"

  PAYLOAD_BLOB=$(git hash-object -w "$STATE/payload.json")
  SIG_BLOB=$(git hash-object -w "$STATE/sig")
  RECEIPT_TREE=$(printf '100644 blob %s\tpayload.json\n100644 blob %s\tsig\n' \
    "$PAYLOAD_BLOB" "$SIG_BLOB" | git mktree)
  RECEIPT_COMMIT=$(git commit-tree "$RECEIPT_TREE" -m "ci receipt for tree $TREE")
  git update-ref "$RECEIPT_REF_PREFIX/$TREE" "$RECEIPT_COMMIT"

  if [[ ${CI_NO_PUSH:-0} -eq 1 ]]; then
    echo "receipt written locally, not pushed"
    exit 0
  fi

  echo "→ pushing the receipt"
  git push --no-verify --force origin "$RECEIPT_COMMIT:$RECEIPT_REF_PREFIX/$TREE"
  scripts/ci-verify-receipt.sh "$TREE"
  ;;

*) usage ;;
esac
