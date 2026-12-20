#!/usr/bin/env bash
# Install the pinned macOS platform-tools adb and its upstream NOTICE.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=versions.env
source "$SCRIPT_DIR/versions.env"
OUT="$(cd "$SCRIPT_DIR/.." && pwd)/App/Resources"
: "${PLATFORM_TOOLS_SHA256:?Pin the platform-tools archive in versions.env}"
: "${ADB_SHA256:?Pin the extracted adb executable in versions.env}"

if [[ -x "$OUT/adb" && -s "$OUT/Licenses/LICENSE-adb" ]] &&
   [[ "$(shasum -a 256 "$OUT/adb" | awk '{print $1}')" == "$ADB_SHA256" ]]; then
  echo "==> Verified adb r$PLATFORM_TOOLS_VERSION"
  exit 0
fi

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
cd "$work"
echo "==> Downloading platform-tools r$PLATFORM_TOOLS_VERSION"
curl --fail --location --progress-bar --output platform-tools.zip \
  "https://dl.google.com/android/repository/platform-tools_r${PLATFORM_TOOLS_VERSION}-darwin.zip"
echo "$PLATFORM_TOOLS_SHA256  platform-tools.zip" | shasum -a 256 -c -
unzip -q platform-tools.zip platform-tools/adb platform-tools/NOTICE.txt
echo "$ADB_SHA256  platform-tools/adb" | shasum -a 256 -c -
test -s platform-tools/NOTICE.txt
mkdir -p "$OUT/Licenses"
install -m 0644 platform-tools/NOTICE.txt "$OUT/Licenses/LICENSE-adb"
install -m 0755 platform-tools/adb "$OUT/adb"
