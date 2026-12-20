# Xcode 设置

请使用 Xcode 26 或更新版本、macOS 26 SDK、XcodeGen 和 Python 3。
应用的最低系统版本为 macOS 15。通过 [project.yml](../project.yml) 修改工程设置。
生成的 `.xcodeproj` 由 Git 忽略。

## 生成工程

```sh
brew install xcodegen
./scripts/bootstrap.sh
xcodegen generate
open aPhoneMirroring.xcodeproj
```

引导脚本会校验仓库中的 adb 和 scrcpy 服务端，并解析六个本地 Swift 包。
修改目标或源文件列表后，请重新运行 `xcodegen generate`。

## 构建目标

| 目标 | 用途 |
|---|---|
| `aPhoneMirroring` | 主应用，包标识符为 `io.github.vzts.aphonemirroring` |
| `FileProviderExt` | Finder 扩展，包标识符为 `io.github.vzts.aphonemirroring.FileProvider` |
| `IntegrationTests` | 独立运行的集成测试，使用本地模拟服务，无需启动主应用 |

## 验证和签名

`./scripts/check.sh` 生成工程、运行测试并检查 Debug 应用。
`./scripts/check.sh --release` 还会生成 arm64 和 x86_64 通用应用，检查资源和临时签名。
实机和音频测试需单独运行。详见[构建指南](BUILDING.md)。

主应用和 Finder 扩展声明了 `group.io.github.vzts.aphonemirroring.shared`。
两个构建配置均未启用 Finder 域注册。启用前需配置相匹配的开发团队、签名、
描述文件和 App Group，并将注册逻辑接入应用生命周期。应用内的文件浏览器可独立使用。

DMG 打包流程见[发布清单](../CLAUDE.md#release)。
