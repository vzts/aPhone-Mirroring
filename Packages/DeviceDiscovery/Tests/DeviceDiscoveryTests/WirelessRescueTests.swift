import XCTest
@testable import DeviceDiscovery

@MainActor
final class WirelessRescueTests: XCTestCase {
  private var defaults: UserDefaults!

  override func setUp() async throws {
    defaults = UserDefaults(suiteName: "WirelessRescueTests")
    defaults.removePersistentDomain(forName: "WirelessRescueTests")
  }

  // MARK: known hosts

  func test_knownHosts_mostRecentFirst_deduped_capped() {
    let known = KnownWirelessHosts(defaults: defaults)
    XCTAssertEqual(known.hosts, [])
    known.record("192.168.0.4")
    known.record("192.168.0.9")
    known.record("192.168.0.4")
    XCTAssertEqual(known.hosts, ["192.168.0.4", "192.168.0.9"])
    known.record("10.0.0.2")
    known.record("10.0.0.3")
    XCTAssertEqual(known.hosts, ["10.0.0.3", "10.0.0.2", "192.168.0.4"])
    known.record("")
    XCTAssertEqual(known.hosts.count, KnownWirelessHosts.limit)
  }

  // MARK: looking

  private final class Fake {
    var hosts = ["192.168.0.4", "192.168.0.9"]
    var announced: Set<String> = []
    var busy = false
    var answers: [String: String] = [:]   // host -> serial
    var tried: [String] = []

    func environment() -> WirelessRescue.Environment {
      .init(
        hosts: { self.hosts },
        announcedHosts: { self.announced },
        isBusy: { self.busy },
        connect: { host in
          self.tried.append(host)
          guard let serial = self.answers[host] else { throw URLError(.cannotConnectToHost) }
          return serial
        }
      )
    }
  }

  func test_look_triesEachHostUntilOneConnects() async {
    let fake = Fake()
    fake.answers["192.168.0.9"] = "192.168.0.9:40131"
    let found = await WirelessRescue(environment: fake.environment()).look()
    XCTAssertEqual(found?.serial, "192.168.0.9:40131")
    XCTAssertEqual(found?.host, "192.168.0.9")
    XCTAssertEqual(fake.tried, ["192.168.0.4", "192.168.0.9"])
  }

  func test_look_skipsHostsThatAnnounceThemselves() async {
    let fake = Fake()
    fake.announced = ["192.168.0.4"]
    _ = await WirelessRescue(environment: fake.environment()).look()
    XCTAssertEqual(fake.tried, ["192.168.0.9"])
  }

  func test_look_doesNothingWhileBusy() async {
    let fake = Fake()
    fake.busy = true
    fake.answers["192.168.0.4"] = "192.168.0.4:40131"
    let found = await WirelessRescue(environment: fake.environment()).look()
    XCTAssertNil(found)
    XCTAssertEqual(fake.tried, [])
  }

  func test_start_looksOnScheduleAndStopsAfterConnecting() async {
    let fake = Fake()
    let rescue = WirelessRescue(environment: fake.environment(),
                                schedule: Array(repeating: .milliseconds(10), count: 8))
    let connected = expectation(description: "connected")
    var result: (String, String)?
    rescue.start { serial, host in
      result = (serial, host)
      connected.fulfill()
    }
    // Two looks find nothing, then the phone turns up.
    while fake.tried.count < 4 { await Task.yield(); try? await Task.sleep(for: .milliseconds(2)) }
    fake.answers["192.168.0.4"] = "192.168.0.4:40131"
    await fulfillment(of: [connected], timeout: 2)
    XCTAssertEqual(result?.0, "192.168.0.4:40131")
    XCTAssertEqual(result?.1, "192.168.0.4")
    try? await Task.sleep(for: .milliseconds(50))
    XCTAssertFalse(rescue.isRunning)
  }

  func test_stop_cancelsTheRemainingLooks() async {
    let fake = Fake()
    let rescue = WirelessRescue(environment: fake.environment(), schedule: [.milliseconds(200)])
    rescue.start { _, _ in XCTFail("should not connect") }
    rescue.stop()
    try? await Task.sleep(for: .milliseconds(300))
    XCTAssertEqual(fake.tried, [])
    XCTAssertFalse(rescue.isRunning)
  }
}
