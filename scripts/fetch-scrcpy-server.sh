#!/usr/bin/env bash
# Keep the project's patched server when present. Use the pinned upstream
# release only when the server is missing or fails verification.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=versions.env
source "$SCRIPT_DIR/versions.env"
OUT="$(cd "$SCRIPT_DIR/.." && pwd)/App/Resources"
JAR="scrcpy-server-v${SCRCPY_VERSION}.jar"
: "${SCRCPY_SERVER_SHA256:?Pin the upstream server in versions.env}"
: "${SCRCPY_TIMED_SHA256:?Pin the patched server in versions.env}"

mkdir -p "$OUT/Licenses"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
cd "$work"
digest=""
if [[ -f "$OUT/$JAR" ]]; then
  digest="$(shasum -a 256 "$OUT/$JAR" | awk '{print $1}')"
fi
if [[ "$digest" != "$SCRCPY_TIMED_SHA256" && "$digest" != "$SCRCPY_SERVER_SHA256" ]]; then
  echo "==> Downloading scrcpy-server v$SCRCPY_VERSION"
  curl --fail --location --progress-bar --output server.jar \
    "https://github.com/Genymobile/scrcpy/releases/download/v${SCRCPY_VERSION}/scrcpy-server-v${SCRCPY_VERSION}"
  echo "$SCRCPY_SERVER_SHA256  server.jar" | shasum -a 256 -c -
fi

if [[ -f server.jar || ! -s "$OUT/Licenses/LICENSE-scrcpy" ]]; then
  curl --fail --silent --show-error --location --output LICENSE \
    "https://raw.githubusercontent.com/Genymobile/scrcpy/v${SCRCPY_VERSION}/LICENSE"
  test -s LICENSE
  install -m 0644 LICENSE "$OUT/Licenses/LICENSE-scrcpy"
fi
if [[ -f server.jar ]]; then
  install -m 0644 server.jar "$OUT/$JAR"
fi
if [[ "$(readlink "$OUT/scrcpy-server.jar" || true)" != "$JAR" ]]; then
  ln -sfn "$JAR" "$OUT/scrcpy-server.jar"
fi
echo "==> Verified scrcpy-server v$SCRCPY_VERSION"
