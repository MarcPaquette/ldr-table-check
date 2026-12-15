#!/usr/bin/env bash
# Stop the demo cluster. --wipe also deletes its data directory.
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
if [[ -f "$HERE/cockroach.pid" ]]; then
  pid=$(cat "$HERE/cockroach.pid")
  kill "$pid" 2>/dev/null && while kill -0 "$pid" 2>/dev/null; do sleep 1; done
  rm -f "$HERE/cockroach.pid"
  echo "stopped"
fi
if [[ "${1:-}" == "--wipe" ]]; then rm -rf "$HERE/data"; echo "wiped $HERE/data"; fi
