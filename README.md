<p align="center">
  <img src="App/Resources/Assets.xcassets/AppIcon.appiconset/icon_256.png" width="128" alt="aPhone Mirroring icon">
</p>

<h1 align="center">aPhone Mirroring</h1>

<p align="center">Use your Android phone from your Mac, the way iPhone Mirroring does.</p>

- Mirror and control the phone in a window, with sound and a shared clipboard
- Connect over Wi-Fi (pair once with a QR code) or USB
- Screenshots, screen recording, file transfer, and a desktop mode on Android 14+
- Available in English, 한국어, 日本語, 简体中文, 繁體中文, Español, Français, Deutsch, Português (Brasil), Русский, and Italiano

## Install

1. Download the DMG from [Releases](https://github.com/vzts/aPhone-Mirroring/releases/latest) and drag **aPhone Mirroring** to Applications.
2. The app isn't notarized. On first launch, open **System Settings › Privacy & Security** and click **Open Anyway**.

Requires macOS 15 or later. Wireless needs Android 11 or later.

When a new version is out, the app says what changed and opens the download; tick **Don't tell me about new versions** to stop that. **Check for Updates…** checks any time.

## Connect

Developer options appear after tapping **Build number** seven times in **Settings › About phone** (on Samsung, **About phone › Software information**).

- **Wi-Fi:** Mac과 휴대폰을 같은 Wi-Fi에 연결하세요. 휴대폰에서 **설정 › 개발자 옵션 › 무선 디버깅**을 켜고 **QR 코드로 기기 페어링**을 눌러 앱의 QR 코드를 한 번 스캔하세요. USB 디버깅은 꺼 두셔도 됩니다.
  갤럭시가 잠길 때 연결이 끊기면 **개발자 옵션 › 기본 USB 구성 › 폰 충전만**을 선택하세요. 앱에서도 변경할 수 있는 상태인지 확인한 뒤 한 번 물어봅니다. 케이블로 파일을 옮길 때는 연결 후 **파일 전송**을 선택하세요.
- **USB:** turn on **USB debugging** in Developer options, plug the phone in, and tap **Allow**. If the phone never asks, use a data cable rather than a charge-only one, turn off **Auto Blocker** on Samsung (**Settings › Security and privacy**), tap **Revoke USB debugging authorizations** in Developer options and plug in again, or restart the phone and turn USB debugging off and on.

If mirroring won't start, the alert includes the phone's own reason; please add it to a bug report.

## Notifications

Turn on **Settings › General › Show phone notifications on this Mac** to see a connected phone's notifications in Notification Center. Updates replace them, dismissing one on the phone removes it from the Mac, and clicking one opens its app on the phone. Nothing is installed on the phone, and notifications stay on the Mac.

## Build

```sh
brew install xcodegen
./scripts/bootstrap.sh   # fetches scrcpy-server and adb
xcodegen generate
open aPhoneMirroring.xcodeproj
```

Building needs Xcode 26 or later (the macOS 26 SDK); the app runs on macOS 15 or later.

## Credits

A fork of [droidMirroring-mac](https://github.com/matyle/droidMirroring-mac). Mirroring is powered by [scrcpy](https://github.com/Genymobile/scrcpy) and [adb](https://developer.android.com/tools/adb). Licensed under [Apache 2.0](LICENSE).
