import ADBKit

/// Tailscale becoming reachable doesn't cause an ADB device-list event.
/// Retry only the saved, previously verified phone, with one attempt in flight.
@MainActor
public enum MobileReconnect {
  public static func watch(
    shouldConnect: () -> Bool,
    connect: () async throws -> Void,
    publish: () -> Void,
    sleep: (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
  ) async {
    // Let local device discovery finish first.
    var delay: Duration = .seconds(2)
    var failures = 0
    while !Task.isCancelled {
      do { try await sleep(delay) } catch { return }
      guard !Task.isCancelled else { return }
      delay = .seconds(4)
      guard shouldConnect() else { failures = 0; continue }
      do {
        try await connect()
        failures = 0
        // A manual disconnect or local connection may have won the race.
        if !Task.isCancelled, shouldConnect() { publish() }
      } catch is CancellationError {
        return
      } catch TailscaleClient.Failure.network {
        // A sleeping/offline node is normal. No ADB traffic until it returns.
        failures = 0
        delay = .seconds(6)
      } catch TailscaleClient.Failure.wrongPhone, ADBWirelessClient.WirelessError.connectUnverified {
        // Require an explicit retry instead of repeating authorization prompts.
        return
      } catch {
        failures = min(failures + 1, 4)
        delay = .seconds(4 << (failures - 1))
      }
    }
  }
}
