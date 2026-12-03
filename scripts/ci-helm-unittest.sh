#!/usr/bin/env bash
set -euo pipefail

if helm plugin list | awk 'NR > 1 { print $1 }' | grep -qx unittest; then
  exit 0
fi

helm plugin install https://github.com/helm-unittest/helm-unittest --version v1.3.0 --verify=false
