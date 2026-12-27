#!/usr/bin/env bash
# Run the Meshtastic CLI from the repo's uv-managed virtualenv.
# Usage: ./meshtastic.sh [meshtastic args...]
#   ./meshtastic.sh --host meshtastic-pi.fritz.box --info
set -euo pipefail
cd "$(dirname "$0")"

if ! command -v uv >/dev/null 2>&1; then
  echo "error: uv not found. Run 'make prerequisites' (or 'brew install uv') first." >&2
  exit 1
fi

# --locked keeps the tracked uv.lock authoritative; uv creates/syncs .venv
# automatically on first use or after pyproject.toml/uv.lock changes.
exec uv run --quiet --locked meshtastic "$@"
