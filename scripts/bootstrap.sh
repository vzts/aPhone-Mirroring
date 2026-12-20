#!/usr/bin/env bash
# One-shot setup: fetch all bundled binaries + verify toolchain.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

echo "==> Checking toolchain"
xcodebuild -version >/dev/null || { echo "Select a full Xcode installation with xcode-select." >&2; exit 1; }
command -v swift >/dev/null      || { echo "swift not found in PATH"; exit 1; }
command -v xcodegen >/dev/null   || { echo "Install XcodeGen: brew install xcodegen" >&2; exit 1; }

bash "${SCRIPT_DIR}/fetch-scrcpy-server.sh"
bash "${SCRIPT_DIR}/fetch-adb.sh"

echo "==> Resolving SwiftPM packages"
for pkg in "${SCRIPT_DIR}/.."/Packages/*/; do
  [[ -f "$pkg/Package.swift" ]] || continue
  echo "    - $(basename "${pkg}")"
  (cd "${pkg}" && swift package resolve >/dev/null)
done

echo "==> Bootstrap complete."
