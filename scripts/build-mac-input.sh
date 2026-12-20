#!/bin/bash
set -euo pipefail
if (( $# > 1 )); then echo "usage: $0 [--check]" >&2; exit 2; fi
case "${1:-}" in
  ""|--check) ;;
  *) echo "usage: $0 [--check]" >&2; exit 2 ;;
esac
root="$(cd "$(dirname "$0")/.." && pwd)"
sdk="${ANDROID_HOME:-${ANDROID_SDK_ROOT:-$HOME/Library/Android/sdk}}"
tools="$sdk/build-tools/36.0.0"
android="$sdk/platforms/android-36/android.jar"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
cd "$root/Helpers/MacInput"
javac --release 11 -classpath "$android" -d "$work/classes" MacInput.java
"$tools/d8" --lib "$android" --min-api 29 --output "$work" "$work"/classes/io/github/vzts/aphone/input/*.class
"$tools/aapt" package -f -M AndroidManifest.xml -S res -I "$android" -F "$work/raw.apk"
cd "$work"
"$tools/aapt" add raw.apk classes.dex
"$tools/zipalign" -f 4 raw.apk aligned.apk
if [[ "${1:-}" == "--check" ]]; then
  bundle="$root/App/Resources/MacInput.apk"
  "$tools/apksigner" verify "$bundle"
  for entry in classes.dex AndroidManifest.xml resources.arsc res/xml/method.xml; do
    unzip -p aligned.apk "$entry" > generated
    unzip -p "$bundle" "$entry" > bundled
    cmp generated bundled
  done
  exit 0
fi
"$tools/apksigner" sign --ks "${APHONE_INPUT_KEYSTORE:?Set APHONE_INPUT_KEYSTORE}" --ks-pass env:APHONE_INPUT_PASSWORD --out MacInput.apk aligned.apk
"$tools/apksigner" verify MacInput.apk
cp MacInput.apk "$root/App/Resources/MacInput.apk"
