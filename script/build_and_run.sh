#!/usr/bin/env bash
# Independent menu-bar app: stop the exact previous instance, build, then open.
set -euo pipefail
PROJECT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
exec python3 "$PROJECT_DIR/script/app_bundle.py" "$@"
