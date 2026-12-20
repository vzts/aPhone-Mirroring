#!/usr/bin/env bash
# Reproduce the patched touch, wireless and cursor server from pinned scrcpy sources.
# A normal Mac build uses the checked-in jar and requires no Android SDK.
set -euo pipefail
root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "$root/scripts/versions.env"
export ANDROID_HOME="${ANDROID_HOME:-${ANDROID_SDK_ROOT:-$HOME/Library/Android/sdk}}"
export ANDROID_PLATFORM=36 ANDROID_BUILD_TOOLS=36.0.0
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

git -c advice.detachedHead=false clone --quiet --depth 1 --branch "v$SCRCPY_VERSION" \
  https://github.com/Genymobile/scrcpy.git "$work/source"
cd "$work/source"
[[ "$(git rev-parse HEAD)" == "$SCRCPY_COMMIT" ]] || { echo "Unexpected scrcpy source revision" >&2; exit 1; }
git apply "$root/Helpers/TimedTouch/controller.patch"
git apply "$root/Helpers/WirelessVideo/server.patch"
git apply "$root/Helpers/PhoneCursor/server.patch"
cp "$root/Helpers/PhoneCursor/PhoneCursor.java" server/src/main/java/com/genymobile/scrcpy/control/
mkdir -p "$work/output"
BUILD_DIR="$work/output" bash server/build_without_gradle.sh
artifact="$work/output/scrcpy-server"
echo "$SCRCPY_TIMED_SHA256  $artifact" | shasum -a 256 -c -
cp "$artifact" "$root/App/Resources/scrcpy-server-v$SCRCPY_VERSION.jar"
cp LICENSE "$root/App/Resources/Licenses/LICENSE-scrcpy"
ln -sf "scrcpy-server-v$SCRCPY_VERSION.jar" "$root/App/Resources/scrcpy-server.jar"
