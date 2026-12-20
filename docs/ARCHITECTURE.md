# Architecture

aPhone Mirroring uses a SwiftUI and AppKit macOS app, six local Swift packages
and the Android side of [scrcpy](https://github.com/Genymobile/scrcpy).
The Mac implements the [wire protocol](PROTOCOL.md) directly. The adb server
manages USB, Wi-Fi and authenticated transports.

```text
Connect window / menu bar / settings
            │
    SessionCoordinator ─── DeviceMonitor ─── WirelessBrowser
            │                    │
            ├── Files ───────────┤
            ├── Mirror ──────┐   │
            └── Desktop ─────┴─ ADBClient ── adb server on localhost:5037
                                 │                        │
                    scrcpy reverse tunnel        Android adb daemon
                                 │                        │
                    video / audio / control ──── scrcpy-server
```

## Targets and processes

[project.yml](../project.yml) generates these targets.

| Target | Responsibility |
|---|---|
| `aPhoneMirroring` | Owns all windows, session lifetimes, shared preferences and phone discovery |
| `FileProviderExt` | Embedded in `Contents/PlugIns`. Finder domain registration is disabled in both configurations |
| `IntegrationTests` | Hostless tests of selected app and extension code with loopback endpoints |

The app and extension declare `group.io.github.vzts.aphonemirroring.shared`.
Finder integration needs matching signing and provisioning plus explicit
domain coordination. The in-app file browser has no Finder dependency.

The app uses the bundled `adb` executable to start the local server and for
operations such as pairing and package installation. Timed touch input runs
in the patched Android server. Keep Screen On runs a small DEX helper. The
optional [Mac Input](../Helpers/MacInput/README.md) keyboard is installed
separately by the user.

## Session lifetime

`DeviceMonitor` listens to `host:track-devices-l`. It reads properties for
online devices and uses the Android ID to recognize a phone that has multiple
transports. A serial identifies a transport and can change on reconnect.
A Bonjour advertisement alone never authorizes automatic mirroring.

`SessionCoordinator` is main-actor isolated. It reserves a launch before
looking up the display, checks the window after suspension and waits for
the old session to close before launching a replacement. Pending keyboard,
mute and desktop setting restoration follow the phone across known transports.
Quitting waits for pending restores, file operations and recording finalization.

### Mirror

1. `DisplayInfo.preferred(in:)` ranks physical panels. The coordinator
   opens a window and prepares the phone keyboard.
2. `MirrorLaunchPlan` selects H.265 or H.264, audio and encoder fallbacks.
   Low data mode limits resolution, bitrate and FPS at the source.
3. `ScrcpyServerLauncher` uploads a session-specific jar, binds a listener on
   loopback, adds a reverse mapping and runs the server over an adb shell.
   It hands off the sockets after validating the initial video session.
   On Wi-Fi the bundled server can distribute successive frames over two
   to four [ADB streams](PROTOCOL.md#4-video) within the same reverse tunnel.
   The client reads in encoder order and compares arrival intervals with
   encoder timestamps. A bursty 60-sample window can add one stream. Three
   calm windows can retire one from video transmission.
4. `MirrorSession` starts independent media tasks. VideoToolbox decodes
   video into pixel buffers that `MetalFrameRenderer` presents. During
   wireless motion, the renderer uses the phone's timestamps to space out
   early frames by up to 8 ms when arrival intervals vary. Pointer input
   flushes the pending picture and caps this delay at 2 ms for 150 ms.
   The renderer keeps one pending picture and presents late frames
   immediately. Recording receives every decoded frame. Audio
   uses `AudioRenderer` and AVAudioEngine. The window can capture a PNG or
   record H.264 video through `WindowCapture`.
5. A new video session header triggers a panel check. When the encoder
   has already rotated on the same panel, the window keeps the stream.
   The fallback check runs every eight seconds on a single default panel
   and every second for unknown or multiple panels. A switch of physical
   panel restarts the stream. If the server rejects a panel, the default
   display remains selected until the layout changes or the user presses ⌘R.
6. An unrecoverable stream first retries with increasing delays. Both window
   types stop retrying after repeated failures and offer manual Retry.

### Input and clipboard

`MirrorEventView` translates keyboard, pointer and trackpad input.
`ControlSocketWriter` submits complete messages in input order.
Wireless sessions can use the return direction of all extra video
sockets for input. Both ends cycle through the sockets in the same order.
`DeviceMessageReader` consumes replies on the original control socket.

With clipboard sharing enabled, `ClipboardBridge` observes the main mirror's
Mac pasteboard every half second. Desktop windows send explicit paste commands.
Both receive phone copies. A pasteboard change made by a phone is excluded
from outbound polling in all windows. Turning sharing off stops polling while
the bridge continues draining server replies.

### Files

`FilesViewModel` can show a cached SQLite listing while refreshing over adb
sync. A newer request cancels the previous one. Sorting runs away from the
main actor. A transfer batch reuses one sync connection. Downloads move into
place only after successful receipt. Uploads over existing files stage the
replacement before moving it into place. Files and mirror-window drops share
the same transfer code.

### Desktop Mode

On Android 14 or later, `FreeformActivator` snapshots the relevant global
settings and changes only those that need it. `FusionLauncher` opens a
flexible virtual display. The server's own log identifies the new display.
`FusionAppWindowController` sends resize requests as the window changes and
holds a fixed size during recording.

Closing stops the server and releases the display. Restoration respects
subsequent changes made on the phone. Unconfirmed restores remain pending
for the same phone. The launcher also has a package-specific API, but the app
currently exposes a desktop managed by the phone's launcher.

## Concurrency

The project uses Swift 6 with complete concurrency checking. UI objects and
`MirrorSession` make state transitions on the main actor. Media tasks retain
the streams and decoders for their own launch. Decoder, render and recording
callbacks synchronize shared state. A stale callback cannot end a new stream.

Actors isolate adb connections, sync sessions, server launchers and the cache.
A sync session serves one ordered batch. Cancellation closes an in-flight
transport. Setup and request deadlines bound stalled peers, while sync bulk
operations time out on inactivity. Sessions join running tasks on shutdown.

See [Modules](MODULES.md) for source locations and [Building](BUILDING.md)
for verification commands.
