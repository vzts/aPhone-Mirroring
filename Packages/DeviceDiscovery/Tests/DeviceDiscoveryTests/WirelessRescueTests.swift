import XCTest
@testable import DeviceDiscovery

@MainActor
final class WirelessRescueTests: XCTestCase {
  private var defaults: UserDefaults!

  override func setUp() async throws {
    defaults = UserDefaults(suiteName: "WirelessRescueTests")
    defaults.removePersistentDomain(forName: "WirelessRescueTests")
  }

  // MARK: known phones

  func test_knownPhones_mostRecentFirst_deduped_capped() {
    let known = KnownWirelessPhones(defaults: defaults)
    XCTAssertEqual(known.phones, [])
    known.record(host: "192.168.0.4", hardwareAddress: "06:4d:65:d7:ea:da")
    known.record(host: "192.168.0.9", hardwareAddress: nil)
    known.record(host: "192.168.0.4", hardwareAddress: nil)   // couldn't read it this time
    XCTAssertEqual(known.phones, [
      .init(host: "192.168.0.4", hardwareAddress: "06:4d:65:d7:ea:da"),
      .init(host: "192.168.0.9", hardwareAddress: nil),
    ])
    known.record(host: "10.0.0.2", hardwareAddress: "aa:bb:cc:dd:ee:01")
    known.record(host: "10.0.0.3", hardwareAddress: "aa:bb:cc:dd:ee:02")
    XCTAssertEqual(known.hosts, ["10.0.0.3", "10.0.0.2", "192.168.0.4"])
    known.record(host: "10.0.0.2", hardwareAddress: "aa:bb:cc:dd:ee:09")   // new phone there
    XCTAssertEqual(known.phones.first, .init(host: "10.0.0.2", hardwareAddress: "aa:bb:cc:dd:ee:09"))
    known.record(host: "", hardwareAddress: nil)
    XCTAssertEqual(known.phones.count, KnownWirelessPhones.limit)
  }

  // MARK: looking

  private final class Fake {
    var phones: [KnownWirelessPhones.Phone] = [
      .init(host: "192.168.0.4", hardwareAddress: "06:4d:65:d7:ea:da"),
      .init(host: "192.168.0.9", hardwareAddress: "52:e7:31:0a:dd:dd"),
    ]
    var seen: [String: String] = [   // host -> hardware address answering there now
      "192.168.0.4": "06:4d:65:d7:ea:da",
      "192.168.0.9": "52:e7:31:0a:dd:dd",
    ]
    var announced: Set<String> = []
    var busy = false
    var answers: [String: String] = [:]   // host -> serial
    var tried: [String] = []

    func environment() -> WirelessRescue.Environment {
      .init(
        phones: { self.phones },
        announcedHosts: { self.announced },
        isBusy: { self.busy },
        hardwareAddress: { self.seen[$0] },
        connect: { host in
          self.tried.append(host)
          guard let serial = self.answers[host] else { throw URLError(.cannotConnectToHost) }
          return serial
        }
      )
    }
  }

  func test_look_sweepsOnlyWhereThePhonesHardwareAddressAnswers() async {
    let fake = Fake()
    fake.seen["192.168.0.4"] = "f6:7e:63:3d:7a:ca"   // someone else's laptop got the address
    fake.seen["192.168.0.9"] = nil                    // nothing there now
    fake.phones.append(.init(host: "192.168.0.20", hardwareAddress: nil))   // never read
    fake.seen["192.168.0.20"] = "be:01:f8:64:12:00"
    let found = await WirelessRescue(environment: fake.environment()).look()
    XCTAssertNil(found)
    XCTAssertEqual(fake.tried, [])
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

  func test_startingOverMidLook_keepsTheNewRun() async {
    // The first connect finishes even though its run was replaced (an `adb
    // connect` process doesn't stop for cancellation); later ones find nothing.
    var connects = 0
    let environment = WirelessRescue.Environment(
      phones: { [.init(host: "192.168.0.4", hardwareAddress: "06:4d:65:d7:ea:da")] },
      announcedHosts: { [] },
      isBusy: { false },
      hardwareAddress: { _ in "06:4d:65:d7:ea:da" },
      connect: { _ in
        connects += 1
        guard connects == 1 else { throw URLError(.cannotConnectToHost) }
        await withCheckedContinuation { done in
          DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { done.resume() }
        }
        return "192.168.0.4:40131"
      }
    )
    let rescue = WirelessRescue(environment: environment, schedule: [.milliseconds(1), .seconds(5)])
    rescue.start { _, _ in XCTFail("the replaced run must not report") }
    while connects == 0 { try? await Task.sleep(for: .milliseconds(2)) }
    // The window was shown again while the first run was connecting.
    rescue.start { _, _ in }
    try? await Task.sleep(for: .milliseconds(400))   // the first run has wound down
    XCTAssertTrue(rescue.isRunning)
    rescue.stop()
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

extension WirelessRescueTests {
  func testRememberPortOnlyForSamePhone() {
    let known = KnownWirelessPhones(defaults: defaults)
    known.record(host: "a", hardwareAddress: "old", port: 45001)
    known.record(host: "a", hardwareAddress: nil)
    XCTAssertEqual(known.phones.first?.port, 45001)
    known.record(host: "a", hardwareAddress: "new")
    XCTAssertNil(known.phones.first?.port)
    known.record(host: "b", hardwareAddress: "new", port: 0)
    XCTAssertEqual(known.phones, [.init(host: "b", hardwareAddress: "new")])
  }

  func testNewAddressFromTrustedAnnouncementWins() async {
    let fake = Fake()
    var env = fake.environment()
    let current = WirelessEndpoint(id: "1", kind: .tlsConnect, serviceName: "mine", host: "new", port: 42001)
    env.endpoints = { [
      .init(id: "2", kind: .tlsPairing, serviceName: "mine", host: "new", port: 42003),
      .init(id: "3", kind: .tlsConnect, serviceName: "other", host: "other", port: 42001), current
    ] }
    env.trusted = { $0 == current.serial }
    env.direct = { host, port, serial in
      XCTAssertEqual(host, current.host)
      XCTAssertEqual(port, current.port)
      XCTAssertEqual(serial, current.serial)
      return current.address
    }
    let result = await WirelessRescue(environment: env).look(allowSearch: false)
    XCTAssertEqual(result?.serial, current.address)
    XCTAssertTrue(fake.tried.isEmpty)
  }

  func testCachedPortRequiresSameHardwareAndNoScan() async {
    let fake = Fake()
    fake.phones = fake.phones.map { .init(host: $0.host, hardwareAddress: $0.hardwareAddress, port: 42001) }
    fake.seen["192.168.0.4"] = "different"
    var env = fake.environment()
    env.direct = { host, port, serial in
      XCTAssertNil(serial)
      return "\(host):\(port)"
    }
    let result = await WirelessRescue(environment: env).look(allowSearch: false)
    XCTAssertEqual(result?.serial, "192.168.0.9:42001")
    XCTAssertTrue(fake.tried.isEmpty)
  }

  func testStalePortFallsBackOnlyOnLaterAttempts() async {
    let fake = Fake()
    let host = "192.168.0.4"
    fake.phones = [.init(host: host, hardwareAddress: fake.seen[host], port: 42001)]
    fake.answers[host] = host + ":42003"
    var env = fake.environment()
    env.direct = { _, _, _ in throw URLError(.cannotConnectToHost) }
    let rescue = WirelessRescue(environment: env)
    let fast = await rescue.look(allowSearch: false)
    XCTAssertNil(fast)
    XCTAssertTrue(fake.tried.isEmpty)
    let later = await rescue.look()
    XCTAssertEqual(later?.serial, fake.answers[host])
    XCTAssertEqual(fake.tried, [host])
  }

  func testStopWhenPhoneConnectsDuringAddressLookup() async {
    let fake = Fake()
    var env = fake.environment()
    env.hardwareAddress = { host in fake.busy = true; return fake.seen[host] }
    env.direct = { _, _, _ in XCTFail(); throw CancellationError() }
    _ = await WirelessRescue(environment: env).look()
    XCTAssertTrue(fake.tried.isEmpty)
  }
}

extension WirelessRescueTests {
  func testFirstAnnouncementAfterIPPairingRequiresHardwareMatch() async {
    let fake = Fake()
    let host = "192.168.0.4"
    fake.announced = [host]
    let service = WirelessEndpoint(id: "1", kind: .tlsConnect, serviceName: "new", host: host, port: 42001)
    var env = fake.environment()
    env.endpoints = { [service] }
    env.direct = { _, _, serial in serial ?? "" }
    let rescue = WirelessRescue(environment: env)
    let first = await rescue.look(allowSearch: false)
    XCTAssertEqual(first?.serial, service.serial)
    fake.seen[host] = "different"
    let wrong = await rescue.look(allowSearch: false)
    XCTAssertNil(wrong)
    XCTAssertTrue(fake.tried.isEmpty)
  }
}
