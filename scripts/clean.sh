#!/usr/bin/env bash
# Wipe regenerable build artifacts for aPhone Mirroring.
#
#   ./scripts/clean.sh           SPM .build/ + project DerivedData (default)
#   ./scripts/clean.sh --light   SPM .build/ only (fastest; leaves Xcode cache)
#   ./scripts/clean.sh --all     also remove the XcodeGen project
#
# All modes preserve the tracked binaries and license files.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"

if (( $# > 1 )); then echo "usage: $0 [--light|--default|--all]" >&2; exit 2; fi
MODE="${1:-default}"

case "${MODE}" in
  --light|--default|--all|default) ;;
  -h|--help)
    sed -n '2,8p' "${BASH_SOURCE[0]}"
    exit 0
    ;;
  *)
    echo "unknown mode: ${MODE}"
    exit 2
    ;;
esac

echo "==> SwiftPM build directories"
for package in "$ROOT"/Packages/*; do
  [[ -f "$package/Package.swift" && ! -L "$package" ]] || continue
  rm -rf "$package/.build"
done

if [[ "$MODE" != "--light" ]]; then
  echo "==> Project Xcode builds"
  rm -rf "$ROOT/build/dd" "$ROOT/build/rel"
fi

if [[ "$MODE" == "--all" ]]; then
  echo "==> Generated project (run xcodegen generate to recreate it)"
  rm -rf "$ROOT/aPhoneMirroring.xcodeproj"
fi
