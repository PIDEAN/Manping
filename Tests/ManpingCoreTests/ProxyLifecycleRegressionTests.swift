import Foundation
import Network
import Security
import XCTest
@testable import ManpingCore

final class ProxyLifecycleRegressionTests: XCTestCase {
  func testApplySerializesTunnelStartAndStopAndPublishesLatestPath() throws {
    let tunnel = BlockingProxyTunnel()
    let runtime = ProxyRuntime(tunnel: tunnel)
    var config = ProxySettings()
    config.kind = .shadowsocks; config.host = "fixture.invalid"; config.port = 12345
    let first = config
    let started = expectation(description: "first apply returned")
    let stopped = expectation(description: "second apply returned")
    let secondEntered = DispatchSemaphore(value: 0)
    DispatchQueue.global().async {
      defer { started.fulfill() }
      do { try runtime.apply(first, secret: "fixture") } catch { XCTFail("\(error)") }
    }
    defer { tunnel.release.signal() }
    XCTAssertEqual(tunnel.entered.wait(timeout: .now() + 2), .success)
    DispatchQueue.global().async {
      defer { stopped.fulfill() }
      secondEntered.signal()
      do { try runtime.apply(ProxySettings(), secret: nil) } catch { XCTFail("\(error)") }
    }
    XCTAssertEqual(secondEntered.wait(timeout: .now() + 2), .success)
    // Stop must not enter while the preceding start is blocked. The wait is bounded so a
    // regression cannot hang the test; successful completion is checked by the event log.
    XCTAssertEqual(tunnel.stopEntered.wait(timeout: .now() + 0.1), .timedOut)
    tunnel.release.signal()
    wait(for: [started, stopped], timeout: 3)
    XCTAssertEqual(tunnel.events, ["start", "started", "stop"])
    XCTAssertEqual(runtime.current.kind, .none)
    XCTAssertNil(runtime.configuration(.ephemeral))
    XCTAssertFalse(tunnel.isRunning)
    XCTAssertEqual(runtime.currentRevision, 2)
  }

  func testReplacingAuthSessionRetiresOnlyAfterInFlightRequestCompletes() async throws {
    let runtime = ProxyRuntime()
    var settings = ProxySettings()
    settings.kind = .http; settings.host = "fixture.invalid"; settings.port = 10000
    try runtime.apply(settings, secret: nil)
    let retirement = RetirementLog()
    let transport = ProxyAuthTransport(runtime: runtime, makeTransport: { configuration in
      configuration.protocolClasses = [HeldProxyProtocol.self]
      return IsolatedAuthTransport(configuration: configuration, diagnosticLogging: false)
    }, retire: { transport in
      transport.finishTasksAndInvalidate()
      retirement.record()
    })
    let held = URLRequest(url: URL(string: "https://fixture.invalid/held")!)
    let reader = Task { try await transport.send(held) }
    var released = false
    defer { if !released { HeldProxyProtocol.release.signal() } }
    // URLProtocol reports that this task has started before the runtime path is changed.
    let entered = await Task.detached { HeldProxyProtocol.waitForStart() }.value
    XCTAssertTrue(entered)
    settings.port = 10001
    try runtime.apply(settings, secret: nil)
    let response = try await transport.send(URLRequest(url: URL(string: "https://fixture.invalid/new")!))
    XCTAssertEqual(response.body, Data("new".utf8))
    XCTAssertEqual(retirement.count, 0, "the active request still owns the old session")
    HeldProxyProtocol.release.signal(); released = true
    let original = try await reader.value
    XCTAssertEqual(original.body, Data("held".utf8))
    XCTAssertEqual(retirement.count, 1, "the old session is invalidated after its last request")
    try runtime.apply(ProxySettings(), secret: nil)
    do { _ = try await transport.send(held); XCTFail("the removed path must reject requests") } catch {}
    XCTAssertEqual(retirement.count, 2, "removing the proxy also invalidates its session")
  }

  func testUpstreamBackpressureCapsPendingBytesAndRestartsAfterSend() {
    var buffer = SSUpstreamBuffer()
    buffer.append(Data(repeating: 1, count: 4096)) // SOCKS handshake may include payload.
    while let limit = buffer.beginReceive() {
      XCTAssertGreaterThan(limit, 0)
      buffer.finishReceive(data: Data(repeating: 2, count: limit), complete: false)
    }
    XCTAssertEqual(buffer.pending.count, 256 * 1024)
    XCTAssertNil(buffer.beginReceive(), "full pending buffer stops reads until ready")
    let sent = buffer.beginSend()
    XCTAssertEqual(sent.count, 256 * 1024)
    XCTAssertNil(buffer.beginReceive(), "reads stay paused during send")
    buffer.finishSend()
    XCTAssertEqual(buffer.beginReceive(), 65_536)
  }

  func testUpstreamFinalBytesAwaitRemoteAndSendCompletionBeforeClose() {
    var buffer = SSUpstreamBuffer()
    XCTAssertNotNil(buffer.beginReceive())
    let tail = Data([1, 2, 3])
    buffer.finishReceive(data: tail, complete: true)
    XCTAssertNil(buffer.beginReceive())
    XCTAssertFalse(buffer.shouldClose(remoteReady: false))
    XCTAssertFalse(buffer.shouldClose(remoteReady: true))
    XCTAssertEqual(buffer.beginSend(), tail)
    XCTAssertFalse(buffer.shouldClose(remoteReady: true), "EOF never cancels an in-flight send")
    buffer.finishSend()
    XCTAssertTrue(buffer.shouldClose(remoteReady: true))
  }

  func testShadowsocksSaltFailsClosedOnRandomFailure() throws {
    XCTAssertThrowsError(try SSSession.makeSalt(size: 32) { _, _ in errSecAllocate }) {
      XCTAssertEqual($0 as? ShadowsocksError, .randomFailure)
    }
    let salt = try SSSession.makeSalt(size: 16) { size, bytes in
      bytes.initializeMemory(as: UInt8.self, repeating: 17, count: size)
      return errSecSuccess
    }
    XCTAssertEqual(salt, Data(repeating: 17, count: 16))
  }

  func testShadowsocksListenerExplicitlyAcceptsLocalConnectionsOnly() {
    let parameters = ShadowsocksTunnel.listenerParameters()
    XCTAssertTrue(parameters.acceptLocalOnly)
    guard case let .hostPort(host, _)? = parameters.requiredLocalEndpoint else {
      return XCTFail("missing loopback binding")
    }
    XCTAssertEqual(host, .ipv4(.loopback))
  }
}

private final class BlockingProxyTunnel: ProxyTunnel, @unchecked Sendable {
  private let lock = NSLock()
  private var livePort: UInt16 = 0
  private var log: [String] = []
  let entered = DispatchSemaphore(value: 0)
  let release = DispatchSemaphore(value: 0)
  let stopEntered = DispatchSemaphore(value: 0)
  var port: UInt16 { lock.withLock { livePort } }
  var isRunning: Bool { port != 0 }
  var healthy: Bool { isRunning }
  var events: [String] { lock.withLock { log } }
  var onRebuilt: (@Sendable (ShadowsocksTunnel.Config, UInt16) -> Void)?
  func start(_ config: ShadowsocksTunnel.Config) throws -> UInt16 {
    lock.withLock { log.append("start") }
    entered.signal()
    guard release.wait(timeout: .now() + 3) == .success else { throw ShadowsocksError.timeout }
    lock.withLock { log.append("started"); livePort = 4242 }
    return 4242
  }
  func stop() {
    lock.withLock { log.append("stop"); livePort = 0 }
    stopEntered.signal()
  }
  func networkChanged(online: Bool) {}
}

private final class RetirementLog: @unchecked Sendable {
  private let lock = NSLock()
  private var value = 0
  var count: Int { lock.withLock { value } }
  func record() { lock.withLock { value += 1 } }
}

private final class HeldProxyProtocol: URLProtocol, @unchecked Sendable {
  static let started = DispatchSemaphore(value: 0)
  static let release = DispatchSemaphore(value: 0)
  static func waitForStart() -> Bool { started.wait(timeout: .now() + 3) == .success }
  override class func canInit(with request: URLRequest) -> Bool { true }
  override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
  override func startLoading() {
    if request.url?.path == "/held" {
      Self.started.signal()
      DispatchQueue.global().async { [self] in
        if Self.release.wait(timeout: .now() + 5) == .success { respond("held") }
        else { client?.urlProtocol(self, didFailWithError: URLError(.timedOut)) }
      }
    } else { respond("new") }
  }
  private func respond(_ value: String) {
    let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!
    client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
    client?.urlProtocol(self, didLoad: Data(value.utf8))
    client?.urlProtocolDidFinishLoading(self)
  }
  override func stopLoading() {}
}
