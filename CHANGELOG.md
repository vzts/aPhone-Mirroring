# Changelog

All notable changes to aPhone Mirroring (formerly DroidMirroring) will be documented in this file.

## [Unreleased]

## [v3.1.3] - 2026-12-22

### Changed
- **Save data on cellular only (no audio)** is now on by default. A choice you already made in **Settings › Connection** is kept.
- Setting up Tailscale on a second Mac reuses the phone’s existing TCP debugging port (61000–65535) without closing it.
- With automatic mirroring on, aPhone Mirroring keeps Tailscale connected alongside USB or Wi-Fi so you can switch between Wi-Fi and mobile data.
- If Tailscale is unavailable and no local connection remains, the app reconnects on the same Wi-Fi using the saved port advertised over mDNS. It checks the phone’s Android ID before keeping the connection.
- After a phone restart, reconnecting over USB or wireless debugging automatically reopens the saved TCP port if it has closed.

## [v3.1.2] - 2026-12-21

### Fixed
- Android could reject taps and drags or warn about `[BBQ] aPhone Mirroring Cursor` in 3.1.1. Update the Mac app and reconnect the phone. No Android security setting needs to change.
- The phone draws one translucent pointer beside the touch point. It reuses the same image while moving and pressing, with no extra cursor layer over the target.
- The physical pointer requires a compatible Android 13+ device. On Android 11 and 12, or when the phone cannot provide the required input policy, the pointer stays on the Mac. Mirroring and phone control remain available.

## [v3.1.1] - 2026-12-21

### Fixed
- The mint cursor now follows the Mac pointer on the **physical phone screen** as well as in the main mirror. On compatible Android 11+ phones this works over USB and Wi-Fi without installing MyApp or granting extra permissions.
- The phone reuses the existing input coordinates during movement and draws the pointer separately from input handling. A visual hint never repeats a tap or swipe.
- The cursor hides on the phone when you leave the mirror, switch windows, disconnect or pause for about 2.4 seconds. Turn it off under **Settings › Mirroring › Use custom cursor**. Desktop Mode keeps its pointer on the Mac.

## [v3.1.0] - 2026-12-21

### Added
- A mint cursor follows your mouse or trackpad in the mirror and Desktop Mode, with a ripple on clicks and a short trail on drags. Toggle it in **Settings › Mirroring › Use custom cursor**.
- The main mirror can also show taps and swipes sent through the bundled agent skill. The cursor respects the Mac’s Reduce Motion setting.

### Changed
- The default video settings are 4 Mbps and up to 60 fps at native resolution.
- Wireless video adjusts between two and four ADB streams as frame timing changes. The Mac reduces buffering during scrolling and dragging.
- Rotating the phone keeps the current stream when the encoder has already adjusted to the same display.
- Mirroring and phone control work with ADB alone. The agent can optionally read the screen through an existing MyApp quick control service.
- Frame timing diagnostics are available on request with `APHONE_FRAME_STATS=1`.

### Fixed
- Returning to the Mac after typing on the phone hides the Android keyboard when requested and keeps the first tap in order.
- Automated text input preserves Korean and other Unicode text.
- Wireless mirroring can start on a single video stream if the extra connections are unavailable. A failed connection to a second phone no longer blocks the first mirror.

## [v3.0.0] - 2026-12-21

### Added
- **Drop files on the mirror.** APKs install. Other files go to the phone’s Download folder and show up in the gallery right away.
- **Phone volume buttons on the bezel** when **Play sound on** is **Phone speakers / Bluetooth**. Hover to enlarge them, hold to repeat, or press **⌥⌘↑** and **⌥⌘↓**.
- **Pinch to zoom** with two fingers on the trackpad.
- **Keyboard controls.** While you type on the Mac, the phone’s on-screen keyboard stays hidden. Tap a text field on the phone to bring back your usual keyboard. Click or type in the mirror to switch back. Press **⌘K** to keep the on-screen keyboard enabled and **⌘L** to switch the phone’s input language. An optional [Mac Input companion](Helpers/MacInput/README.md) composes Korean on the Mac.

### Changed
- Files asks before deleting items. A batch transfer reuses one connection, and large folder listings use buffered reads.
- Video settings offer H.265 and H.264. Older AV1 preferences use H.265.
- **Desktop Mode fits the window.** The Android desktop takes the window’s size with text close to the Mac’s, and resizes with the window. Right-click opens an app’s context menu, and typing no longer drops or swaps letters.
- **Drags and flicks keep their speed over Wi-Fi.** The bundled scrcpy server keeps each touch’s timing, and trackpad scrolling follows macOS momentum.
- **A key press wakes a sleeping phone,** like a click.

### Fixed
- A recording starts with the picture already on screen, including when the screen is still. Recording can continue when a replacement video stream resets its clock.
- A burst of delayed audio no longer leaves a long queue playing behind the picture.
- An interrupted download preserves the previous file. A failed upload over an existing file leaves the original in place.
- Desktop Mode receives clipboard copies when sharing is enabled. A phone copy is no longer sent automatically to a second phone.
- A foldable that reports an unavailable panel can keep using the default display until its layout changes.
- A failed or cancelled Desktop Mode launch restores the settings it changed. Reconnecting retries outstanding restores for the same phone.
- **A frozen mirror recovers by itself.** After a decoding error the picture resumes within about a second. If the phone’s server stops, the same window reconnects and offers **Retry now** if it can’t.
- Sound follows a change of Mac output device or format.
- On Android 16, **Mute** now mutes the phone, and **Mac speakers** no longer changes the phone’s volume.
- A screen timeout you chose, such as 30 minutes, is no longer reset. Settings the app restores for a wireless phone survive reconnects.
- A rotated mirror stays on screen. A launch that fails says so in about a second instead of waiting 10 seconds per attempt.
- Closing Desktop Mode while it opens leaves nothing behind on the phone.
- Closing a mirror no longer sends the phone a malformed keyboard command.

## [v2.5.0] - 2026-12-20

### Added
- **Mirror over mobile data with Tailscale.** Set up one phone in **Settings › Connection** while connected over USB or Wi-Fi. The app verifies the saved phone before reconnecting. Choose **Save data on cellular only (no audio)** to limit video to 96 kbps, 10 fps and a 1280-pixel long edge on cellular.
- **Wake a sleeping phone with a click** or turn on **Device › Prevent sleep while mirroring**. You can still lock the phone manually.
- **Use a connected Android phone with Codex or Claude Code.** On launch from Applications, the app links its bundled `aphone-mirroring` skill into `~/.agents/skills` and, if Claude Code is installed, `~/.claude/skills`. Existing skills are preserved. Remove the links to opt out. Screen content shared with an agent may reach its AI provider.

### Changed
- **Start mirroring when a phone connects** moved to **Settings › Connection**. Pairing errors now explain when to check the network or restart Wireless debugging.

### Fixed
- Opus audio now continues after silence. Finishing a recording no longer clears the next recording, and dropping several files at once is more reliable.
- After an app update, an idle copy of the old bundled adb server can restart without interrupting other clients or connected devices.

**When you finish using Tailscale, choose Settings › Connection › Turn off TCP debugging.** The port stays open after you quit and can be reachable outside the encrypted tunnel. Use trusted networks. Mobile data charges may apply.

## [v2.4.1] - 2026-12-16

### Fixed
- **Galaxy setup steps now match the phone's menus.** The app's instructions
  use the names a Galaxy shows: **Charging phone only** in
  **Default USB configuration**, and **Transferring files / Android Auto**
  for cable transfers. The button that changes this setting is now
  **Use Charging phone only**.

## [v2.4.0] - 2026-12-15

### Fixed
- **Paired phones reconnect faster over Wi-Fi.** The app checks the address
  your phone announces and remembers the last working address and port. It
  also looks again when your Mac wakes up or changes networks.
- If the adb server stops, the app restarts it. If the same phone connects in
  more than one way, the app opens just one Mirror window.

### Changed
- The Connect window now shows when the app is trying to reconnect. Choose
  **Retry now** to try again right away, or **Pair with a QR code** to add
  another phone.
- **USB debugging can stay off for Wi-Fi mirroring.** On some Galaxy phones,
  locking the screen interrupts wireless debugging. If your USB settings could
  cause this, the app asks before changing **Default USB configuration** to
  **Charging phone only**. To transfer files later, plug in the cable and
  select **Transferring files / Android Auto**.
- The app now bundles adb from [Android SDK Platform-Tools 37.0.4
  Canary](https://developer.android.com/tools/releases/platform-tools). This
  fixes a macOS 27.2 issue that could prevent reconnection after quitting the
  app. If macOS asks, allow local network access for both aPhone Mirroring and
  adb.

## [v2.3.0] - 2026-12-09

### Fixed
- Pairing no longer ends with "No wireless ADB service found on this
  network" when the phone pairs but doesn't announce where to connect.
  Android 16 can fail to the first time Wireless debugging is turned on
  after the phone starts. The app now finds the phone's wireless debugging
  port itself and connects, usually within a few seconds.
- A phone paired before that comes back on Wi-Fi without announcing itself
  is now found while the Connect window is open, as long as the same phone
  (the same Wi-Fi hardware address) is at the address it last used.

### Changed
- The connect steps now ask for USB debugging too. On Galaxy phones,
  locking the screen stops wireless debugging; with USB debugging on it
  comes back on its own, without it it stays off until Wireless debugging
  is turned off and on again.
- When a phone mirrored over Wi-Fi drops off, the Connect window says so
  and what to do: unlock the phone, and if it doesn't reconnect in a few
  seconds, turn Wireless debugging off and on again.
- When the phone takes no connection at all, the app says to turn Wireless
  debugging off and on, and connects as soon as the phone announces itself.

## [v2.2.2] - 2026-11-06

### Fixed
- The connect steps now say where Build number is on Samsung phones
  (About phone › Software information) instead of an unclear "open
  Software information first".

## [v2.2.1] - 2026-11-06

### Changed
- No more asking whether to check for updates. The app checks quietly
  and shows a window only when a new version is out; tick "Don't tell me
  about new versions" there to stop it (Settings › Advanced turns it back
  on).

## [v2.2.0] - 2026-11-06

### Added
- Update notices. On its second launch the app asks whether to check
  GitHub for a new version once a day; when one is out, it says what
  changed since your version and opens the download. Check for Updates…
  checks any time, and Settings › Advanced › Updates turns the daily
  check off. A scheduled check never pulls the app in front of what
  you're doing: it waits until you're in the app, and the menu bar menu
  offers the update meanwhile.

## [v2.1.1] - 2026-11-06

### Fixed
- Phones that can only encode H.265 in software (and the Android
  emulator) mirrored at a fraction of their screen, small and blurry.
  They now switch to H.264 and mirror at full size.
- After a phone reconnected, the first notification from an app without
  a launcher icon could arrive a few seconds late.

## [v2.1.0] - 2026-11-06

### Added
- Phone notifications in Notification Center. Turn on Settings › General ›
  Show phone notifications on this Mac: a connected phone's new
  notifications appear with the sender, the app and the message; updates
  replace them, dismissing one on the phone removes it from the Mac, and
  clicking one opens its app on the phone. Silent and ongoing
  notifications, and what Do Not Disturb holds back, stay on the phone.
  Nothing is installed on the phone, and notifications stay on the Mac.

## [v2.0.6] - 2026-11-06

### Fixed
- A phone that only mirrors with Android's software encoder now has
  sound from the first session, not only after a relaunch.

### Changed
- The USB screen also suggests restarting the phone and turning USB
  debugging off and on when the phone never asks to allow the Mac.

## [v2.0.5] - 2026-11-06

### Fixed
- Dragging to scroll no longer throws the list to its end. Lists now
  coast as far as the flick carries them, and stay put when you stop
  before letting go, as with a finger.
- When mirroring can't start, the alert now includes the phone's own
  reason instead of only "short read on video socket".
- Phones whose video encoder won't start fall back to Android's software
  encoder, and a display the phone doesn't have falls back to its main
  display.

### Changed
- The Connect window explains how to turn on Developer options
  (including where Build number is on Samsung), Wireless debugging, and
  USB debugging.
- The USB screen says what to try when the phone never asks to allow
  the Mac, prompts you to tap Allow while the phone is waiting, and
  carries on once you do.

## [v2.0.4] - 2026-11-03

### Fixed
- Cmd-V pastes into the phone. The Mac's editing shortcuts (Cmd-X, Cmd-C,
  Cmd-V, Cmd-A, Cmd-Z, Shift-Cmd-Z) and the Edit menu now work in the mirror
  window; what you copy on the phone comes back to the Mac when clipboard
  sharing is on.
- Command shortcuts the app doesn't use no longer reach the phone, where they
  could set off Android system shortcuts such as opening Settings.

## [v2.0.3] - 2026-11-03

### Fixed
- A phone connected more than one way (USB and Wi-Fi, or by IP address and
  over wireless debugging) is listed and mirrored once instead of once per
  connection.
- Dragging a window in Desktop Mode no longer throws it past where you let go.
- After pairing, the Connect window says what actually happens: a phone that's
  already mirrored is brought forward, a closed mirror opens again, and it no
  longer promises a mirror when "Start mirroring when a phone connects" is off.
- Connecting by IP address to a port that's no longer open now says the phone
  can't be reached, instead of asking you to keep a pairing screen open.

## [v2.0.2] - 2026-11-03

### Fixed
- The phone's on-screen keyboard now appears while mirroring, so you can
  type on the phone itself. The phone's setting is put back when the mirror
  ends.
- Closing a mirror or Desktop Mode window with the close button now ends the
  session on the phone: the phone sleeps normally again and Desktop Mode's
  virtual display goes away.
- A Wi-Fi blip while connecting no longer leaves a "Couldn't start mirroring"
  alert that blocks auto-mirroring; the mirror reopens when the phone is back.
- The no-audio and H.264 fallbacks now also apply when the mirror restarts
  after a settings or display change.
- The mirror no longer restarts right after it opens because it mistook its
  own virtual display for a new phone screen.
- Desktop Mode and Files windows show the phone's name instead of its model.

## [v2.0.1] - 2026-11-03

### Changed
- Record and Rotate are now title-bar buttons next to Screenshot.
- Back / Home / Recents are hidden by default; show them from More or the
  View menu.
- New shortcuts: Cmd-R rotates the screen, Cmd-D turns the phone screen on
  or off (Refresh Active Display moved to Opt-Cmd-R). Tooltips show each
  button's shortcut.

### Fixed
- Changing the language in Settings now offers a restart and applies.

## [v2.0.0] - 2026-11-03

### Changed
- Renamed to aPhone Mirroring, with a new icon.
- Redesigned interface: one phone-shaped window from connecting to mirroring,
  QR pairing by default, One UI-style navigation buttons, native menus, and
  System Settings-style preferences that apply right away.
- scrcpy-server 5.0.1 (Android 16 and Samsung fixes).
- Default bitrate 8 Mbps; falls back to H.264 when HEVC won't start.

### Added
- 11 languages, following the system language or chosen in Settings.
- Phone screen on/off and screenshot buttons in the title bar; screenshots
  go to the Desktop.
- The phone stays awake while mirroring, so Wi-Fi mirroring doesn't drop.

### Fixed
- Mirror windows keep their size and place across reconnects.
- Pairing in the app now leads straight into mirroring.

## [v1.4.2] - 2026-06-30

### Fixed
- **ZTE F50 投屏修复**：v1.4.1 的音频降级只覆盖了 `audioUnavailable`（socket 超时），但实际设备上 scrcpy-server 会直接崩溃产生 `scrcpyProtocol` 错误。v1.4.2 扩大了降级范围：`audioUnavailable` 和 `scrcpyProtocol` 都会自动降级为无音频重试

## [v1.4.1] - 2026-06-29

### Fixed
- **无音频设备投屏失败修复**（#8）：当设备没有音频 HAL（如 ZTE F50）时，音频 socket 10 秒超时会导致整个投屏崩溃
  - 新增 `audioUnavailable` 错误类型，专门标识音频连接失败
  - 投屏启动失败时自动降级：`audio=true` 超时 → 清理旧进程 → `audio=false` 重试
  - 修复 `MirrorSession` launcher 引用时机，防止重试时旧 server 进程泄漏

## [v1.4.0] - 2026-06-29

### Changed
- **悬浮工具栏简化**：移除独立的文件/桌面按钮，只保留 `⋯` 按钮
- `⋯` 按钮悬停 250ms 自动弹出 More 面板（含文件、桌面、返回、主页、截图等全部操作）
- More 面板改为 4 列网格布局，更紧凑，宽度 340pt

## [v1.2.0] - 2026-06-29

### Added
- **中文本地化**：全部 UI 文本支持简体中文，系统语言为中文时自动显示
- **… 菜单悬停弹出**：菜单栏和镜像窗口中的 `…` 按钮支持鼠标悬停自动弹出
- **⌘. 快捷键**：在镜像窗口中按 `⌘.` 快速打开/关闭 More 操作面板
- 英文本地化（en）备用

### Changed
- 菜单栏 `…` 按钮由 Menu 改为 Popover，悬停 300ms 弹出
- 镜像窗口悬浮栏 `…` 按钮悬停 250ms 自动弹出 More 面板
- More 面板按钮文字支持本地化
- 设备数量显示正确处理单复数

## [v0.2.5] - 2026-06-24

### Added
- CHANGELOG.md for tracking release changes
- Automated release notes extraction from CHANGELOG

## [v0.2.4] - 2026-06-24

### Fixed
- Screen wake now uses `setScreenPowerMode(2)` instead of KEYCODE_POWER for proper screen control
- Device screen is truly off when mirroring starts (no rendering, saves battery)

### Added
- Max FPS support up to 120fps for high refresh rate devices (90Hz/120Hz)
- Updated settings description to mention high refresh rate support

## [v0.2.3] - 2026-06-24

### Fixed
- WiFi pairing fails on networks with IPv6 enabled
- mDNS discovery now filters out IPv6 addresses (adb pair/connect only supports IPv4)

## [v0.2.2] - 2026-06-24

### Fixed
- App version in "About" now matches GitHub Release version
- Settings window not opening from menu bar
- Added Official Website and GitHub Repository links to About menu

## [v0.2.1] - 2026-06-24

### Added
- About menu with version display
- Check for Updates link to GitHub Releases
- Official Website and GitHub Repository links
- Versioned DMG filename (e.g., `DroidMirroring-v0.2.1-universal.dmg`)

## [v0.2.0] - 2026-06-24

### Added
- Unified Logging (os.Logger) for all debug output
- Users can view logs via Console.app: `log show --predicate 'subsystem=="com.droidmirroring.app"'`
- Auto-retry with displayId=0 when launch fails (handles fold/rotation display cache issues)
- Improved error messages with device info and troubleshooting tips

## [v0.1.0] - 2026-06-23

### Initial Release
- Real-time screen mirroring via scrcpy (H.265/VideoToolbox)
- Desktop Mode (Samsung DeX, Android 14+ freeform)
- File Manager with image thumbnails
- USB and Wi-Fi (Android 11+) connection
- Screen recording
- Universal Binary (Apple Silicon + Intel)
- Phone-bezel window design with auto-hiding chrome
- Two-way clipboard sync
- Settings for codec, bitrate, FPS, screen off
