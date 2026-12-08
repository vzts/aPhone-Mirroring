// swift-tools-version: 6.0
import PackageDescription

let package = Package(
  name: "ADBKit",
  platforms: [.macOS(.v15)],
  products: [
    .library(name: "ADBKit", targets: ["ADBKit"]),
    .executable(name: "sync-smoke", targets: ["SyncSmoke"]),
    .executable(name: "notification-smoke", targets: ["NotificationSmoke"]),
    .executable(name: "wireless-smoke", targets: ["WirelessSmoke"]),
  ],
  dependencies: [
    .package(path: "../SharedModels"),
  ],
  targets: [
    .target(
      name: "ADBKit",
      dependencies: ["SharedModels"]
    ),
    .executableTarget(
      name: "SyncSmoke",
      dependencies: ["ADBKit", "SharedModels"]
    ),
    .executableTarget(
      name: "NotificationSmoke",
      dependencies: ["ADBKit"]
    ),
    .executableTarget(
      name: "WirelessSmoke",
      dependencies: ["ADBKit"]
    ),
    .testTarget(
      name: "ADBKitTests",
      dependencies: ["ADBKit"]
    ),
  ]
)
