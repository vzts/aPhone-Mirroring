#!/bin/bash
set -euo pipefail
if (( $# > 1 )); then echo "usage: $0 [--check]" >&2; exit 2; fi
case "${1:-}" in
  ""|--check) ;;
  *) echo "usage: $0 [--check]" >&2; exit 2 ;;
esac
root="$(cd "$(dirname "$0")/.." && pwd)"
sdk="${ANDROID_HOME:-${ANDROID_SDK_ROOT:-$HOME/Library/Android/sdk}}"
android="$sdk/platforms/android-36/android.jar"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
javac --release 8 -g:none -classpath "$android" -d "$tmp" "$root/Helpers/KeepScreenOn/KeepScreenOn.java"
# The bundled dex was compiled with D8 9.3.16 from command-line tools.
d8="$sdk/cmdline-tools/latest/bin/d8"
[[ -x "$d8" ]] || d8="$(command -v d8)"
"$d8" --release --min-api 23 --lib "$android" --output "$tmp" "$tmp/io/github/vzts/aphone/KeepScreenOn.class"
bundle="$root/App/Resources/KeepScreenOn.dex"
if [[ "${1:-}" == "--check" ]]; then
  cmp "$tmp/classes.dex" "$bundle"
else
  cp "$tmp/classes.dex" "$bundle"
fi
