# Troubleshooting

For normal setup, shortcuts and connection options, see [Using aPhone
Mirroring](SETUP.md). For build commands and live checks, see [Building](BUILDING.md).

## Bonjour returns no devices

Check **System Settings › Privacy & Security › Local Network** on the Mac.
Check that both devices use the same Wi-Fi and that the network allows
devices to reach one another. Guest networks can isolate clients. Open
**Developer options › Wireless debugging** on the phone. The pairing
service may only appear while its pairing dialog is open.

`WirelessBrowser` distinguishes `_adb._tcp`, `_adb-tls-connect._tcp` and
`_adb-tls-pairing._tcp`. A pairing port can differ from the address and
port on the main Wireless debugging screen. Enter the latter for a manual
connection. A successful pairing can precede a connection by several seconds.

## Paired, but the phone never shows up over Wi-Fi

### A phone paired over Wi-Fi doesn't reconnect

<img src="images/wireless-reconnect.png" alt="The Connect window while reconnecting, with the Retry now and Pair with a QR code buttons" width="300">

- After the first pairing, only Wireless debugging needs to stay on, with the
  phone on the same Wi-Fi. The app first checks the new address the paired
  phone announces. If none shows up, it checks that the device at the phone's
  previous IP has the same MAC address, then tries the port it last connected
  on. **Retry now** in the Connect window tries again without waiting for the
  next attempt.
- Some Galaxy phones turn off USB file transfer when they lock, which stops
  wireless debugging too. Unlock the phone, unplug the cable, and set
  **Developer options › Default USB configuration** to **Charging phone only**.
  If you cancelled the app's offer to change it, choose
  **Use Charging phone only** (**Use Charge only** in 2.4.0) from the phone's
  menu in the menu bar. If the phone already refuses connections, turn Wireless
  debugging off and on once.
- After an update, the previous adb server can keep running. The phone
  may appear in the app while pairing and reconnection both fail. At startup,
  the app checks whether its bundled server is older or still running from a
  replaced file with the same version. It restarts the server only if there
  are no listed devices or connected clients. It leaves other installations
  and custom servers alone. If another tool was using the old server, finish
  that session and reopen aPhone Mirroring. If macOS asks for local network
  access, allow it for both the app and adb.

## adb server not running

The default host endpoint is `127.0.0.1:5037`. The app starts the bundled
server when monitoring begins. From a source checkout, check the locally
bundled server and listed devices with these commands.

```sh
App/Resources/adb start-server
App/Resources/adb devices -l
```

If a device is unauthorized, unlock the intended phone and review its USB
debugging prompt. A smoke test needs exactly one online transport or an
explicit online serial. See the [smoke test commands](BUILDING.md#optional-device-and-audio-checks).

## scrcpy fails before the first picture

- Keep the phone's error message from the alert. A video encoder error and a
  missing display require different retries. The server must match the version
  in `scripts/versions.env` and `ScrcpyServerVersion.current`.
- For `NumberFormatException`, check the session ID. The server parses the
  hexadecimal value as a signed Java integer. Keep its high bit clear.
- For a bad session header, check the [video layout](PROTOCOL.md#4-video).
  The reverse tunnel has no dummy byte. Initial metadata occupies 80 bytes
  including the first session packet. Further size changes use 12 bytes.
- For `SocketAcceptor` errors, keep `requiredInterfaceType = .loopback` and
  pass the port to `NWListener(using:on:)`. Wait for the bound port before
  installing the reverse mapping.

## Mirror window doesn't change shape on fold/unfold

Try **⌘R**. The coordinator checks the panel on video session changes.
It also checks every second for known foldables and every eight seconds
when the only panel seen so far is the default display.
`DisplayInfo` reads a small `cmd display get-displays` summary before
falling back to filtered window and display dumps. Collect the display ID,
dimensions, state, type and rotation if the selected panel looks wrong.
A full display dump can be very large. The filtered queries avoid requesting
hundreds of kilobytes for each poll.

When a reported panel is missing at launch, the coordinator retries on the
default display. It keeps that choice until a layout change or a manual refresh.

## Desktop Mode cannot start or leaves a display behind

Desktop Mode needs Android 14 or later and permission to change the device's
freeform settings. The server reports its own virtual display ID. Resizing
pauses during recording.

Close the window, keep the phone connected and let the app finish cleanup.
If the connection dropped mid-cleanup, reconnect the same phone. The app
retries outstanding setting restores. Cleanup is scoped to the session.
Avoid killing every scrcpy process, which would disconnect other clients.
**Settings › Advanced › Remove Leftover Mirroring Files** handles leftover
files. Removing a jar does not close a running virtual display.

## Phone keyboard does not appear

While mirroring, press **⌘K** to enable the on-screen keyboard and tap a
text field again. When the mirror closes normally, the app restores the
phone’s previous setting. If the phone disconnected unexpectedly, reconnect
and close the mirror while the phone is online. Check the phone’s physical
keyboard settings if another Bluetooth or USB keyboard is still connected.

See [Mac Input](../Helpers/MacInput/README.md) to check the optional keyboard
or restore your usual one manually.

## Sound stops or an audio buffer assertion fires

Check the selected sound output and low data mode. The latter disables audio.
In a local build, inspect `AudioRenderer` if the output format changes.
A non-interleaved stereo buffer list needs space for two `AudioBuffer`
entries. A single stack-allocated `AudioBufferList` only has room for one.
The renderer allocates the list and reuses scratch storage.

## Finder domain registration fails with -2001 or -2014

Use the in-app Files window. The embedded extension has no active domain
registration in Debug or Release. A build intended for Finder integration
needs matching signing, provisioning, App Group entitlements and coordinator
lifecycle wiring. See [Building](BUILDING.md#debug-app).

## Tests fail or appear to hang

`./scripts/check.sh` writes a separate log for each step to `build/check/`.
Run a failing case alone with `swift test --package-path Packages/<Name> --filter <TestName>`.
Default tests use loopback services. Check the local helper's socket lifetime
and cancellation path if the test is waiting for a reply. These tests do
not require a phone, a system adb server or changes to system sound settings.

## Signature verification fails

A rebuilt executable or changed bundle resource invalidates its signature.
Run `./scripts/check.sh --release` to build and verify a fresh local ad-hoc
signature. For the published DMG, see [installation](../README.md#install).

## Collect diagnostic logs

Use Console.app and search for `subsystem:io.github.vzts.aphonemirroring`
or run the command below. Logs for a failed build are separate from app logs.

```sh
log show --predicate 'subsystem == "io.github.vzts.aphonemirroring"' --last 10m
```

Before sharing a report, remove phone identifiers, pairing codes, addresses,
notification content and personal file paths.
