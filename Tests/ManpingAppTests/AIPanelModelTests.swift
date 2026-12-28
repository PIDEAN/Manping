import Foundation
import XCTest
@testable import ManpingApp

@MainActor final class AIPanelModelTests: XCTestCase {
  func testStreamingDeltasPublishAsOneBatchWithoutAnotherEvent() async throws {
    var batches: [String] = []
    let buffer = AITextDeltaBuffer { batches.append($0) }
    let deltas = (0..<100).map { "\($0) " }
    for delta in deltas { buffer.append(delta) }
    XCTAssertTrue(batches.isEmpty)
    // The timer must publish even when the next token is slow or never comes.
    for _ in 0..<200 {
      if !batches.isEmpty { break }
      try await Task.sleep(for: .milliseconds(5))
    }
    XCTAssertEqual(batches, [deltas.joined()])
    buffer.append("tail")
    buffer.flush()
    XCTAssertEqual(batches, [deltas.joined(), "tail"])
  }

  func testFlushPublishesTailOnceAndOldTimerCannotChangeNextRun() async throws {
    var batches: [String] = []
    let buffer = AITextDeltaBuffer { batches.append($0) }
    buffer.append("old")
    buffer.append(" tail")
    buffer.flush()
    buffer.flush()
    XCTAssertEqual(batches, ["old tail"])
    buffer.append("new")
    buffer.append(" run")
    for _ in 0..<200 {
      if batches.count >= 2 { break }
      try await Task.sleep(for: .milliseconds(5))
    }
    XCTAssertEqual(batches, ["old tail", "new run"])
    buffer.flush()
    XCTAssertEqual(batches, ["old tail", "new run"])
  }

  func testRelativeTimeKeepsBothDateFormatsAndRecentLabels() throws {
    let calendar = Calendar.current
    let now = try XCTUnwrap(calendar.date(from: DateComponents(year: 2025, month: 2, day: 10, hour: 12)))
    XCTAssertEqual(AIRelativeTime.text(now.addingTimeInterval(-30), now: now), "刚刚")
    XCTAssertEqual(AIRelativeTime.text(now.addingTimeInterval(-90), now: now), "1 分钟前")
    let sameDay = now.addingTimeInterval(-7200)
    let anotherDay = try XCTUnwrap(calendar.date(byAdding: .day, value: -1, to: now))
    for _ in 0..<3 {
      XCTAssertEqual(AIRelativeTime.text(sameDay, now: now), "10:00")
      XCTAssertEqual(AIRelativeTime.text(anotherDay, now: now), "2 月 9 日")
    }
  }
}
