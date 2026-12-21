<p align="center">
  <picture>
    <source media="(prefers-reduced-motion: reduce)" srcset="docs/images/social-preview.jpg">
    <img src="docs/images/notification-demo.webp" width="100%" alt="aPhone Mirroring illustrated demo. Click a Mac notification, open a conversation on Android and type a reply with the Mac keyboard.">
  </picture>
</p>

<p align="center">
  <strong>aPhone Mirroring</strong> lets you see and control your Android phone in a native Mac window.<br>
  Connect over USB, pair over Wi-Fi, or reach your phone over mobile data with Tailscale.
</p>

<p align="center">
  <a href="https://github.com/vzts/aPhone-Mirroring/releases/latest"><img src="docs/images/download.svg" width="248" alt="Download for macOS"></a><br>
  <sub>macOS 15+ · Apple silicon &amp; Intel · Free and open source</sub>
</p>

<p align="center">
  <a href="#install">Quick start</a> ·
  <a href="#local-ai-agents">Codex &amp; Claude Code</a> ·
  <a href="CHANGELOG.md">What’s new</a> ·
  <a href="README.ko.md">한국어</a>
</p>

## Your phone at your desk

**Reply to a message.** Turn on **Settings › General › Show phone notifications on this Mac**. Click a notification to open its app on Android, choose the conversation and type. Dismiss a notification on the phone and it disappears from the Mac, too.

<table>
  <tr>
    <td width="50%" valign="top">
      <img src="docs/images/files.webp" width="100%" alt="The Files window downloading two images from the phone’s Pictures folder">
      <br><strong>Bring photos back to your Mac</strong><br>
      Open <strong>… › Files…</strong> to download a folder or drop files from your Mac into phone storage.
    </td>
    <td width="50%" valign="top">
      <img src="docs/images/connection.webp" width="100%" alt="Connection settings with a phone connected over Tailscale and cellular data saving enabled">
      <br><strong>Leave Wi-Fi range</strong><br>
      <a href="#mobile-data-with-tailscale">Set up Tailscale</a> to stay connected over mobile data. Turn on data saving to lower video quality and mute audio.
    </td>
  </tr>
</table>

<sub>Illustrated demo above. Files and Connection are rendered from the app’s SwiftUI views with sample data.</sub>

- **Copy and paste** text between devices with <kbd>⌘C</kbd> and <kbd>⌘V</kbd>. Scroll and swipe with the trackpad.
- **Follow your pointer.** A mint cursor follows your mouse or trackpad on both the Mac and the physical phone screen on compatible Android 13+ devices. In Desktop Mode it stays on the Mac. To keep the Mac pointer, turn off **Settings › Mirroring › Use custom cursor**.
- **Capture a walkthrough.** Move the pointer to the top of the mirror to take a screenshot or record an MP4. You can also play phone audio on the Mac.
- **Open a second display.** Choose **… › Desktop Mode…** on Android 14+. The layout depends on the phone’s launcher.

## Install

1. Download the **.dmg** from the [latest release](https://github.com/vzts/aPhone-Mirroring/releases/latest). Open it and drag **aPhone Mirroring** to **Applications**.
2. Launch the app. It isn’t notarized. If macOS blocks it, verify the download source before choosing **System Settings › Privacy & Security › Open Anyway**.

The direct download includes adb, the scrcpy server and a [skill for local AI agents](#local-ai-agents). You don’t need a companion app on Android.

## Connect

On Android, tap **Build number** seven times in **Settings › About phone** to enable **Developer options**. On Samsung, look under **About phone › Software information**.

| Connection | On your phone |
| --- | --- |
| **USB** | Enable **USB debugging**, plug in a data cable and tap **Allow** for your Mac. |
| **Wi-Fi · Android 11+** | Join the same Wi-Fi as the Mac. Turn on **Wireless debugging**, tap **Pair device with QR code** and scan the code in aPhone Mirroring. USB debugging can stay off. |

[Connection fixes, sleep settings and updates](docs/SETUP.md) · [Troubleshooting](docs/TROUBLESHOOTING.md)

### Mobile data with Tailscale

[Set up over USB or Wi-Fi first](docs/SETUP.md#mobile-data-with-tailscale). Each Mac remembers one phone. If another Mac has already opened a TCP debugging port in the 61000–65535 range, setup shares that port without closing it.

Leave aPhone Mirroring running with **Settings › Connection › Start mirroring when a phone connects** on.

- Tailscale stays connected alongside USB or Wi-Fi so you can move between Wi-Fi and mobile data.
- **Save data on cellular only (no audio)** is on by default. On mobile data the phone sends 96 kbps video at up to 10 fps with no audio. Wi-Fi keeps your normal quality.
- If Tailscale is off and no local connection remains, the app reconnects over the same Wi-Fi using the saved port advertised over mDNS. It checks the phone’s Android ID before keeping the connection.
- After a phone restart, reconnect over USB or **Wireless debugging** to reopen the saved port automatically.

**Choose Settings › Connection › Turn off TCP debugging when finished.** Quitting leaves the port open, potentially outside the Tailscale tunnel.

## Local AI agents

Connect a phone, then start a new Codex or Claude Code chat. Try asking *“Which screen is open on my Android phone? Don’t tap anything.”* The [aphone-mirroring skill](Agent/aphone-mirroring/SKILL.md) can read the UI, take screenshots and send input through the bundled adb.

Launching the direct download from `/Applications` or `~/Applications` links the skill into `~/.agents/skills` and, if `~/.claude` exists, `~/.claude/skills`. Existing skills are preserved. Remove the `aphone-mirroring` links to opt out. **Use trusted agents only.** Screen content may reach their AI provider.

## Build

Use Xcode 26 or later with the macOS 26 SDK. The app runs on macOS 15 or later.

```sh
brew install xcodegen
./scripts/bootstrap.sh
xcodegen generate
open aPhoneMirroring.xcodeproj
```

Run `./scripts/check.sh` for package tests, hostless integration tests and
the Debug build. Add `--release` to verify the universal app and its ad-hoc
signature. Live device and audio tests are opt-in.

[Build guide](docs/BUILDING.md) · [Contributing](CONTRIBUTING.md) · [Security](SECURITY.md)

## Credits

aPhone Mirroring is a fork of [droidMirroring-mac](https://github.com/matyle/droidMirroring-mac), powered by [scrcpy](https://github.com/Genymobile/scrcpy) and [adb](https://developer.android.com/tools/adb). Licensed under [Apache 2.0](LICENSE).
