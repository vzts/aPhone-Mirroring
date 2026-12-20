import Foundation
import os

/// Link the bundled skill so app updates also update the agent instructions.
enum AgentDiscovery {
  static func registerInstalledApp() {
    guard ProcessInfo.processInfo.environment["APP_SANDBOX_CONTAINER_ID"] == nil else { return }
    DispatchQueue.global(qos: .utility).async {
      register(app: Bundle.main.bundleURL, home: FileManager.default.homeDirectoryForCurrentUser, defaults: .standard)
    }
  }

  static func register(app: URL, home: URL, defaults: UserDefaults) {
    let fs = FileManager.default
    let bundle = app.resolvingSymlinksInPath()
    let applications = [URL(fileURLWithPath: "/Applications"), home.appendingPathComponent("Applications")]
    let resources = bundle.appendingPathComponent("Contents/Resources")
    let skill = resources.appendingPathComponent("aphone-mirroring")
    guard applications.contains(where: { bundle.path.hasPrefix($0.resolvingSymlinksInPath().path + "/") }),
          fs.isExecutableFile(atPath: resources.appendingPathComponent("adb").path),
          fs.isReadableFile(atPath: skill.appendingPathComponent("SKILL.md").path)
    else { return }

    func target(_ url: URL) -> String? { try? fs.destinationOfSymbolicLink(atPath: url.path) }
    for catalog in [".agents", ".claude"] {
      let root = home.appendingPathComponent(catalog)
      if catalog == ".claude", !fs.fileExists(atPath: root.path) { continue }
      let folder = root.appendingPathComponent("skills")
      let link = folder.appendingPathComponent(skill.lastPathComponent)
      let key = "agentDiscovery.target" + catalog
      guard target(root) == nil, target(folder) == nil else { continue }
      do {
        if let previous = defaults.string(forKey: key) {
          // Only repair our own stale link after a move. Respect manual removal.
          guard previous != skill.path, target(link) == previous,
                !fs.fileExists(atPath: previous) else { continue }
          try fs.removeItem(at: link)
        } else {
          guard !fs.fileExists(atPath: link.path), target(link) == nil else { continue }
          try fs.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        try fs.createSymbolicLink(at: link, withDestinationURL: skill)
        defaults.set(skill.path, forKey: key)
      } catch {
        Logger().warning("Could not register the skill in \(catalog, privacy: .public): \(error.localizedDescription)")
      }
    }
  }
}
