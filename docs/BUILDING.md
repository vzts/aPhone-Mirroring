# Building

Use Xcode 26 or later with the macOS 26 SDK, XcodeGen and Python 3.
The app targets macOS 15 or later. App and package sources use Swift 6.
Edit [project.yml](../project.yml) for target, resource, signing or entitlement
changes. The generated project is ignored by Git.

## First-time setup

Run these commands at the repository root.

```sh
brew install xcodegen
./scripts/bootstrap.sh
xcodegen generate
open aPhoneMirroring.xcodeproj
```

Bootstrap verifies the checked-in adb and scrcpy server against
[versions.env](../scripts/versions.env), checks the toolchain and resolves
the six local Swift packages. Valid copies are reused. A missing or damaged
server is replaced by the pinned upstream release, which uses arrival time
for touch events. The checked-in patched server preserves event timing.
The adb fetcher verifies both the platform-tools archive and extracted adb.

## Local checks

```sh
./scripts/check.sh
./scripts/check.sh --release
```

Both runs verify the pinned adb and scrcpy binaries and localization files,
regenerate the Xcode project,
run Swift package tests, build Debug, compare bundled resources, test agent
registration in a temporary home and run the hostless `IntegrationTests`
scheme. Tests use local fixtures without starting the app or connecting to
a phone. The three opt-in audio tests are skipped in these runs. Each step
writes its own log under `build/check/`.

`--release` also builds the universal app, checks arm64 and x86_64 in the app,
File Provider extension and adb, checks for debug-only screens and verifies an
ad-hoc signature. The result is `build/rel/Build/Products/Release/aPhone Mirroring.app`.
The script leaves installed applications alone. For packaging see
[the release checklist](../CLAUDE.md#release).

For a single package or integration test run, use the following commands.

```sh
swift test --package-path Packages/ADBKit --filter DisplayInfoTests

xcodegen generate
xcodebuild -project aPhoneMirroring.xcodeproj -scheme IntegrationTests \
  -configuration Debug -destination "platform=macOS,arch=$(uname -m)" \
  -derivedDataPath build/dd test CODE_SIGNING_ALLOWED=NO
```

## Debug app

Select `aPhoneMirroring` in Xcode or build locally and sign the result ad hoc.

```sh
xcodebuild -project aPhoneMirroring.xcodeproj -scheme aPhoneMirroring \
  -configuration Debug -destination "platform=macOS,arch=$(uname -m)" \
  -derivedDataPath build/dd build CODE_SIGNING_ALLOWED=NO
APP="build/dd/Build/Products/Debug/aPhone Mirroring.app"
codesign --force --deep --sign - "$APP"
codesign --verify --deep --strict "$APP"
```

The bundle includes `FileProviderExt.appex`. Finder domain registration is
disabled in Debug and Release. The in-app Files window works independently.
Testing Finder requires matching signing identities, provisioning and app group
entitlements, plus explicitly wiring `FinderDomainCoordinator.start(monitor:)`
and its async `stop()` into the app lifecycle. The hostless tests use a fake
registration service.

## Android components

A normal Mac build uses the files in `App/Resources/`. To check the Android
helpers locally, set `ANDROID_HOME` to an SDK with Android platform 36 and
Build Tools 36.0.0, and use JDK 17.

```sh
./scripts/build-keep-screen-on.sh --check
./scripts/build-mac-input.sh --check
```

The first command compares the compiled DEX byte for byte. The checked-in
DEX uses D8 9.3.16 from command-line tools. The script checks
`$ANDROID_HOME/cmdline-tools/latest/bin/d8` and then `PATH`. The second
command verifies the bundled APK signature and compares the DEX, manifest and
resources with a fresh build. Neither check needs a signing key or a phone.

To regenerate the wake-lock helper, omit `--check`. For APK signing and manual
installation, see [Mac Input](../Helpers/MacInput/README.md). To reproduce the
bundled server, `./scripts/build-scrcpy-server.sh` downloads the pinned source,
checks the commit, applies the [touch](../Helpers/TimedTouch/controller.patch),
[wireless](../Helpers/WirelessVideo/server.patch) and [cursor](../Helpers/PhoneCursor/server.patch)
patches, and copies [PhoneCursor.java](../Helpers/PhoneCursor/PhoneCursor.java)
into the control package. It verifies the generated jar before replacing the bundled copy.

## Optional device and audio checks

Use an authorized test phone. Select the intended serial explicitly from
`App/Resources/adb devices -l`. The examples below expect `serial` to be set.

```sh
swift run --package-path Packages/ADBKit sync-smoke "$serial"
swift run --package-path Packages/ScrcpyClient scrcpy-smoke \
  "$PWD/App/Resources/scrcpy-server.jar" "$PWD/App/Resources/adb" "$serial"
```

`sync-smoke` lists `/sdcard` and, if available, downloads one regular file
of at most 5 MiB into temporary storage. `scrcpy-smoke` starts a video-only
session and checks five packets including codec configuration within ten
seconds. Both reject ambiguous or unavailable device selections.

`swift run --package-path Packages/ADBKit notification-smoke "$serial"`
requires an explicit online serial and reports notification changes until
interrupted. This diagnostic prints notification content. Use a test phone
with non-sensitive data and keep the output private.

The following tests change real audio settings. Run them separately on
test equipment. The phone test expects a steady capturable tone playing
at a known, nonzero media volume. It measures the effect of zero volume
and stream mute, then checks restoration. The Mac test temporarily changes
the default output or its sample rate and checks restoration.

```sh
APM_LIVE_DEVICE="$serial" APM_SCRCPY_JAR="$PWD/App/Resources/scrcpy-server.jar" \
  swift test --package-path Packages/FusionEngine --filter AudioCaptureLiveTests
APM_LIVE_AUDIO=1 swift test --package-path Packages/MirrorEngine --filter AudioOutputLiveTests
```

## Checking the physical cursor

Use an unlocked test phone and a disposable test view that counts touch
events. Select the serial explicitly. Start with an empty counter and
record a device timestamp before moving the pointer into the mirror.

```sh
adb=App/Resources/adb
"$adb" devices -l
start=$("$adb" -s "$serial" shell "date '+%m-%d %H:%M:%S.000'" | tr -d '\r')
```

Check USB and Wi-Fi, including a downscaled stream. Perform taps and
drags in the test view. While the cursor is visible, inspect its window
and tap inside the painted part of the cursor on the test phone. Confirm
each gesture reaches the view once, with matching down and up events
and no cancellations. A screenshot alone cannot verify touch delivery.

```sh
"$adb" -s "$serial" shell 'dumpsys input | grep "aPhone Mirroring Cursor"'
"$adb" -s "$serial" shell "logcat -d -T '$start' InputDispatcher:W '*:S' | grep 'aPhone Mirroring Cursor'"
```

Expect a single layer with `NO_INPUT_CHANNEL`, `NOT_FOCUSABLE`,
`NOT_TOUCHABLE`, `USE_OPACITY` and an empty touchable region. There must
be no secondary `[BBQ]` cursor layer and no untrusted touch drops. Verify
the layer hides on exit and disappears on disconnect. Leave device touch
protections and overlay permissions unchanged.

## Frame timing

Quit the running app. Start the log stream in one terminal and launch a
fresh instance in another.

```sh
/usr/bin/log stream --level info --predicate 'subsystem == "io.github.vzts.aphonemirroring" AND category == "frames"'
```

```sh
APHONE_FRAME_STATS=1 "/Applications/aPhone Mirroring.app/Contents/MacOS/aPhone Mirroring"
```

During motion, each 120-sample Mac summary reports the median, 95th percentile
and maximum in milliseconds. Arrival jitter compares consecutive arrival gaps
with the corresponding phone timestamp gaps. It cannot measure absolute network
delay. Compare it with decode time, decode-to-presentation time and presentation
gaps. Android reports mean frame age at encoder output and socket write time in
microseconds when timing data is valid. The frame logger records timing and lane
counts only. Launch normally to leave these diagnostics off.

## Generated assets and cleanup

Edit the ordered keys and translations in `scripts/i18n/` together, then run
`python3 scripts/i18n/build.py`. Add `--check` to verify without writing.
`swift scripts/generate-icon.swift` regenerates the app icon and manifest
in `App/Resources/Assets.xcassets/AppIcon.appiconset/`.

| Command | Removes |
|---|---|
| `./scripts/clean.sh --light` | Package `.build` directories |
| `./scripts/clean.sh` | The above plus `build/dd` and `build/rel` |
| `./scripts/clean.sh --all` | The above plus the generated Xcode project |

All modes preserve checked-in binaries, licenses and other projects' build data.
