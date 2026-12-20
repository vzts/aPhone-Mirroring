#!/bin/bash
# Test against a private home and fake phone only.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
tmp=$(mktemp -d)
trap 'rm -r "$tmp"' EXIT
export HOME="$tmp/home" CODEX_HOME="$tmp/home/.codex"
reader="$tmp/aphone-mirroring/read-screen.sh"
helper="$CODEX_HOME/skills/myapp-phone/scripts/phone.py"
mkdir -p "$(dirname "$reader")" "$(dirname "$helper")"
cp "$here/../Agent/aphone-mirroring/read-screen.sh" "$reader"
cat > "$tmp/adb" <<'STUB'
#!/bin/bash
[[ "$1" = -s && "$2" = selected && "$3" = exec-out ]] || exit 4
case "$4" in
  uiautomator) echo xml ;;
  dumpsys) echo "${SERVICE:-absent}" ;;
  *) exit 5 ;;
esac
STUB
chmod +x "$tmp/adb"
[[ "$(bash "$reader" selected)" = xml ]]
cat > "$helper" <<'PY'
import os, sys
assert sys.argv[1:] == ['-s', 'selected', 'tree']
print('protected_window' if 'DENY' in os.environ else 'json')
sys.exit(1 if 'DENY' in os.environ else 0)
PY
[[ "$(bash "$reader" selected)" = xml ]]
export SERVICE='MyAppPilot=app.vzts.myapp.pilot.01234567-0123-0123-0123-0123456789ab'
[[ "$(bash "$reader" selected)" = json ]]
if result=$(DENY=1 bash "$reader" selected); then exit 1; fi
[[ "$result" = protected_window ]]
