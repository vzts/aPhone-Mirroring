# Modules

Use this map to find an implementation and its tests. See
[Architecture](ARCHITECTURE.md) for lifetimes and [Wire protocols](PROTOCOL.md)
for byte layouts.

## Swift packages

Each package has its own `Package.swift`, `Sources` and `Tests` directories.

| Package | Direct package dependencies |
|---|---|
| [SharedModels](../Packages/SharedModels/Sources/SharedModels/) | None |
| [ADBKit](../Packages/ADBKit/Sources/ADBKit/) | SharedModels |
| [ScrcpyClient](../Packages/ScrcpyClient/Sources/ScrcpyClient/) | ADBKit, SharedModels |
| [MirrorEngine](../Packages/MirrorEngine/Sources/MirrorEngine/) | ScrcpyClient, SharedModels |
| [DeviceDiscovery](../Packages/DeviceDiscovery/Sources/DeviceDiscovery/) | ADBKit, SharedModels |
| [FusionEngine](../Packages/FusionEngine/Sources/FusionEngine/) | ADBKit, ScrcpyClient, MirrorEngine, SharedModels |

### SharedModels

- `Device` holds the transport serial, state and phone metadata.
- `FileProviderConfig` and `DeviceRoot` define domain identifiers, storage
  roots, path restrictions and Finder metadata filters.
- `AndroidPackage` validates package names. `AppRelease` and `AppVersion` parse
  release metadata and compare versions.
- `DroidMirroringError` describes errors and `withTimeout` bounds cancellable work.

### ADBKit

| Source | Responsibility |
|---|---|
| `ADBConnection`, `ADBClient`, `ADBServer` | Local server startup, TCP framing, transport selection, shell, forwarding and device tracking |
| `SyncProtocol`, `FileTransfer`, `SyncCache` | Sync v1, recursive batch transfers, progress, staged replacements and SQLite listing cache |
| `CommandRunner`, `ADBInstall`, `ADBWirelessClient` | Bounded subprocesses, APK/XAPK installation and adb pairing and connections |
| `DisplayInfo`, `PhoneNetwork`, `PhoneWakefulness`, `MediaVolume` | Parse Android state and control playback volume |
| `PhoneKeyboard`, `MacInputSession`, `PhoneTouch`, `ScreenAwake` | Keyboard handoff, input method sessions, physical touch and wake locks |
| `PhoneNotifications`, `PhoneNotificationWatcher` | Parse active notifications and observe changes |
| `TailscalePhone`, `UnannouncedConnector`, `ADBPortFinder`, `ARPTable` | Connection setup and recovery |

The optional `sync-smoke` executable exercises a live listing and download.
`notification-smoke` observes notifications on a selected test phone and
`wireless-smoke` is a separate wireless connection diagnostic.

### ScrcpyClient

- `ScrcpyServerLauncher` contains `ScrcpyOptions` and `ScrcpyServerVersion`.
  It owns the jar, reverse tunnel, shell output, socket handshake and cleanup.
- `SocketAcceptor` binds a loopback listener. `StreamFraming` handles exact
  reads, session flags, length checks and the shared `MediaFrame` representation.
- `VideoStream` and `AudioStream` read packets. `AudioCodec` validates codec IDs.
- `ControlMessage` encodes input, clipboard and display requests.
  `ControlSocketWriter` sends them. `DeviceMessageReader` parses clipboard,
  acknowledgement and UHID replies in `DeviceMessage.swift`.

The optional `scrcpy-smoke` executable verifies a live video session.

### MirrorEngine

| Source | Responsibility |
|---|---|
| `MirrorSession`, `MirrorLaunchPlan` | Session state transitions, detached receive tasks and fallback choices |
| `NALU`, `VTDecoder`, `KeyframeRecovery` | Annex B conversion, H.264/H.265 decoding and recovery from dropped reference frames |
| `MetalFrameRenderer` | Present NV12 pixel buffers and expose frame callbacks for capture |
| `AudioRenderer` | Opus, AAC, FLAC and raw audio playback through AVAudioEngine |
| `ScreenRecorder` | MP4 recording and `Screenshotter` PNG export |
| `MirrorPointerInput`, `KeyboardLanguageRelay`, `TwoSetKorean` | Gesture translation, language switching and Korean composition |

### DeviceDiscovery

`DeviceMonitor` publishes adb devices. `PhoneConnections` consolidates
transports. `WirelessBrowser` resolves Bonjour endpoints. `WirelessRescue`
handles reconnection of remembered wireless phones. `MobileReconnect`
coordinates mobile reconnect attempts. `GalaxyUSB` handles Samsung USB configuration.

### FusionEngine

`DesktopDisplay` computes the virtual display dimensions and density.
`FreeformActivator` captures and restores changed settings in an
`ActivationToken`. `FusionLauncher` creates a `FusionSession`, associates
the display ID with its own server and can launch a selected component on it.
`AppCatalog` lists installed user packages. The current UI exposes Desktop Mode.

## App

[aPhoneMirroringApp.swift](../App/aPhoneMirroringApp.swift) owns the app scene
graph and menus. `AppInfo` handles defaults migration and language selection.
`AgentDiscovery` manages optional local agent integration.

| Feature | [Scenes](../App/Scenes/) | [View models](../App/ViewModels/) |
|---|---|---|
| Windows and recovery | `MenuBarContent`, `ConnectionOverlay` | `SessionCoordinator`, `StreamRecovery` |
| Connections | `ConnectWindow`, `ConnectionSettings` | `PairingModel`, `PairingInput`, `MobileMirroring`, `PhoneNetworkProbe`, `GalaxyUSBSetup` |
| Mirror and Desktop Mode | `MirrorWindow`, `MirrorChrome`, `FusionAppWindow`, `VolumeRocker` | `WindowCapture` |
| Input | `MirrorEventView`, `MirrorKeyMap` | `ClipboardBridge`, `UHIDKeyboard` |
| Files and drops | `FilesWindow`, `MirrorDrop` | `FilesViewModel`, `FinderDomainCoordinator` |
| Preferences and notifications | `SettingsView` | `PhoneNotificationBridge` |
| Updates | `UpdateWindow` | `UpdateChecker` |

[Glass.swift](../App/DesignSystem/Glass.swift) provides shared visual styles.
[Resources](../App/Resources/) contains localization tables, icons, licenses
and the prebuilt components. Android sources and the scrcpy patch are in
[Helpers](../Helpers/).

## File Provider

[FileProviderExt](../Extensions/FileProviderExt/) ships as an embedded
extension. `FileProviderExtension` handles item requests and mutations,
`DirectoryEnumerator` lists folders, `DroidMirroringItem` adapts sync entries
and `ProviderRequests` handles completion and cancellation. Domain registration
is disabled. [Building](BUILDING.md) describes the outstanding signing work.

## Tests

`./scripts/check.sh` runs each package's tests and the hostless
[IntegrationTests](../Tests/). The test scheme compiles a subset of the
app and extension with a shared [loopback service](../Packages/ADBKit/Tests/ADBKitTests/FakeService.swift).
Use [Building](BUILDING.md#optional-device-and-audio-checks) for live checks.
