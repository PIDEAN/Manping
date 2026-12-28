import XCTest
@testable import ManpingCore

final class AppleLocalModelTests: XCTestCase {
  /// Long prompts are no longer cut silently: every message reaches the model in full and the
  /// on-device budget comes from the SDK, so long material is segmented before it gets here.
  func testConversationIsPassedWholeAndBudgetComesFromTheSDK() {
    let middle = String(repeating: "字", count: 10_000)
    let single = AppleLocalModel.prompt(for: AIConversationRequest(system: "系统规则", messages: [.user("指令开头" + middle + "问题结尾")]))
    XCTAssertEqual(single.instructions, "系统规则")
    XCTAssertEqual(single.prompt, "指令开头" + middle + "问题结尾")
    let turns = AppleLocalModel.prompt(for: AIConversationRequest(system: nil, messages: [.user("一"), .assistant("二"), .user("三")]))
    XCTAssertEqual(turns.instructions, AppleLocalModel.defaultInstructions)
    XCTAssertEqual(turns.prompt, "用户：一\n\n助手：二\n\n用户：三")
    let budget = AppleLocalModel.requestBudget()
    XCTAssertTrue(budget.known)
    XCTAssertGreaterThanOrEqual(budget.contextTokens, 1024)
    XCTAssertLessThan(budget.inputLimit, budget.contextTokens)
  }

  func testSnapshotDeltaPreservesUnicodeScalarExtensions() {
    let snapshots = ["", "中e", "中e\u{301}", "中e\u{301}👩", "中e\u{301}👩\u{1F3FD}",
      "中e\u{301}👩\u{1F3FD}\u{200D}💻", "中e\u{301}👩\u{1F3FD}\u{200D}💻!"]
    let expected = ["中e", "\u{301}", "👩", "\u{1F3FD}", "\u{200D}💻", "!"]
    var output = ""
    for (index, pair) in zip(snapshots, snapshots.dropFirst()).enumerated() {
      let delta = AppleLocalModel.snapshotDelta(previous: pair.0, current: pair.1)
      XCTAssertEqual(Array(delta.unicodeScalars), Array(expected[index].unicodeScalars))
      output += delta
    }
    XCTAssertEqual(Array(output.unicodeScalars), Array(snapshots.last!.unicodeScalars))
  }

  func testSnapshotDeltaUsesExactCommonScalarPrefix() {
    XCTAssertEqual(AppleLocalModel.snapshotDelta(previous: "abc", current: "abc"), "")
    XCTAssertEqual(AppleLocalModel.snapshotDelta(previous: "abc", current: "ab"), "")
    XCTAssertEqual(AppleLocalModel.snapshotDelta(previous: "abc", current: "axc"), "xc")
    // Canonically equivalent Characters may still contain different scalars.
    let delta = AppleLocalModel.snapshotDelta(previous: "前é", current: "前e\u{301}")
    XCTAssertEqual(Array(delta.unicodeScalars), Array("e\u{301}".unicodeScalars))
  }

  func testOnDeviceProviderIsNotAnUpstreamProviderAndNeedsNoKey() {
    XCTAssertFalse(AIProvider.sourceProviders.contains(.appleLocal))
    XCTAssertEqual(AIProviderConfiguration().isConfigured(for: .appleLocal), AppleLocalModel.isAvailable)
  }
}
