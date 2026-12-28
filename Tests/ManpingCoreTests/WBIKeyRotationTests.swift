import Foundation
import XCTest

@testable import ManpingCore

private final class Clock: @unchecked Sendable {
  private let lock = NSLock()
  private var value = Date(timeIntervalSince1970: 1_000_000)
  var now: Date { lock.withLock { value } }
  func advance(_ seconds: TimeInterval) { lock.withLock { value += seconds } }
}

private final class NoCredentials: AuthCredentialStore, @unchecked Sendable {
  func load() -> [HTTPCookie] { [] }
  func save(_ cookies: [HTTPCookie]) {}
  func loadToken() -> AppToken? { nil }
  func saveToken(_ value: AppToken?) {}
  func clear() {}
}

/// Serves WBI keys and one signed endpoint; `rejections` answers that many requests with -403.
private actor KeyTransport: AuthTransport {
  var navRequests = 0
  var signedRequests = 0
  var rejections = 0
  private var navFailures = 0
  private var navPaused = false
  private var signedPaused = false
  private var navGates: [Int: CheckedContinuation<Void, Never>] = [:]
  private var signedGates: [Int: CheckedContinuation<Void, Never>] = [:]
  private var navObservers: [(Int, CheckedContinuation<Void, Never>)] = []
  private var signedObservers: [(Int, CheckedContinuation<Void, Never>)] = []
  func reject(_ count: Int) { rejections = count }
  func failNav(_ count: Int) { navFailures = count }
  func pauseNav() { navPaused = true }
  func pauseSigned() { signedPaused = true }
  func stopPausingSigned() { signedPaused = false }
  func releaseNav(_ number: Int) { navGates.removeValue(forKey: number)?.resume() }
  func releaseSigned(_ number: Int) { signedGates.removeValue(forKey: number)?.resume() }
  func resumeNav() {
    navPaused = false
    let gates = navGates
    navGates.removeAll()
    for gate in gates.values { gate.resume() }
  }
  func waitForNav(_ number: Int) async {
    if navRequests >= number { return }
    await withCheckedContinuation { navObservers.append((number, $0)) }
  }
  func waitForSigned(_ number: Int) async {
    if signedRequests >= number { return }
    await withCheckedContinuation { signedObservers.append((number, $0)) }
  }
  func send(_ request: URLRequest) async throws -> AuthHTTPResponse {
    let url = request.url!
    let body: String
    switch url.path {
    case "/x/web-interface/nav":
      navRequests += 1
      let number = navRequests
      if navFailures > 0 {
        navFailures -= 1
        body = #"{"code":-101,"data":{}}"#
      } else {
        body = #"{"code":-101,"data":{"wbi_img":{"img_url":"https://i.example/7cd084941338484aae1ad9425b84077c.png","sub_url":"https://i.example/4932caff0ff746eab6f01bf08b70ac45.png"}}}"#
      }
      let ready = navObservers.filter { number >= $0.0 }
      navObservers.removeAll { number >= $0.0 }
      for (_, observer) in ready { observer.resume() }
      if navPaused { await withCheckedContinuation { navGates[number] = $0 } }
    case "/x/signed":
      signedRequests += 1
      if rejections > 0 {
        rejections -= 1
        body = #"{"code":-403,"message":"访问权限不足"}"#
      } else {
        body = #"{"code":0,"data":{"ok":true}}"#
      }
      let number = signedRequests
      let ready = signedObservers.filter { number >= $0.0 }
      signedObservers.removeAll { number >= $0.0 }
      for (_, observer) in ready { observer.resume() }
      if signedPaused { await withCheckedContinuation { signedGates[number] = $0 } }
    default:
      throw URLError(.badServerResponse)
    }
    return AuthHTTPResponse(body: Data(body.utf8),
      response: HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!)
  }
}

private extension BiliService {
  /// The signed JSON call, reduced to a Sendable answer for the test.
  func signedOK() async throws -> Bool { try await json("/x/signed", signed: true)["ok"] as? Bool ?? false }
  /// The raw-body path callers use to read envelope codes themselves.
  func rawCode() async throws -> Int {
    let body = try await wbiSignedBody("/x/signed", params: [:], expectedIdentity: authSnapshot())
    return (try JSONSerialization.jsonObject(with: body) as? [String: Any])?["code"] as? Int ?? -1
  }
}

final class WBIKeyRotationTests: XCTestCase {
  func testMixinRejectsMalformedAndNonASCIIKeys() throws {
    let valid = String(repeating: "a", count: 32)
    for (image, sub) in [
      (String(repeating: "a", count: 31), valid),
      (String(repeating: "a", count: 30) + "é", valid),
      (valid, String(repeating: "b", count: 28) + "😀"),
    ] {
      XCTAssertThrowsError(try WBI.mixinKey(imageKey: image, subKey: sub)) { error in
        guard case BiliError.invalidResponse = error else {
          return XCTFail("Unexpected error: \(error)")
        }
      }
    }
  }

  #if DEBUG
  // Wait for registration, not a guessed delay before releasing the fixture transport.
  private func waitForWaiters(_ count: Int, service: BiliService) async throws {
    for _ in 0..<200 {
      if await service.wbiRefreshWaitersForTesting == count { return }
      try await Task.sleep(for: .milliseconds(5))
    }
    XCTFail("Expected \(count) WBI waiters")
  }

  func testConcurrentRefreshSharesFailureAndNextAttemptRecovers() async throws {
    let transport = KeyTransport()
    await transport.failNav(1)
    await transport.pauseNav()
    let service = BiliService(transport: transport, credentials: NoCredentials())
    let first = Task { try await service.refreshKeys() }
    await transport.waitForNav(1)
    let second = Task { try await service.refreshKeys() }
    try await waitForWaiters(2, service: service)
    await transport.resumeNav()
    for waiter in [first, second] {
      do {
        try await waiter.value
        XCTFail("Missing keys should fail all waiters")
      } catch BiliError.invalidResponse {}
    }
    let failedFetches = await transport.navRequests
    XCTAssertEqual(failedFetches, 1)
    try await service.refreshKeys()
    let recoveredFetches = await transport.navRequests
    XCTAssertEqual(recoveredFetches, 2)
  }

  func testConcurrentSignedCallsShareRefreshWhenOneWaiterCancels() async throws {
    let transport = KeyTransport()
    await transport.pauseNav()
    let service = BiliService(transport: transport, credentials: NoCredentials())
    let first = Task { try await service.signedOK() }
    await transport.waitForNav(1)
    let second = Task { try await service.signedOK() }
    try await waitForWaiters(2, service: service)
    first.cancel()
    await transport.resumeNav()
    do {
      _ = try await first.value
      XCTFail("Cancelled waiter should fail")
    } catch is CancellationError {}
    let ok = try await second.value
    XCTAssertTrue(ok)
    let fetches = await transport.navRequests
    let signed = await transport.signedRequests
    XCTAssertEqual(fetches, 1)
    XCTAssertEqual(signed, 1)
  }

  func testOldIdentityFlightCannotClearReplacementFlight() async throws {
    let transport = KeyTransport()
    await transport.pauseNav()
    let service = BiliService(transport: transport, credentials: NoCredentials())
    let old = Task { try await service.refreshKeys() }
    await transport.waitForNav(1)
    _ = await service.beginLogin()
    let new = Task { try await service.refreshKeys() }
    await transport.waitForNav(2)
    await transport.releaseNav(1)
    do {
      try await old.value
      XCTFail("Old identity must cancel")
    } catch is CancellationError {}
    let joining = Task { try await service.refreshKeys() }
    try await waitForWaiters(2, service: service)
    await transport.resumeNav()
    try await new.value
    try await joining.value
    let ok = try await service.signedOK()
    XCTAssertTrue(ok)
    let fetches = await transport.navRequests
    XCTAssertEqual(fetches, 2)
  }
  #endif

  func testLateRejectionDoesNotInvalidateNewKeysAcrossSignedPaths() async throws {
    let transport = KeyTransport()
    let service = BiliService(transport: transport, credentials: NoCredentials())
    try await service.refreshKeys()
    await transport.pauseSigned()
    await transport.reject(2)
    let json = Task { try await service.signedOK() }
    await transport.waitForSigned(1)
    let raw = Task { try await service.rawCode() }
    await transport.waitForSigned(2)
    await transport.stopPausingSigned()
    await transport.releaseSigned(1)
    let jsonOK = try await json.value
    XCTAssertTrue(jsonOK)
    // The next response still belongs to the old generation, although the cache was refreshed.
    await transport.releaseSigned(2)
    let rawCode = try await raw.value
    XCTAssertEqual(rawCode, 0)
    let fetches = await transport.navRequests
    let signed = await transport.signedRequests
    XCTAssertEqual(fetches, 2)
    XCTAssertEqual(signed, 4)
  }

  func testKeysAreFetchedAgainAfterTheyExpire() async throws {
    let clock = Clock(), transport = KeyTransport()
    let service = BiliService(transport: transport, credentials: NoCredentials(), now: { clock.now })
    _ = try await service.signedOK()
    _ = try await service.signedOK()
    var fetches = await transport.navRequests
    XCTAssertEqual(fetches, 1, "fresh keys are reused")

    clock.advance(BiliService.wbiKeyLifetime + 1)
    _ = try await service.signedOK()
    fetches = await transport.navRequests
    XCTAssertEqual(fetches, 2, "keys older than their lifetime are fetched again")
  }

  func testRejectedSignatureRefreshesKeysAndRetriesOnce() async throws {
    let clock = Clock(), transport = KeyTransport()
    let service = BiliService(transport: transport, credentials: NoCredentials(), now: { clock.now })
    _ = try await service.signedOK()
    await transport.reject(1)
    let ok = try await service.signedOK()
    XCTAssertTrue(ok)
    let fetches = await transport.navRequests, requests = await transport.signedRequests
    XCTAssertEqual(fetches, 2, "the rejection fetched new keys")
    XCTAssertEqual(requests, 3)

    await transport.reject(1)
    let code = try await service.rawCode()
    XCTAssertEqual(code, 0, "the raw-body path refreshes and retries once too")
    let rawFetches = await transport.navRequests
    XCTAssertEqual(rawFetches, 3)

    await transport.reject(2)
    do {
      _ = try await service.signedOK()
      XCTFail("a second rejection is reported, not retried again")
    } catch BiliError.api(let code, _) {
      XCTAssertEqual(code, -403)
    }
  }
}
