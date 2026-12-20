import Foundation

// Run the production launch routine against a private home and an actual app copy.
@main
struct DiscoveryTest {
  static func main() throws {
    guard CommandLine.arguments.count == 3 else {
      throw CocoaError(.fileReadInvalidFileName)
    }
    let fs = FileManager.default
    let scratch = URL(fileURLWithPath: CommandLine.arguments[1])
    // Never modify a pre-existing home, even when invoked by hand.
    try fs.createDirectory(at: scratch, withIntermediateDirectories: false)
    let home = scratch.resolvingSymlinksInPath()
    let suite = "aphone-discovery-test-\(UUID())"
    let defaults = UserDefaults(suiteName: suite)!
    defer { defaults.removePersistentDomain(forName: suite) }
    let shared = home.appendingPathComponent(".agents/skills/aphone-mirroring")
    let claude = home.appendingPathComponent(".claude/skills/aphone-mirroring")
    let app = home.appendingPathComponent("Applications/Agent's phone.app")
    let download = home.appendingPathComponent("Download.app")
    let skill = app.appendingPathComponent("Contents/Resources/aphone-mirroring")
    func launch(_ url: URL) {
      AgentDiscovery.register(app: url, home: home, defaults: defaults)
    }
    func destination(_ link: URL) -> String? {
      try? fs.destinationOfSymbolicLink(atPath: link.path)
    }

    try fs.createDirectory(at: app.deletingLastPathComponent(), withIntermediateDirectories: true)
    try fs.copyItem(at: URL(fileURLWithPath: CommandLine.arguments[2]), to: download)
    launch(download)
    precondition(destination(shared) == nil)
    try fs.moveItem(at: download, to: app)
    let redirected = home.appendingPathComponent("elsewhere")
    let catalog = home.appendingPathComponent(".agents")
    try fs.createDirectory(at: redirected, withIntermediateDirectories: false)
    try fs.createSymbolicLink(at: catalog, withDestinationURL: redirected)
    launch(app)
    precondition(!fs.fileExists(atPath: redirected.appendingPathComponent("skills").path))
    try fs.removeItem(at: catalog)
    launch(app)
    precondition(destination(shared) == skill.path)
    precondition(!fs.fileExists(atPath: home.appendingPathComponent(".claude").path))

    // Claude was installed later. Respect a custom skill, even a dangling link.
    try fs.createDirectory(at: claude, withIntermediateDirectories: true)
    let custom = claude.appendingPathComponent("SKILL.md")
    try Data("custom".utf8).write(to: custom)
    launch(app)
    precondition(fs.contents(atPath: custom.path) == Data("custom".utf8))
    try fs.removeItem(at: claude)
    try fs.createSymbolicLink(atPath: claude.path, withDestinationPath: "unrelated")
    launch(app)
    precondition(destination(claude) == "unrelated")
    try fs.removeItem(at: claude)
    launch(app)
    launch(app)
    precondition(destination(claude) == skill.path)

    // Only the stale app-owned link may be repaired after a move.
    try fs.removeItem(at: claude)
    launch(app)
    precondition(destination(claude) == nil)
    let moved = app.deletingLastPathComponent().appendingPathComponent("Renamed.app")
    try fs.moveItem(at: app, to: moved)
    launch(moved)
    precondition(destination(claude) == nil)
    precondition(destination(shared) == moved.appendingPathComponent("Contents/Resources/aphone-mirroring").path)
    // Simulate a fresh user installing at the final location for client tests.
    defaults.removePersistentDomain(forName: suite)
    launch(moved)
    precondition(destination(claude) == destination(shared))
    print("Agent discovery tests passed")
  }
}
