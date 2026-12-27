#!/usr/bin/env bash
# SPDX-FileCopyrightText: 2026 LidKeep contributors
# SPDX-License-Identifier: GPL-3.0-only

# Local checks only: ad hoc fixture signing only, no changes to installed services, uploads or power writes.
set -euo pipefail
PROJECT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$PROJECT_DIR"
exec python3 -B script/check_quality.py "$@"
