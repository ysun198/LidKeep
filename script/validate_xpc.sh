#!/usr/bin/env bash
# SPDX-FileCopyrightText: 2026 LidKeep contributors
# SPDX-License-Identifier: GPL-3.0-only

set -euo pipefail
PROJECT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$PROJECT_DIR"
CONFIGURATION="${1:-release}"
SCOPE="${2:-full}"
if [[ $# -gt 2 || ! "$CONFIGURATION" =~ ^(debug|release)$ || ! "$SCOPE" =~ ^(full|--isolated)$ ]]; then
    printf 'Usage: %s [debug|release] [--isolated]\n' "$0" >&2
    exit 2
fi
swift build -c "$CONFIGURATION" --product LidKeepValidation
BIN_DIR="$(swift build -c "$CONFIGURATION" --show-bin-path)"
APP="$PROJECT_DIR/dist/LidKeep.app"
APP_ID="com.ysun.lidkeep.validation.client"
TEAM="$(python3 -B -c 'import sys; sys.path.insert(0, "script"); from bundle_layout import SIGNING_TEAM_ID; print(SIGNING_TEAM_ID)')"
IDENTITY="$(python3 -B -c 'import sys; sys.path.insert(0, "script"); from app_bundle import signing_identity; print(signing_identity(sys.argv[1]))' "$CONFIGURATION")"
if [[ "$SCOPE" == full ]]; then
    /usr/bin/codesign --verify --strict -R="anchor apple generic and identifier \"com.ysun.lidkeep\" and certificate leaf[subject.OU] = \"$TEAM\"" "$APP"
fi
WORK="$(/usr/bin/mktemp -d "${TMPDIR:-/tmp}/lidkeep-xpc.XXXXXX")"
trap '/bin/launchctl bootout "gui/$UID/$LABEL" >/dev/null 2>&1 || true; /bin/rm -rf "$WORK"' EXIT
LABEL="com.ysun.lidkeep.validation.$(/usr/bin/basename "$WORK" | /usr/bin/tr -cd 'A-Za-z0-9')"
SERVER_ID="com.ysun.lidkeep.validation.server"
for role in server trusted wrongID forged; do /bin/cp "$BIN_DIR/LidKeepValidation" "$WORK/$role"; done
/usr/bin/codesign --force --timestamp=none --options runtime --sign "$IDENTITY" --identifier "$SERVER_ID" "$WORK/server"
/usr/bin/codesign --force --timestamp=none --options runtime --sign "$IDENTITY" --identifier "$APP_ID" "$WORK/trusted"
CLIENT_TEAM="$(/usr/bin/codesign -dv --verbose=4 "$WORK/trusted" 2>&1 | /usr/bin/awk -F= '/^TeamIdentifier=/ {print $2}')"
if [[ "$CLIENT_TEAM" != "$TEAM" ]]; then printf 'Validation identity must match the current App Team.\n' >&2; exit 1; fi
/usr/bin/codesign --force --timestamp=none --options runtime --sign "$IDENTITY" --identifier com.ysun.lidkeep.untrusted "$WORK/wrongID"
/usr/bin/codesign --force --sign - --identifier "$APP_ID" "$WORK/forged"
/usr/bin/python3 - "$WORK" "$LABEL" "$TEAM" "$APP_ID" <<'PY'
import pathlib, plistlib, sys
work, label, team = pathlib.Path(sys.argv[1]), sys.argv[2], sys.argv[3]
data = {"Label": label, "ProgramArguments": [str(work / "server"), "--server", label, team, sys.argv[4]],
        "MachServices": {label: True}, "RunAtLoad": True,
        "StandardOutPath": str(work / "server.log"), "StandardErrorPath": str(work / "server-errors.log")}
(work / "agent.plist").write_bytes(plistlib.dumps(data))
PY
/bin/launchctl bootstrap "gui/$UID" "$WORK/agent.plist"
"$WORK/trusted" --accepted "$LABEL" "$TEAM" "$SERVER_ID"
"$WORK/wrongID" --denied "$LABEL" "$TEAM" "$SERVER_ID"
"$WORK/forged" --denied "$LABEL" "$TEAM" "$SERVER_ID"
if [[ "$SCOPE" == full ]]; then
  # The actual root health listener must also reject a correctly signed Engine
  # binary running as a user. An absent service must not count as a rejection.
  recovery_process_id() {
    /bin/launchctl print system/com.ysun.lidkeep.recovery |
      /usr/bin/awk '$1 == "pid" && $2 == "=" && $3 > 0 {print $3; found=1} END {if (!found) exit 1}'
  }
  RECOVERY_PID="$(recovery_process_id)"
  for role in engineUser healthForged; do /bin/cp "$BIN_DIR/LidKeepValidation" "$WORK/$role"; done
  /usr/bin/codesign --force --timestamp=none --options runtime --sign "$IDENTITY" --identifier com.ysun.lidkeep.engine "$WORK/engineUser"
  /usr/bin/codesign --force --sign - --identifier com.ysun.lidkeep.engine "$WORK/healthForged"
  for role in engineUser wrongID healthForged; do
    "$WORK/$role" --health-denied com.ysun.lidkeep.recovery "$TEAM" com.ysun.lidkeep.recovery
  done
  [[ "$(recovery_process_id)" == "$RECOVERY_PID" ]] || {
    printf 'Recovery changed during the identity tests.\n' >&2
    exit 1
  }
fi
printf 'OS-enforced XPC identity validation passed; disposable agent removed on exit.\n'
