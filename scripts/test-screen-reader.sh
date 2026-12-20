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

# A matched click shows the node center but must still be sent by selector.
gesture="$tmp/aphone-mirroring/gesture.sh"
cp "$here/../Agent/aphone-mirroring/gesture.sh" "$gesture"
cat > "$helper" <<'PY'
import sys
assert sys.argv[1:] == ['-s', 'selected', '--on', 'window', '--wait', '다음 화면', 'click', '내 계정']
print('protected_window')
sys.exit(1)
PY
if result=$(bash "$gesture" selected --myapp "$helper" window --wait '다음 화면' click 40 60 '내 계정'); then exit 1; fi
[[ "$result" = protected_window ]]
# ADB shell input must receive only numeric coordinates.
if bash "$gesture" selected tap '1;echo' 2 2>/dev/null; then exit 1; else [[ $? == 2 ]]; fi
