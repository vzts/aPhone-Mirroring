#!/bin/bash
# Send one gesture through the selected backend. The optional, one-way hint
# only animates the Mac mirror. No screen content or input text goes with it.
set -eu
usage() {
  echo "Usage: gesture.sh SERIAL [--myapp PHONE_PY TOKEN [--wait EXPECTED]] {tap X Y | swipe X Y END_X END_Y MS | click X Y MATCH}" >&2
  exit 2
}
[[ $# -ge 4 && -n "$1" ]] || usage
serial=$1
shift
if [[ "$1" == --myapp ]]; then
  [[ $# -ge 6 && -f "$2" && -n "$3" ]] || usage
  backend=(python3 "$2" -s "$serial" --on "$3")
  shift 3
  if [[ "$1" == --wait ]]; then
    [[ $# -ge 5 ]] || usage
    backend+=(--wait "$2")
    shift 2
  fi
else
  here=$(cd -P "$(dirname "$0")" && pwd)
  adb="$here/../adb"
  if [[ ! -x "$adb" ]]; then adb="$here/../../App/Resources/adb"; fi
  [[ -x "$adb" && "$1" != click ]] || usage
  backend=("$adb" -s "$serial" shell input)
fi

case "$1:$#" in
  tap:3|swipe:6) geometry=("${@:2}") ;;
  click:4)
    # X and Y are the center of the matched node, for display only.
    geometry=("$2" "$3")
    set -- click "$4"
    ;;
  *) usage ;;
esac
for number in "${geometry[@]}"; do
  [[ "$number" =~ ^[0-9]{1,5}$ ]] || usage
done

# Post in parallel with input. Never wait for the app, retry, or let a
# missing mirror change the command's result. Match only this ADB transport.
(
  key=$(printf %s "$serial" | /usr/bin/openssl dgst -sha256 -r)
  /usr/bin/osascript -l JavaScript -e '
    ObjC.import("Foundation")
    function run(args) {
      $.NSDistributedNotificationCenter.defaultCenter.postNotificationNameObjectUserInfoDeliverImmediately(
        "io.github.vzts.aphonemirroring.gesture", args[0], {geometry: args[1]}, true)
    }' "${key%% *}" "${geometry[*]}"
) </dev/null >/dev/null 2>&1 &
exec "${backend[@]}" "$@"
