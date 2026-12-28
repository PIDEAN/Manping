import XCTest
@testable import ManpingCore

final class DownloadAdmissionTests: XCTestCase {
  func testAdmitsUpToTheLimitThenReleasesInArrivalOrder() {
    var admission = DownloadAdmission(limit: 3)
    XCTAssertEqual((1...5).map { admission.enqueue("t\($0)") }, [true, true, true, false, false])
    XCTAssertEqual(admission.active, ["t1", "t2", "t3"])
    XCTAssertEqual(admission.waiting, ["t4", "t5"])

    XCTAssertEqual(admission.remove("t2"), ["t4"])
    XCTAssertEqual(admission.active, ["t1", "t3", "t4"])
    XCTAssertEqual(admission.remove("t1"), ["t5"])
    XCTAssertEqual(admission.remove("t3"), [])
    XCTAssertEqual(admission.active, ["t4", "t5"])
    XCTAssertTrue(admission.waiting.isEmpty)
  }

  func testKnownTaskIsNotAdmittedTwice() {
    var admission = DownloadAdmission(limit: 1)
    XCTAssertTrue(admission.enqueue("a"))
    XCTAssertFalse(admission.enqueue("a"))
    XCTAssertFalse(admission.enqueue("b"))
    XCTAssertFalse(admission.enqueue("b"))
    XCTAssertEqual(admission.waiting, ["b"])
    XCTAssertTrue(admission.contains("a") && admission.contains("b"))
    XCTAssertFalse(admission.contains("c"))
  }

  func testCancellingAWaitingTaskFreesNoSlotAndSkipsIt() {
    var admission = DownloadAdmission(limit: 1)
    _ = admission.enqueue("a"); _ = admission.enqueue("b"); _ = admission.enqueue("c")
    XCTAssertEqual(admission.remove("b"), [])
    XCTAssertEqual(admission.active, ["a"])
    XCTAssertEqual(admission.remove("a"), ["c"])
    XCTAssertFalse(admission.contains("b"))
    // Removing an unknown task changes nothing.
    XCTAssertEqual(admission.remove("zzz"), [])
    XCTAssertEqual(admission.active, ["c"])
  }

  func testFinishedTaskCanBeQueuedAgain() {
    var admission = DownloadAdmission(limit: 1)
    XCTAssertTrue(admission.enqueue("a"))
    XCTAssertEqual(admission.remove("a"), [])
    XCTAssertTrue(admission.enqueue("a"))
  }

  func testLimitIsAtLeastOne() {
    var admission = DownloadAdmission(limit: 0)
    XCTAssertEqual(admission.limit, 1)
    XCTAssertTrue(admission.enqueue("a"))
    XCTAssertFalse(admission.enqueue("b"))
  }

  func testProgressGatePassesHalfPercentStepsAndCompletionOnce() {
    let gate = DownloadProgressGate()
    XCTAssertTrue(gate.admits(0))
    XCTAssertFalse(gate.admits(0.001))
    XCTAssertFalse(gate.admits(0.0049))
    XCTAssertTrue(gate.admits(0.005))
    XCTAssertFalse(gate.admits(0.004))
    XCTAssertFalse(gate.admits(.nan))
    XCTAssertTrue(gate.admits(0.5))
    XCTAssertFalse(gate.admits(0.5))
    // Completion always arrives, even when it is less than a step past the last report.
    XCTAssertTrue(gate.admits(0.999))
    XCTAssertTrue(gate.admits(1))
    XCTAssertFalse(gate.admits(1))
  }

  func testProgressGateThinsADenseStream() {
    let gate = DownloadProgressGate()
    let passed = (0...100_000).filter { gate.admits(Double($0) / 100_000) }.count
    XCTAssertLessThanOrEqual(passed, 202)
    XCTAssertGreaterThanOrEqual(passed, 150)
  }
}
