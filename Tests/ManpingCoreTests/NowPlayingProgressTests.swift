import XCTest
@testable import ManpingCore

final class NowPlayingProgressTests: XCTestCase {
  private func sample(_ time: Double, at uptime: Double, duration: Double = 120, paused: Bool = false,
    speed: Double = 1.5) -> NowPlayingProgress {
    NowPlayingProgress(time: time, duration: duration, paused: paused, speed: speed, uptime: uptime)
  }

  func testTicksUseLastPublishedPositionUntilSeekOrResync() {
    let last = sample(10, at: 100)
    XCTAssertTrue(last.needsUpdate(since: nil, live: false))
    for tick in 1..<300 {
      let elapsed = Double(tick) / 10
      XCTAssertFalse(sample(10 + elapsed * 1.5, at: 100 + elapsed).needsUpdate(since: last, live: false))
    }
    XCTAssertFalse(sample(14, at: 102).needsUpdate(since: last, live: false))
    XCTAssertTrue(sample(14.01, at: 102).needsUpdate(since: last, live: false))
    XCTAssertTrue(sample(11.99, at: 102).needsUpdate(since: last, live: false))
    XCTAssertTrue(sample(55, at: 130).needsUpdate(since: last, live: false))
  }

  func testPlaybackChangesAndPausedSeeksPublishImmediately() {
    let last = sample(10, at: 100)
    let paused = sample(10, at: 100, paused: true)
    XCTAssertTrue(paused.needsUpdate(since: last, live: false))
    XCTAssertTrue(last.needsUpdate(since: paused, live: false))
    XCTAssertFalse(sample(10, at: 110, paused: true).needsUpdate(since: paused, live: false))
    XCTAssertTrue(sample(12, at: 110, paused: true).needsUpdate(since: paused, live: false))
    XCTAssertTrue(sample(10, at: 100, speed: 2).needsUpdate(since: last, live: false))
    XCTAssertTrue(sample(10, at: 100, duration: 240).needsUpdate(since: last, live: false))
    XCTAssertTrue(last.needsUpdate(since: last, live: false, refreshRequested: true))
  }

  func testLiveIgnoresTimelineAndResyncsOnlyVisibleMetadata() {
    let last = sample(10, at: 100)
    let next = sample(80, at: 150, duration: 240)
    XCTAssertFalse(next.needsUpdate(since: last, live: true))
    XCTAssertTrue(next.needsUpdate(since: last, live: true, refreshRequested: true))
    XCTAssertTrue(sample(10, at: 100, paused: true).needsUpdate(since: last, live: true))
  }
}
