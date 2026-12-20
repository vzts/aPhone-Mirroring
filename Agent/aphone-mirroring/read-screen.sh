#!/bin/bash
# Read only. Never retry a gesture or use another backend after a refusal.
set -eu
[[ $# == 1 && -n "$1" ]] || { echo "Usage: read-screen.sh SERIAL" >&2; exit 2; }
serial=$1
here=$(cd -P "$(dirname "$0")" && pwd)
adb="$here/../adb"
if [[ ! -x "$adb" ]]; then adb="$here/../../App/Resources/adb"; fi
[[ -x "$adb" ]] || { echo "Bundled adb unavailable" >&2; exit 2; }

# Only consider a locally installed companion skill. Neither the app nor
# the default read path needs Python or an Android accessibility service.
for root in "${CODEX_HOME:-$HOME/.codex}" "$HOME/.agents" "$HOME/.claude"; do
  helper="$root/skills/myapp-phone/scripts/phone.py"
  [[ -f "$helper" ]] || continue
  command -v python3 >/dev/null || break
  if "$adb" -s "$serial" exec-out dumpsys activity service app.vzts.myapp/app.vzts.myapp.Pilot 2>/dev/null |
      grep -Eq '^[[:space:]]*MyAppPilot=app\.vzts\.myapp\.pilot\.[0-9a-f-]{36}[[:space:]]*$'; then
    exec python3 "$helper" -s "$serial" tree
  fi
  break
done
exec "$adb" -s "$serial" exec-out uiautomator dump /dev/tty
