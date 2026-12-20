#!/usr/bin/env bash
# Local stand-in for CI: regenerate the project, run every package's tests and
# build the app. Run it before committing or releasing.
#
#   ./scripts/check.sh            package tests + Debug build
#   ./scripts/check.sh --release  also a universal Release build, checked the
#                                 way the release steps in CLAUDE.md require
#
# Logs go to build/check/. Exits non-zero if any step fails, after running
# them all, so one failure doesn't hide another.

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
LOGS="${ROOT}/build/check"
RELEASE=0

if (( $# > 1 )); then echo "usage: $0 [--release]" >&2; exit 2; fi
case "${1:-}" in
  --release) RELEASE=1 ;;
  "") ;;
  *) echo "usage: $0 [--release]" >&2; exit 2 ;;
esac

mkdir -p "${LOGS}" || exit 1
scratch="$(mktemp -d)" || exit 1
trap 'rm -rf "$scratch"' EXIT
failed=()

step() {
  local name="$1"; shift
  local log="${LOGS}/${name}.log"
  printf '==> %-28s' "${name}"
  local start=${SECONDS}
  if "$@" >"${log}" 2>&1; then
    printf 'ok   (%ss)\n' $((SECONDS - start))
  else
    printf 'FAIL (%ss) — %s\n' $((SECONDS - start)) "${log#"${ROOT}/"}"
    tail -n 15 "${log}" | sed 's/^/      /'
    failed+=("${name}")
  fi
}

cd "${ROOT}" || exit 1

verify_inputs() {
  # Compare source binaries to the pins before checking what Xcode copied.
  source scripts/versions.env || return 1
  local digest
  echo "$ADB_SHA256  App/Resources/adb" | shasum -a 256 -c - || return 1
  [[ "$(readlink App/Resources/scrcpy-server.jar)" == "scrcpy-server-v$SCRCPY_VERSION.jar" ]] || {
    echo "Unexpected scrcpy server symlink" >&2
    return 1
  }
  digest="$(shasum -a 256 App/Resources/scrcpy-server.jar | awk '{print $1}')" || return 1
  [[ "$digest" == "$SCRCPY_TIMED_SHA256" || "$digest" == "$SCRCPY_SERVER_SHA256" ]] || {
    echo "Unexpected scrcpy server digest" >&2
    return 1
  }
  grep -Fq "public static let current = \"$SCRCPY_VERSION\"" \
    Packages/ScrcpyClient/Sources/ScrcpyClient/ScrcpyServerLauncher.swift
}

verify_bundle() {
  local app="$1" resources="$1/Contents/Resources" file
  test -x "$resources/adb" || return 1
  for file in adb scrcpy-server.jar KeepScreenOn.dex MacInput.apk Licenses/{LICENSE-adb,LICENSE-scrcpy,NOTICE-scrcpy}; do
    cmp "App/Resources/$file" "$resources/$file" || return 1
  done
  cmp Agent/aphone-mirroring/SKILL.md "$resources/aphone-mirroring/SKILL.md" || return 1
  cmp Agent/aphone-mirroring/read-screen.sh "$resources/aphone-mirroring/read-screen.sh" || return 1
  cmp Agent/aphone-mirroring/gesture.sh "$resources/aphone-mirroring/gesture.sh" || return 1
  test -d "$app/Contents/PlugIns/FileProviderExt.appex"
}

verify_universal() {
  local app="$1" binary arch
  # Some lipo versions interpret a second architecture as a second input.
  for binary in "$app/Contents/MacOS/aPhone Mirroring" \
                "$app/Contents/PlugIns/FileProviderExt.appex/Contents/MacOS/FileProviderExt" \
                "$app/Contents/Resources/adb"; do
    lipo -archs "$binary" || return 1
    for arch in arm64 x86_64; do
      lipo "$binary" -verify_arch "$arch" || return 1
    done
  done
}

test_discovery() {
  swiftc -swift-version 6 -parse-as-library App/AgentDiscovery.swift scripts/test-agent-discovery.swift \
    -o "$scratch/discovery" && "$scratch/discovery" "$scratch/home" "$1"
}

step source-binaries verify_inputs
step screen-reader bash scripts/test-screen-reader.sh
step localized-strings python3 scripts/i18n/build.py --check
step xcodegen xcodegen generate

for pkg in "${ROOT}"/Packages/*/; do
  name="$(basename "${pkg}")"
  [[ -d "${pkg}/Tests" ]] || continue
  step "test-${name}" env -u APM_LIVE_DEVICE -u APM_LIVE_AUDIO swift test --package-path "${pkg}"
done

step build-debug xcodebuild -project aPhoneMirroring.xcodeproj -scheme aPhoneMirroring \
  -configuration Debug -destination "platform=macOS,arch=$(uname -m)" \
  -derivedDataPath build/dd build CODE_SIGNING_ALLOWED=NO

DEBUG_APP="build/dd/Build/Products/Debug/aPhone Mirroring.app"
step debug-resources verify_bundle "$DEBUG_APP"
step agent-discovery test_discovery "$DEBUG_APP"
step integration xcodebuild -project aPhoneMirroring.xcodeproj -scheme IntegrationTests \
  -configuration Debug -destination "platform=macOS,arch=$(uname -m)" \
  -derivedDataPath build/dd test CODE_SIGNING_ALLOWED=NO

if (( RELEASE )); then
  APP="build/rel/Build/Products/Release/aPhone Mirroring.app"
  BIN="${APP}/Contents/MacOS/aPhone Mirroring"
  step build-release xcodebuild -project aPhoneMirroring.xcodeproj -scheme aPhoneMirroring \
    -configuration Release -destination 'generic/platform=macOS' \
    -derivedDataPath build/rel build CODE_SIGNING_ALLOWED=NO ONLY_ACTIVE_ARCH=NO
  step release-resources verify_bundle "$APP"
  step release-universal verify_universal "$APP"
  step release-no-debug-screens bash -c 'LC_ALL=C grep -aq DMDebugShow "$1"; [[ $? == 1 ]]' _ "$BIN"
  step release-signature bash -c 'codesign --force --deep --sign - "$1" && codesign --verify --deep --strict "$1"' _ "${APP}"
fi

echo
if (( ${#failed[@]} )); then
  echo "Failed: ${failed[*]}"
  exit 1
fi
echo "All checks passed."
