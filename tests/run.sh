#!/usr/bin/env bash
set -euo pipefail
REPO_ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)"

find "$REPO_ROOT" -path "$REPO_ROOT/.git" -prune -o -name '*.sh' -type f -print0 \
  | while IFS= read -r -d '' script; do
    bash -n "$script" || exit 1
  done

exec bash "$REPO_ROOT/tests/unit/run.sh"
