import ManpingCore
import XCTest

@testable import ManpingApp

/// Deliberately ignores cancellation until released, like a late transport callback.
@MainActor private final class StartupGate: CDNRangeFetching {
  private var pending: [String: CheckedContinuation<CDNFetchOutcome, Never>] = [:]
  private var open = false
  private(set) var quick = 0
  private(set) var sustained = 0
  private var arrival: (count: Int, expectation: XCTestExpectation)?

  func fetch(_ url: URL, range: ClosedRange<Int>, timeout: TimeInterval) async -> CDNFetchOutcome {
    if range.lowerBound > 0 {
      sustained += 1
      return outcome(24)
    }
    quick += 1
    if let arrival, quick == arrival.count {
      arrival.expectation.fulfill()
      self.arrival = nil
    }
    if open { return outcome(8) }
    return await withCheckedContinuation { pending[url.host!] = $0 }
  }

  func requests(_ count: Int) -> XCTestExpectation {
    let expected = XCTestExpectation(description: "Received \(count) quick probes")
    if quick >= count { expected.fulfill() } else { arrival = (count, expected) }
    return expected
  }

  func release(_ host: String, mbps: Double) throws {
    try XCTUnwrap(pending.removeValue(forKey: host)).resume(returning: outcome(mbps))
  }

  func releaseAll() {
    open = true
    for reply in pending.values { reply.resume(returning: outcome(8)) }
    pending.removeAll()
  }

  private func outcome(_ mbps: Double) -> CDNFetchOutcome {
    CDNFetchOutcome(
      status: mbps > 0 ? 206 : 503, data: Data(count: 12_000), ttfbMs: 1,
      durationMs: mbps > 0 ? 96 / mbps : 1, totalLength: nil, contentType: nil, error: nil)
  }
}

@MainActor final class CDNStartupTests: XCTestCase {
  private let hosts = CDNCatalog.builtin.map(\.0)

  private func stream(_ bitrate: Int = 6_000_000, host: String? = nil) -> MediaStream {
    MediaStream(
      quality: 80, codec: "avc", url: URL(string: "https://\(host ?? hosts[0])/video.m4s")!,
      bandwidth: bitrate, label: "fixture")
  }

  private func waitForIdle(_ controller: CDNController) async throws {
    for _ in 0..<200 {
      if !controller.probing { return }
      try await Task.sleep(for: .milliseconds(5))
    }
    XCTFail("Background probes did not finish")
  }

  func testMalformedAggregateBitrateCanStillUseTheIssuedStreams() async {
    let controller = CDNController(
      defaults: MemoryPreferences(), fetcher: StartupGate(), pathMonitor: nil)
    defer { controller.detach() }
    let prepared = await controller.prepare(
      video: stream(.max), audio: stream(1), avoidP2P: false, allowProbe: false)
    XCTAssertNotNil(prepared?.audio)
    XCTAssertFalse(controller.probing)
  }

  func testTwoMeasuredPoolMembersStartBeforeSlowTailAndFinishBothRounds() async throws {
    let gate = StartupGate()
    let controller = CDNController(defaults: MemoryPreferences(), fetcher: gate, pathMonitor: nil)
    defer {
      controller.detach()
      gate.releaseAll()
    }
    let ready = expectation(description: "Prepared with slow tail still gated")
    let attempt = Task {
      let prepared = await controller.prepare(
        video: stream(), audio: stream(2_000_000), avoidP2P: false)
      ready.fulfill()
      return prepared
    }
    await fulfillment(of: [gate.requests(4)], timeout: 1)
    try gate.release(hosts[0], mbps: 12)
    // Each replacement request is launched only after the preceding sample was published.
    await fulfillment(of: [gate.requests(5)], timeout: 1)
    XCTAssertEqual(controller.results.map(\.host), [hosts[0]])
    XCTAssertTrue(controller.poolHosts.isEmpty)
    try gate.release(hosts[1], mbps: 1)  // Too slow to join the pool.
    await fulfillment(of: [gate.requests(6)], timeout: 1)
    controller.setDisabled(hosts[2], true)
    try gate.release(hosts[2], mbps: 24)
    await fulfillment(of: [gate.requests(7)], timeout: 1)
    try gate.release(hosts[3], mbps: 0)
    await fulfillment(of: [gate.requests(8)], timeout: 1)
    XCTAssertTrue(controller.poolHosts.isEmpty)
    XCTAssertEqual(controller.results.count, 4)

    try gate.release(hosts[4], mbps: 8)
    await fulfillment(of: [ready], timeout: 0.8)
    let prepared = await attempt.value
    XCTAssertNotNil(prepared?.audio)
    XCTAssertEqual(controller.poolHosts, [hosts[0], hosts[4]])
    XCTAssertTrue(controller.probing)
    XCTAssertEqual(gate.sustained, 0)
    XCTAssertFalse(controller.events.contains { $0.text.contains("测速未在") })

    gate.releaseAll()
    try await waitForIdle(controller)
    XCTAssertEqual(gate.quick, 8)
    // The fastest of the three finalists was disabled while its quick fetch was in flight.
    XCTAssertEqual(gate.sustained, 2)
    XCTAssertEqual(controller.results.filter { $0.stage == .sustained }.count, 2)
    XCTAssertFalse(controller.poolHosts.contains(hosts[2]))
    let cached = await controller.prepare(video: stream(), audio: nil, avoidP2P: false)
    XCTAssertNotNil(cached)
    XCTAssertEqual(gate.quick, 8, "Fresh cache must not launch another round")
  }

  func testHistoricalSpeedCannotSupplyCombinedBitrateAndTimeoutKeepsPartialPool() async throws {
    let gate = StartupGate()
    let controller = CDNController(defaults: MemoryPreferences(), fetcher: gate, pathMonitor: nil)
    defer {
      controller.detach()
      gate.releaseAll()
    }
    let old = hosts.prefix(2).map {
      CDNBenchmarkResult(
        host: $0, ok: true, stage: .sustained, status: 206, bytes: 50_000,
        ttfbMs: 1, durationMs: 10)
    }
    controller.store.saveResults(old, network: "unknown", at: .distantPast)
    _ = await controller.prepare(video: stream(), audio: nil, avoidP2P: false, allowProbe: false)
    XCTAssertEqual(controller.results, old)
    let start = ContinuousClock.now
    let attempt = Task {
      await controller.prepare(video: stream(), audio: stream(2_000_000), avoidP2P: false)
    }
    await fulfillment(of: [gate.requests(4)], timeout: 1)
    try gate.release(hosts[0], mbps: 11)
    try gate.release(hosts[1], mbps: 10)
    await fulfillment(of: [gate.requests(6)], timeout: 1)
    let prepared = await attempt.value
    let elapsed = start.duration(to: .now)
    XCTAssertNotNil(prepared)
    XCTAssertGreaterThanOrEqual(elapsed, .milliseconds(1450))
    XCTAssertLessThan(elapsed, .seconds(3))
    XCTAssertTrue(controller.events.contains { $0.text.contains("测速未在 1.5") })
    XCTAssertTrue(controller.probing)
    XCTAssertEqual(Set(controller.poolHosts), Set(hosts.prefix(2)))
  }

  func testManualHostFinishesOnlyItsOwnProbe() async throws {
    let gate = StartupGate()
    let controller = CDNController(defaults: MemoryPreferences(), fetcher: gate, pathMonitor: nil)
    defer {
      controller.detach()
      gate.releaseAll()
    }
    controller.select(host: hosts[1])
    let attempt = Task { await controller.prepare(video: stream(), audio: nil, avoidP2P: false) }
    await fulfillment(of: [gate.requests(1)], timeout: 1)
    XCTAssertTrue(controller.poolHosts.isEmpty)
    try gate.release(hosts[1], mbps: 1)
    let prepared = await attempt.value
    XCTAssertNotNil(prepared)
    XCTAssertEqual(controller.poolHosts, [hosts[1]])
    XCTAssertEqual(gate.quick, 1)
    XCTAssertEqual(gate.sustained, 0)
  }

  func testDirectPlaybackKeepsFullBudgetWhenOnlyTwoHostsAreKnown() async throws {
    let gate = StartupGate()
    let defaults = MemoryPreferences(values: [MacSettingKey.cdnMultiSource.rawValue: false])
    let controller = CDNController(defaults: defaults, fetcher: gate, pathMonitor: nil)
    defer {
      controller.detach()
      gate.releaseAll()
    }
    let start = ContinuousClock.now
    let attempt = Task { await controller.prepare(video: stream(), audio: nil, avoidP2P: false) }
    await fulfillment(of: [gate.requests(4)], timeout: 1)
    try gate.release(hosts[0], mbps: 15)
    try gate.release(hosts[1], mbps: 24)
    await fulfillment(of: [gate.requests(6)], timeout: 1)
    let prepared = await attempt.value
    XCTAssertGreaterThanOrEqual(start.duration(to: .now), .milliseconds(3450))
    XCTAssertTrue(controller.events.contains { $0.text.contains("测速未在 3.5") })
    XCTAssertEqual(prepared?.video.host, hosts[1])
  }

  func testCancellationReplacementDetachAndNetworkChangeDiscardLateResults() async throws {
    enum Interruption: CaseIterable { case cancel, replace, detach, network }
    for interruption in Interruption.allCases {
      let gate = StartupGate()
      let controller = CDNController(defaults: MemoryPreferences(), fetcher: gate, pathMonitor: nil)
      defer {
        controller.detach()
        gate.releaseAll()
      }
      controller.networkChanged("first", satisfied: true)
      let stopped = expectation(description: "Interrupted by \(interruption)")
      let attempt = Task {
        let prepared = await controller.prepare(video: stream(), audio: nil, avoidP2P: false)
        stopped.fulfill()
        return prepared
      }
      await fulfillment(of: [gate.requests(4)], timeout: 1)
      switch interruption {
      case .cancel: attempt.cancel()
      case .replace:
        let next = await controller.prepare(
          video: stream(host: hosts[7]), audio: nil, avoidP2P: false, allowProbe: false)
        XCTAssertNotNil(next)
      case .detach: controller.detach()
      case .network: controller.networkChanged("second", satisfied: true)
      }
      await fulfillment(of: [stopped], timeout: 0.8)
      let prepared = await attempt.value
      // A path change invalidates the probe results but the UI is still waiting for this load.
      if interruption == .network {
        XCTAssertNotNil(prepared)
        XCTAssertTrue(controller.poolHosts.isEmpty)
      } else {
        XCTAssertNil(prepared)
      }
      gate.releaseAll()
      try await waitForIdle(controller)
      let expectedHost =
        interruption == .replace ? hosts[7] : interruption == .network ? hosts[0] : nil
      XCTAssertEqual(controller.activeHost, expectedHost)
      XCTAssertTrue(controller.results.isEmpty)
      XCTAssertNil(controller.store.results(network: "first"))
      XCTAssertEqual(gate.quick, 4)
      XCTAssertEqual(gate.sustained, 0)
    }
  }
}
