import Foundation
import XCTest
@testable import ManpingCore

final class MediaRelayRegressionTests: XCTestCase {
  func testRemovedProxyDoesNotCountARejectedHedge() async throws {
    let primaryStarted = expectation(description: "primary fetch started")
    let hedgeEvaluated = expectation(description: "hedge launch evaluated")
    let primaryGate = AsyncStream<Void>.makeStream()
    let timerGate = AsyncStream<Void>.makeStream()
    let direct = GatedRelayFetcher(started: { primaryStarted.fulfill() }, gate: primaryGate.stream)
    let proxied = GatedRelayFetcher()
    let relay = MediaRelay(fetcher: direct, chunkSize: 4096,
      hedgeWait: { _ in for await _ in timerGate.stream { break } },
      hedgeEvaluated: { hedgeEvaluated.fulfill() })
    try await relay.start()
    defer {
      timerGate.continuation.finish(); primaryGate.continuation.finish()
      relay.stop()
    }
    let host = try XCTUnwrap(CDNHost("upos-sz-mirrorhw.bilivideo.com"))
    relay.setHosts([host], seedMbps: [host.name: 500])
    relay.setProxyFetcher(proxied)
    relay.setProxiedHosts([host], seedMbps: [MediaRelay.proxyKey(host.name): 1])
    let local = try XCTUnwrap(relay.register(URL(string: "https://upos-sz-mirrorhw.bilivideo.com/upgcxcode/x.m4s")!))
    let configuration = URLSessionConfiguration.ephemeral
    configuration.httpCookieStorage = nil
    configuration.urlCredentialStorage = nil
    let session = URLSession(configuration: configuration)
    defer { session.invalidateAndCancel() }
    let reader = Task { try await session.data(from: local) }
    await fulfillment(of: [primaryStarted], timeout: 3)
    // The backup was in the scheduling snapshot, but its transport is removed before the
    // timer is delivered. Do not count it as an actual hedge or leave a slot reserved.
    relay.setProxyFetcher(nil)
    timerGate.continuation.yield(())
    await fulfillment(of: [hedgeEvaluated], timeout: 3)
    XCTAssertEqual(relay.snapshot().hedgedRequests, 0)
    XCTAssertEqual(proxied.count, 0)
    primaryGate.continuation.yield(())
    let (body, response) = try await reader.value
    XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200)
    XCTAssertEqual(body.count, 4096)
    XCTAssertEqual(direct.count, 1)
    // Restore the removed route to the statistics view; the rejected reservation must be gone.
    relay.setProxyFetcher(proxied)
    relay.setProxiedHosts([host])
    XCTAssertTrue(relay.snapshot().hosts.allSatisfy { $0.inflight == 0 })
  }

  func testGenuineHedgeCountsOnlyOnceAtFetchBoundary() async throws {
    let primaryStarted = expectation(description: "primary fetch started")
    let backupStarted = expectation(description: "backup fetch started")
    let primaryGate = AsyncStream<Void>.makeStream()
    let timerGate = AsyncStream<Void>.makeStream()
    let primary = GatedRelayFetcher(started: { primaryStarted.fulfill() }, gate: primaryGate.stream)
    let backup = GatedRelayFetcher(started: { backupStarted.fulfill() })
    let relay = MediaRelay(fetcher: primary, chunkSize: 4096,
      hedgeWait: { _ in for await _ in timerGate.stream { break } }, hedgeEvaluated: {})
    try await relay.start()
    defer {
      timerGate.continuation.finish(); primaryGate.continuation.finish()
      relay.stop()
    }
    let host = try XCTUnwrap(CDNHost("upos-sz-mirrorhw.bilivideo.com"))
    relay.setHosts([host], seedMbps: [host.name: 500])
    relay.setProxyFetcher(backup)
    relay.setProxiedHosts([host], seedMbps: [MediaRelay.proxyKey(host.name): 1])
    let local = try XCTUnwrap(relay.register(URL(string: "https://upos-sz-mirrorhw.bilivideo.com/upgcxcode/x.m4s")!))
    let configuration = URLSessionConfiguration.ephemeral
    configuration.httpCookieStorage = nil
    configuration.urlCredentialStorage = nil
    let session = URLSession(configuration: configuration)
    defer { session.invalidateAndCancel() }
    let reader = Task { try await session.data(from: local) }
    await fulfillment(of: [primaryStarted], timeout: 3)
    timerGate.continuation.yield(())
    await fulfillment(of: [backupStarted], timeout: 3)
    XCTAssertEqual(relay.snapshot().hedgedRequests, 1)
    primaryGate.continuation.finish()
    let (body, response) = try await reader.value
    XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200)
    XCTAssertEqual(body.count, 4096)
    XCTAssertEqual(primary.count, 1)
    XCTAssertEqual(backup.count, 1)
    XCTAssertTrue(relay.snapshot().hosts.allSatisfy { $0.inflight == 0 })
  }

  func testRejectedPrimaryLaunchDoesNotStartHedgeTimer() async throws {
    let log = PrimaryLaunchLog()
    let direct = GatedRelayFetcher()
    let proxied = GatedRelayFetcher()
    let relay = MediaRelay(fetcher: direct, chunkSize: 4096,
      hedgeWait: { _ in log.timerStarted() }, hedgeEvaluated: {},
      beforePrimaryLaunch: { relay in
        if log.primaryStarted() == 1 { relay.setProxyFetcher(nil) }
      })
    try await relay.start()
    defer { relay.stop() }
    let host = try XCTUnwrap(CDNHost("upos-sz-mirrorhw.bilivideo.com"))
    relay.setHosts([host], seedMbps: [host.name: 1])
    relay.setProxyFetcher(proxied)
    relay.setProxiedHosts([host], seedMbps: [MediaRelay.proxyKey(host.name): 500])
    let local = try XCTUnwrap(relay.register(URL(string: "https://upos-sz-mirrorhw.bilivideo.com/upgcxcode/x.m4s")!))
    let configuration = URLSessionConfiguration.ephemeral
    configuration.httpCookieStorage = nil
    configuration.urlCredentialStorage = nil
    let session = URLSession(configuration: configuration)
    defer { session.invalidateAndCancel() }
    let (body, response) = try await session.data(from: local)
    XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200)
    XCTAssertEqual(body.count, 4096)
    XCTAssertEqual(log.primaryCount, 2, "a rejected launch retries instead of waiting for a hedge")
    XCTAssertFalse(log.timerAttempts.contains(1), "a failed primary launch has no timer task")
    XCTAssertEqual(relay.snapshot().hedgedRequests, 0)
    XCTAssertEqual(proxied.count, 0)
    XCTAssertEqual(direct.count, 1)
    // Restore the removed route to the statistics view; the rejected reservation must be gone.
    relay.setProxyFetcher(proxied)
    relay.setProxiedHosts([host])
    XCTAssertTrue(relay.snapshot().hosts.allSatisfy { $0.inflight == 0 })
  }

  func testMediaContentTypeRejectsControlCharactersAndNonMediaValues() {
    XCTAssertEqual(MediaRelay.safeMediaContentType("video/mp4"), "video/mp4")
    XCTAssertEqual(MediaRelay.safeMediaContentType("audio/mp4; codecs=mp4a"), "audio/mp4; codecs=mp4a")
    for control: UnicodeScalar in ["\r", "\n", "\0", "\t", "\u{7f}"] {
      XCTAssertNil(MediaRelay.safeMediaContentType("video/mp4" + String(control)))
    }
    XCTAssertNil(MediaRelay.safeMediaContentType("video-not-a-type"))
    XCTAssertNil(MediaRelay.safeMediaContentType("text/html"))
    XCTAssertNil(MediaRelay.safeMediaContentType(nil))
  }
}

private final class GatedRelayFetcher: CDNRangeFetching, @unchecked Sendable {
  private let lock = NSLock()
  private var calls = 0
  private let started: @Sendable () -> Void
  private let gate: AsyncStream<Void>?
  var count: Int { lock.withLock { calls } }

  init(started: @escaping @Sendable () -> Void = {}, gate: AsyncStream<Void>? = nil) {
    self.started = started; self.gate = gate
  }
  func fetch(_ url: URL, range: ClosedRange<Int>, timeout: TimeInterval) async -> CDNFetchOutcome {
    lock.withLock { calls += 1 }
    started()
    if let gate { for await _ in gate { break } }
    if Task.isCancelled {
      return CDNFetchOutcome(status: 0, data: Data(), ttfbMs: 0, durationMs: 0, totalLength: nil, contentType: nil, error: "已取消")
    }
    return CDNFetchOutcome(status: 206, data: Data(repeating: 1, count: range.count), ttfbMs: 1,
      durationMs: 1, totalLength: 4096, contentType: "video/mp4", error: nil)
  }
}

private final class PrimaryLaunchLog: @unchecked Sendable {
  private let lock = NSLock()
  private var primaries = 0
  private var timers: [Int] = []
  func primaryStarted() -> Int { lock.withLock { primaries += 1; return primaries } }
  func timerStarted() { lock.withLock { timers.append(primaries) } }
  var primaryCount: Int { lock.withLock { primaries } }
  var timerAttempts: [Int] { lock.withLock { timers } }
}
