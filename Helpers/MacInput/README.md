# aPhone Mac Input

This optional Android 10+ input method receives composing text and edits from
the Mac over an ADB local socket. The Mac app does not install it automatically.
Installing the matching companion opts that phone into direct input for full
mirrors with **Show on-screen keyboard** turned off. Only install an input method
you trust. It handles sensitive text, including passwords.

When you touch the phone, the mirror switches back to your usual input method.
Android decides when to show it, for example when you tap a text field. Click
or type in the mirror to resume Mac Input. The mirror uses Android’s `getevent`
over ADB to detect the first contact on the touchscreen. Only a touch signal
leaves the phone. If the device blocks this, use **⌘K** in the mirror.

The companion requests no network or storage permissions. It does not query
the text in the editor, save keystrokes, use the clipboard or read screen images.
It reports editor availability and composition resets to the Mac. An input
session uses the existing authorized ADB transport. An unexpected disconnect
or a missed heartbeat triggers a switch back to the previous input method.
If recovery fails, use Android’s keyboard selector to pick your usual keyboard.

## Install or remove

Close the mirror first. Use the serial of the intended phone from `adb devices -l`.

```sh
adb -s "$serial" install -r App/Resources/MacInput.apk
```

To opt out, close the mirror, confirm your usual keyboard is selected, then
remove **aPhone Mac Input** from Android Settings or run the following command.

```sh
adb -s "$serial" uninstall io.github.vzts.aphone.input
```

## Build

Use JDK 17, Android SDK platform 36 and build tools 36.0.0. Set `ANDROID_HOME`.
Run `./scripts/build-mac-input.sh --check` to verify the bundled APK signature
and compare its contents to a local build. This check needs no signing key.

To replace the bundled APK, set
`APHONE_INPUT_KEYSTORE` and `APHONE_INPUT_PASSWORD` in the build environment.
Use a private signing keystore containing one key. Run `scripts/build-mac-input.sh`
and rebuild the Mac app. Install that same APK on the phone. The Mac checks
the installed package digest before switching input methods. Android requires
the original signing key for an in-place update.
