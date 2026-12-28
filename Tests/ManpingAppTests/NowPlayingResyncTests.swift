import XCTest
@testable import ManpingApp

@MainActor final class NowPlayingResyncTests: XCTestCase {
  func testStalledClockResyncsWithoutAnotherTickAndReplacesOldDeadline() async {
    let resync = NowPlayingResync(interval: .milliseconds(10))
    let refreshed = expectation(description: "Refresh the unchanged VOD position")
    resync.afterPublication(live: false) { XCTFail("Superseded deadline") }
    resync.afterPublication(live: false) { refreshed.fulfill() }
    await fulfillment(of: [refreshed], timeout: 2)
  }

  func testLiveAndDetachedSessionsHaveNoPendingResync() async throws {
    let resync = NowPlayingResync(interval: .milliseconds(10))
    resync.afterPublication(live: false) { XCTFail("Replaced VOD session") }
    resync.afterPublication(live: true) { XCTFail("Live has no progress to resync") }
    try await Task.sleep(for: .milliseconds(40))
    resync.afterPublication(live: false) { XCTFail("Detached session") }
    resync.cancel()
    try await Task.sleep(for: .milliseconds(40))
  }
}
