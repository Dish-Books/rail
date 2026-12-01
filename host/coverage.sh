#!/usr/bin/env bash
set -euo pipefail
go test -race -coverprofile=cover.out ./...
missing=$(go tool cover -func=cover.out | awk '$1 !~ /^total/ && $2 != "main" && $3 != "100.0%"')
if [[ -n $missing ]]; then
  echo "below 100% coverage:" >&2
  echo "$missing" >&2
  exit 1
fi
