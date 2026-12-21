<p align="center">
  <picture>
    <source media="(prefers-reduced-motion: reduce)" srcset="docs/images/social-preview.jpg">
    <img src="docs/images/notification-demo.webp" width="100%" alt="aPhone 미러링 사용 예시. Mac에 도착한 알림을 눌러 Android에서 대화방을 열고 Mac 키보드로 답장합니다.">
  </picture>
</p>

<p align="center">
  <strong>aPhone 미러링</strong>으로 Mac에서 Android 화면을 보면서 마우스와 키보드로 휴대폰을 조작하세요.<br>
  USB나 Wi-Fi로 연결하고, 외출했을 때는 Tailscale로 모바일 데이터를 이용할 수 있습니다.
</p>

<p align="center">
  <a href="https://github.com/vzts/aPhone-Mirroring/releases/latest"><img src="docs/images/download.svg" width="248" alt="Mac용 앱 다운로드"></a><br>
  <sub>macOS 15 이상 · Apple Silicon 및 Intel Mac · 무료 오픈 소스</sub>
</p>

<p align="center">
  <a href="#설치">설치와 연결</a> ·
  <a href="#에이전트-연동">Codex와 Claude Code</a> ·
  <a href="CHANGELOG.md">변경 내역</a> ·
  <a href="README.md">English</a>
</p>

## Mac에서 휴대폰 사용하기

**메시지에 답장하기** — **설정 › 일반 › 휴대폰 알림을 이 Mac에 표시**를 켜세요. Mac에서 알림을 클릭하면 휴대폰에서 해당 앱이 열립니다. 대화방을 선택하고 Mac 키보드로 답장하세요. 휴대폰에서 알림을 지우면 Mac에서도 사라집니다.

<table>
  <tr>
    <td width="50%" valign="top">
      <img src="docs/images/files.webp" width="100%" alt="휴대폰의 사진 두 장을 Mac으로 다운로드하는 파일 창">
      <br><strong>사진을 Mac으로 가져오기</strong><br>
      <strong>… › 파일…</strong>에서 폴더를 다운로드하거나 Mac의 파일을 휴대폰 폴더로 드래그하세요.
    </td>
    <td width="50%" valign="top">
      <img src="docs/images/connection.webp" width="100%" alt="Tailscale로 연결한 휴대폰의 모바일 데이터 절약 설정">
      <br><strong>Wi-Fi 없이 연결하기</strong><br>
      <a href="#모바일-데이터로-연결하기">Tailscale을 설정</a>하면 모바일 데이터로도 연결할 수 있습니다. 데이터 절약 옵션은 화질을 낮추고 오디오 전송을 끕니다.
    </td>
  </tr>
</table>

<sub>상단 애니메이션은 사용 예시를 그린 것입니다. 두 화면은 앱에 예시 데이터를 넣어 구성했습니다.</sub>

- **복사와 붙여넣기** — <kbd>⌘C</kbd>와 <kbd>⌘V</kbd>로 기기 간에 텍스트를 옮기세요. 트랙패드로 스크롤하거나 화면을 쓸어 넘길 수도 있습니다.
- **미러링 전용 커서** — 마우스나 트랙패드로 미러링 창을 조작하면 Mac과 실제 휴대폰 화면에 민트색 커서가 나타납니다. 휴대폰 표시는 Android 13 이상에서 지원하며 기종에 따라 다를 수 있습니다. 데스크톱 모드에서는 Mac에만 표시됩니다. 기본 포인터를 쓰려면 **설정 › 미러링 › 미러링 전용 커서 사용**을 끄세요.
- **화면 캡처와 녹화** — 미러링 창 상단에 포인터를 올려 스크린샷을 찍거나 MP4로 녹화하세요. 휴대폰 소리도 Mac에서 들을 수 있습니다.
- **데스크톱 모드** — Android 14 이상에서는 <strong>… › 데스크톱 모드…</strong>로 별도 화면을 열 수 있습니다. 화면 구성은 휴대폰 런처에 따라 달라집니다.

## 설치

1. [최신 릴리스](https://github.com/vzts/aPhone-Mirroring/releases/latest)에서 **.dmg** 파일을 받아 열고 **aPhone 미러링**을 **응용 프로그램** 폴더로 드래그하세요.
2. 앱을 실행하세요. 아직 Apple 공증을 받지 않아 macOS가 실행을 차단할 수 있습니다. 다운로드 출처를 확인한 다음 **시스템 설정 › 개인정보 보호 및 보안 › 그래도 열기**를 선택하세요.

Mac 앱에 adb, scrcpy 서버, [에이전트 스킬](#에이전트-연동)이 포함되어 있습니다. 휴대폰에 별도 앱을 설치할 필요는 없습니다.

## 휴대폰 연결

휴대폰 **설정 › 휴대전화 정보**에서 **빌드 번호**를 일곱 번 누르면 **개발자 옵션**이 나타납니다. 갤럭시는 **휴대전화 정보 › 소프트웨어 정보**에 빌드 번호가 있습니다.

| 연결 방식 | 휴대폰에서 할 일 |
| --- | --- |
| **USB** | **USB 디버깅**을 켜고 데이터 케이블로 Mac과 연결한 뒤 디버깅 요청을 **허용**하세요. |
| **Wi-Fi · Android 11 이상** | Mac과 같은 Wi-Fi에서 **무선 디버깅**을 켜세요. **QR 코드로 기기 페어링**을 누르고 Mac에 표시된 코드를 스캔하세요. USB 디버깅은 꺼 두셔도 됩니다. |

<details>
<summary>연결이 끊기거나 휴대폰 화면이 꺼질 때</summary>

- 갤럭시가 잠길 때마다 연결이 끊기면 **개발자 옵션 › 기본 USB 구성**을 **휴대전화 충전만**으로 바꿔 보세요. 케이블로 파일을 옮길 때는 연결 후 **파일 전송/Android Auto**를 선택하세요.
- 미러링 화면이 어두워지면 한 번 클릭하거나 키를 눌러 휴대폰을 깨우세요. 첫 클릭과 첫 키는 잠금 화면에 전달되지 않습니다. 잠금은 평소처럼 해제하시면 됩니다.
- **기기 › 미러링 중 자동 절전 방지**를 켜면 배터리 사용 중에도 절전 모드로 들어가지 않습니다. 배터리 소모가 늘 수 있습니다.

[연결 및 업데이트 안내](docs/SETUP.md) · [문제 해결](docs/TROUBLESHOOTING.md)

</details>

### 모바일 데이터로 연결하기

**TCP 디버깅은 앱을 종료해도 켜져 있습니다.** Tailscale 터널 밖의 다른 네트워크에서도 포트에 접근할 수 있고, 이때 일반 ADB 트래픽은 암호화되지 않습니다. 신뢰하는 네트워크에서 본인의 Mac만 허용하고, 사용 후 **설정 › 연결 › TCP 디버깅 끄기**를 선택하세요.

1. Mac과 휴대폰을 같은 Tailscale 네트워크에 연결하고 휴대폰에서 Mac의 연결을 허용하세요. Mac은 `/Applications/Tailscale.app`을 사용합니다.
2. USB 또는 Wi-Fi로 먼저 미러링하세요. 휴대폰의 **USB 디버깅**은 계속 켜 두세요.
3. Mac 앱의 **설정 › 연결 › Tailscale › 설정하기… › 켜고 미러링**을 선택하세요. 휴대폰에서 디버깅 요청을 허용하고 연결이 확인된 뒤에 케이블을 뽑거나 Wi-Fi를 끄세요.
4. Tailscale과 모바일 데이터를 켜 두세요. <strong>모바일 데이터 사용 시에만 절약 (오디오 전송 끔)</strong>은 기본으로 켜져 있습니다. 휴대폰이 모바일 데이터를 쓰면 96kbps, 최대 10fps, 긴 변 최대 1280픽셀로 전송하고 소리는 보내지 않습니다. Wi-Fi로 돌아오면 평소 설정을 사용합니다. 모바일 데이터에서도 평소 화질로 보려면 이 설정을 끄세요.

Mac마다 모바일 데이터로 연결할 휴대폰 한 대를 저장할 수 있습니다. 같은 휴대폰을 다른 Mac에도 등록하면 먼저 연결한 Mac이 열어 둔 TCP 디버깅 포트(61000~65535)를 닫지 않고 함께 씁니다. **TCP 디버깅 끄기**를 누르면 이 포트를 쓰는 다른 Mac의 연결도 끊깁니다.

자동으로 다시 연결하려면 Mac에서 aPhone 미러링을 실행하고 **설정 › 연결 › 휴대폰이 연결되면 미러링 시작**을 켜 두세요.

- **Wi-Fi와 모바일 데이터를 오갈 때** USB나 Wi-Fi로 연결된 동안에도 Tailscale 연결을 유지합니다. Wi-Fi를 벗어나도 모바일 데이터로 미러링을 이어갈 수 있습니다.
- **Tailscale이 꺼졌을 때** USB나 무선 디버깅 연결도 없다면 같은 Wi-Fi에서 휴대폰이 mDNS로 알린 주소와 포트를 찾습니다. 저장한 포트 번호와 휴대폰의 Android ID가 일치하면 자동으로 연결합니다.
- **휴대폰을 재시작했을 때** USB나 무선 디버깅으로 다시 연결하세요. TCP 디버깅 포트가 닫혔다면 저장한 포트를 자동으로 다시 엽니다. Tailscale을 다시 설정할 필요가 없습니다.

## 에이전트 연동

휴대폰을 연결한 뒤 Codex나 Claude Code에서 새 대화를 열고 *“휴대폰에 어떤 화면이 열려 있는지 알려 주세요. 아무것도 누르지 마세요.”*라고 요청해 보세요. [aphone-mirroring 스킬](Agent/aphone-mirroring/SKILL.md)은 내장 adb를 통해 화면을 읽고 스크린샷을 찍거나 입력을 보낼 수 있습니다.

직접 다운로드한 앱을 `/Applications` 또는 `~/Applications`에서 실행하면 `~/.agents/skills`에 스킬 링크가 생깁니다. `~/.claude`가 있으면 `~/.claude/skills`에도 연결됩니다. 기존 스킬은 유지됩니다. 사용하지 않으려면 해당 폴더에서 `aphone-mirroring` 링크를 삭제하세요. **화면 내용이 AI 제공업체로 전송될 수 있으므로 신뢰하는 에이전트만 사용하세요.**

## 빌드

Xcode 26 이상과 macOS 26 SDK가 필요합니다. 빌드한 앱은 macOS 15 이상에서 실행됩니다.

```sh
brew install xcodegen
./scripts/bootstrap.sh
xcodegen generate
open aPhoneMirroring.xcodeproj
```

`./scripts/check.sh`를 실행하면 패키지 테스트와 앱을 실행하지 않는 통합 테스트, Debug 빌드를 확인합니다.
`--release`를 추가하면 유니버설 앱과 임시 서명도 검증합니다.
실제 휴대폰이나 오디오 설정을 사용하는 테스트는 별도로 실행하실 수 있습니다.

[빌드 안내](docs/BUILDING.md) · [기여 방법](CONTRIBUTING.md) · [보안 정책](SECURITY.md)

## 크레딧

aPhone 미러링은 [droidMirroring-mac](https://github.com/matyle/droidMirroring-mac)을 포크한 프로젝트입니다. [scrcpy](https://github.com/Genymobile/scrcpy)와 [adb](https://developer.android.com/tools/adb)를 사용합니다. [Apache 2.0 라이선스](LICENSE)가 적용됩니다.
