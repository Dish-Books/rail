#!/usr/bin/env bash
# Holds rail-host's tests at 100% of statements, except main(), which only
# hands run() the real process. Run from host/.
set -euo pipefail
go test -race -coverprofile=cover.out ./...
missing=$(go tool cover -func=cover.out | awk '$1 !~ /^total/ && $2 != "main" && $3 != "100.0%"')
if [[ -n $missing ]]; then
  echo "below 100% coverage:" >&2
  echo "$missing" >&2
  exit 1
fi
