import CSQLite
import Foundation
import XCTest
@testable import ManpingCore

final class M8AIStoreTests: XCTestCase {
  private func turn(_ text: String) -> AITurn {
    AITurn(presetID: "qa", presetName: "问答", question: "q", content: .markdown(text), rawText: text, materials: [.subtitles],
      model: "m", provider: "p")
  }

  func testOwnershipTicketsAndAccountSwitch() throws {
    let store = try AIConversationStore(url: nil)
    XCTAssertEqual(store.currentOwner, AIConversationStore.anonymous)
    try store.switchOwner(to: "mid:1", purgeOthers: true)
    let ticket = store.ticket()
    var thread = AIThread(sourceKey: "video:1:2", title: "t"); thread.turns = [turn("A 的回答")]
    XCTAssertTrue(try store.save(thread, ticket: ticket))
    XCTAssertTrue(try store.save(answer: AIStoredAnswer(content: .markdown("x"), rawText: "x", materials: [], notes: [], createdAt: Date()),
      key: "k", ticket: ticket))
    XCTAssertTrue(try store.save(segment: "seg", key: "s", ticket: ticket))
    XCTAssertEqual(try store.threads(sourceKey: "video:1:2", ticket: ticket).first?.turns.first?.rawText, "A 的回答")
    XCTAssertEqual(try store.segment(key: "s", ticket: ticket), "seg")
    // Another account: old ticket can neither read nor write, and A's rows are gone.
    try store.switchOwner(to: "mid:2", purgeOthers: true)
    XCTAssertFalse(store.isCurrent(ticket))
    XCTAssertEqual(try store.threads(sourceKey: "video:1:2", ticket: ticket), [])
    XCTAssertFalse(try store.save(thread, ticket: ticket))
    XCTAssertNil(try store.answer(key: "k", ticket: store.ticket()))
    try store.switchOwner(to: "mid:1", purgeOthers: true)
    XCTAssertEqual(try store.threads(sourceKey: "video:1:2", ticket: store.ticket()), [])
  }

  func testClearInvalidatesInFlightWritersFirst() throws {
    let store = try AIConversationStore(url: nil)
    let ticket = store.ticket()
    XCTAssertTrue(try store.save(segment: "a", key: "1", ticket: ticket))
    try store.clearAll()
    // A summary that finishes after the clear cannot write its result back.
    XCTAssertFalse(try store.save(segment: "late", key: "2", ticket: ticket))
    XCTAssertNil(try store.segment(key: "1", ticket: store.ticket()))
    XCTAssertNil(try store.segment(key: "2", ticket: store.ticket()))
    let concurrent = store.ticket()
    DispatchQueue.concurrentPerform(iterations: 64) { index in
      if index == 32 { try? store.clearAll() }
      _ = try? store.save(segment: "x\(index)", key: "k\(index)", ticket: concurrent)
    }
    // Every write either landed before the clear (and was deleted) or was rejected after it.
    let after = store.ticket()
    XCTAssertTrue((0..<64).allSatisfy { (try? store.segment(key: "k\($0)", ticket: after)) == nil })
  }

  func testOwnerAndRowsPersistAcrossLaunchesAndExpire() throws {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("ai-store-\(UUID().uuidString).sqlite")
    defer { try? FileManager.default.removeItem(at: url) }
    do {
      let store = try AIConversationStore(url: url)
      try store.switchOwner(to: "mid:9", purgeOthers: true)
      XCTAssertTrue(try store.save(AIThread(sourceKey: "article:1", title: "t", updatedAt: Date(timeIntervalSince1970: 100)), ticket: store.ticket()))
      XCTAssertTrue(try store.save(AIThread(sourceKey: "article:2", title: "t"), ticket: store.ticket()))
    }
    let reopened = try AIConversationStore(url: url)
    XCTAssertEqual(reopened.currentOwner, "mid:9")
    XCTAssertEqual(try reopened.usage().sources, 2)
    try reopened.purge(olderThan: Date(timeIntervalSince1970: 1_000))
    XCTAssertEqual(try reopened.threads(sourceKey: "article:1", ticket: reopened.ticket()), [])
    XCTAssertEqual(try reopened.threads(sourceKey: "article:2", ticket: reopened.ticket()).count, 1)
    let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
    XCTAssertEqual((attributes[.posixPermissions] as? NSNumber)?.intValue, 0o600)
  }

  // The trigger forces an error after earlier statements in the same transaction succeeded.
  // Only temporary fixture databases are opened by this helper.
  private func execute(_ sql: String, in url: URL) throws {
    var db: OpaquePointer?
    let opened = sqlite3_open_v2(url.path, &db, SQLITE_OPEN_READWRITE, nil)
    defer { sqlite3_close(db) }
    guard opened == SQLITE_OK, sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else {
      throw BiliError.dependency("SQLite test fixture failed")
    }
  }

  private let failPurge = "CREATE TRIGGER fail_purge BEFORE DELETE ON segments BEGIN SELECT RAISE(ABORT, 'fixture'); END"
  private let failMeta = "CREATE TRIGGER fail_meta BEFORE INSERT ON meta BEGIN SELECT RAISE(ABORT, 'fixture'); END"

  private func assertRejected(_ ticket: AIConversationStore.Ticket, in store: AIConversationStore, thread: AIThread) throws {
    XCTAssertFalse(store.isCurrent(ticket))
    XCTAssertNil(try store.thread(id: thread.id, ticket: ticket))
    XCTAssertTrue(try store.threads(sourceKey: thread.sourceKey, ticket: ticket).isEmpty)
    XCTAssertNil(try store.answer(key: "a", ticket: ticket))
    XCTAssertNil(try store.segment(key: "s", ticket: ticket))
    XCTAssertFalse(try store.save(thread, ticket: ticket))
    XCTAssertFalse(try store.save(segment: "late", key: "s", ticket: ticket))
    XCTAssertFalse(try store.deleteThread(id: thread.id, ticket: ticket))
  }

  func testSwitchFailureRollsBackRowsAndOwnerAndBlocksAccessUntilRetry() throws {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("ai-store-\(UUID().uuidString).sqlite")
    defer { try? FileManager.default.removeItem(at: url) }
    let store = try AIConversationStore(url: url)
    try store.switchOwner(to: "mid:2", purgeOthers: false)
    XCTAssertTrue(try store.save(segment: "B", key: "s", ticket: store.ticket()))
    try store.switchOwner(to: "mid:1", purgeOthers: false)
    let ticket = store.ticket()
    let thread = AIThread(sourceKey: "video:1:2", title: "old account")
    let answer = AIStoredAnswer(content: .markdown("answer"), rawText: "answer", materials: [], notes: [], createdAt: Date())
    XCTAssertTrue(try store.save(thread, ticket: ticket))
    XCTAssertTrue(try store.save(answer: answer, key: "a", ticket: ticket))
    XCTAssertTrue(try store.save(segment: "segment", key: "s", ticket: ticket))

    try execute(failMeta, in: url)
    XCTAssertThrowsError(try store.switchOwner(to: AIConversationStore.anonymous, purgeOthers: false))
    let afterMetaFailure = store.ticket()
    XCTAssertNotEqual(ticket.generation, afterMetaFailure.generation)
    try assertRejected(ticket, in: store, thread: thread)
    try assertRejected(afterMetaFailure, in: store, thread: thread)
    try execute("DROP TRIGGER fail_meta", in: url)
    try execute(failPurge, in: url)
    XCTAssertThrowsError(try store.switchOwner(to: "mid:2", purgeOthers: true))
    let afterPurgeFailure = store.ticket()
    XCTAssertEqual(store.currentOwner, "mid:1")
    try assertRejected(afterPurgeFailure, in: store, thread: thread)
    XCTAssertThrowsError(try store.usage())
    XCTAssertThrowsError(try store.purge(olderThan: .distantFuture))
    XCTAssertThrowsError(try store.clearAll())
    do {
      let reopened = try AIConversationStore(url: url)
      XCTAssertEqual(reopened.currentOwner, "mid:1")
      XCTAssertEqual(try reopened.thread(id: thread.id, ticket: reopened.ticket()), thread)
      XCTAssertEqual(try reopened.answer(key: "a", ticket: reopened.ticket()), answer)
      XCTAssertEqual(try reopened.segment(key: "s", ticket: reopened.ticket()), "segment")
    }
    // Even a retry that does not request deletion must finish the pending purge.
    XCTAssertThrowsError(try store.switchOwner(to: "mid:2", purgeOthers: false))
    try execute("DROP TRIGGER fail_purge", in: url)
    try store.switchOwner(to: "mid:2", purgeOthers: false)
    XCTAssertEqual(try store.segment(key: "s", ticket: store.ticket()), "B")
    let reopened = try AIConversationStore(url: url)
    XCTAssertEqual(reopened.currentOwner, "mid:2")
    for stale in [ticket, afterMetaFailure, afterPurgeFailure] {
      try assertRejected(stale, in: store, thread: thread)
    }
    try reopened.switchOwner(to: "mid:1", purgeOthers: false)
    XCTAssertNil(try reopened.thread(id: thread.id, ticket: reopened.ticket()))
    XCTAssertNil(try reopened.answer(key: "a", ticket: reopened.ticket()))
    XCTAssertNil(try reopened.segment(key: "s", ticket: reopened.ticket()))
  }

  func testRelaunchAfterFailedSwitchReconcilesTheRolledBackOwner() async throws {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("ai-store-\(UUID().uuidString).sqlite")
    defer { try? FileManager.default.removeItem(at: url) }
    do {
      let store = try AIConversationStore(url: url)
      try store.switchOwner(to: "mid:1", purgeOthers: true)
      XCTAssertTrue(try store.save(segment: "first account", key: "s", ticket: store.ticket()))
      try execute(failPurge, in: url)
      XCTAssertThrowsError(try store.switchOwner(to: "mid:2", purgeOthers: true))
    }
    try execute("DROP TRIGGER fail_purge", in: url)
    let reopened = try AIConversationStore(url: url)
    XCTAssertEqual(reopened.currentOwner, "mid:1")
    let coordinator = AIIdentityCoordinator(store: reopened)
    try await coordinator.apply(mid: nil, state: .needsLogin)
    try await coordinator.apply(mid: 2, state: .appAuthorized)
    XCTAssertEqual(reopened.currentOwner, "mid:2")
    try reopened.switchOwner(to: "mid:1", purgeOthers: false)
    XCTAssertNil(try reopened.segment(key: "s", ticket: reopened.ticket()))
  }

  func testFailedPurgeIsRetriedWhenTargetReturnsToOldOwnerOrChangesAgain() throws {
    for target in ["mid:1", "mid:3"] {
      let url = FileManager.default.temporaryDirectory.appendingPathComponent("ai-store-\(UUID().uuidString).sqlite")
      defer { try? FileManager.default.removeItem(at: url) }
      let store = try AIConversationStore(url: url)
      try store.switchOwner(to: "mid:1", purgeOthers: false)
      let before = store.ticket()
      XCTAssertTrue(try store.save(segment: "A", key: "s", ticket: before))
      try execute(failPurge, in: url)
      XCTAssertThrowsError(try store.switchOwner(to: "mid:2", purgeOthers: true))
      let blocked = store.ticket()
      XCTAssertThrowsError(try store.switchOwner(to: target, purgeOthers: false))
      let retryTicket = store.ticket()
      try execute("DROP TRIGGER fail_purge", in: url)
      try store.switchOwner(to: target, purgeOthers: false)
      XCTAssertEqual(store.currentOwner, target)
      XCTAssertTrue(store.isCurrent(store.ticket()))
      for stale in [before, blocked, retryTicket] {
        XCTAssertFalse(store.isCurrent(stale))
        XCTAssertFalse(try store.save(segment: "late", key: "s", ticket: stale))
      }
      let reopened = try AIConversationStore(url: url)
      XCTAssertEqual(reopened.currentOwner, target)
      try reopened.switchOwner(to: "mid:1", purgeOthers: false)
      XCTAssertNil(try reopened.segment(key: "s", ticket: reopened.ticket()))
    }
  }

  func testCoordinatorLogoutFailureClosesAccessAndSameOwnerEventFinishesClear() async throws {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("ai-store-\(UUID().uuidString).sqlite")
    defer { try? FileManager.default.removeItem(at: url) }
    let store = try AIConversationStore(url: url)
    XCTAssertTrue(try store.save(segment: "anonymous", key: "s", ticket: store.ticket()))
    try store.switchOwner(to: "mid:1", purgeOthers: false)
    let coordinator = AIIdentityCoordinator(store: store)
    try await coordinator.apply(mid: 1, state: .appAuthorized)
    let before = store.ticket()
    XCTAssertTrue(try store.save(segment: "A", key: "s", ticket: before))
    // Fail both deletion and publication in turn. Neither can commit without the other.
    for (trigger, name) in [(failPurge, "fail_purge"), (failMeta, "fail_meta")] {
      try execute(trigger, in: url)
      do {
        try await coordinator.apply(mid: nil, state: .needsLogin)
        XCTFail("Expected logout transaction to fail")
      } catch {}
      let reopened = try AIConversationStore(url: url)
      XCTAssertEqual(reopened.currentOwner, "mid:1")
      XCTAssertEqual(try reopened.segment(key: "s", ticket: reopened.ticket()), "A")
      XCTAssertFalse(store.isCurrent(before))
      XCTAssertNil(try store.segment(key: "s", ticket: store.ticket()))
      try execute("DROP TRIGGER \(name)", in: url)
    }
    let blocked = store.ticket()
    try await coordinator.apply(mid: 1, state: .appAuthorized)
    XCTAssertFalse(store.isCurrent(blocked))
    XCTAssertTrue(store.isCurrent(store.ticket()))
    XCTAssertNil(try store.segment(key: "s", ticket: store.ticket()))
    try store.switchOwner(to: AIConversationStore.anonymous, purgeOthers: false)
    XCTAssertNil(try store.segment(key: "s", ticket: store.ticket()))
  }

  func testPurgeErasesContentAndUsageExcludesFreePagesThenClearCompacts() throws {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("ai-store-\(UUID().uuidString).sqlite")
    defer { try? FileManager.default.removeItem(at: url) }
    let store = try AIConversationStore(url: url)
    let ticket = store.ticket()
    let marker = "AI-STORE-UNIQUE-FIXTURE-RESIDUE"
    let payload = String(repeating: marker, count: 8_192)
    let baseline = try store.usage().bytes
    XCTAssertTrue(try store.save(segment: payload, key: "expired", ticket: ticket, now: Date(timeIntervalSince1970: 1)))
    let expanded = try store.usage().bytes
    let before = try Data(contentsOf: url)
    XCTAssertGreaterThan(expanded, baseline)
    XCTAssertNotNil(before.range(of: Data(marker.utf8)))
    try store.purge(olderThan: Date(timeIntervalSince1970: 2))
    let purged = try Data(contentsOf: url)
    XCTAssertEqual(purged.count, before.count) // No implicit VACUUM on ordinary purges.
    XCTAssertNil(purged.range(of: Data(marker.utf8)))
    XCTAssertEqual(try store.usage().bytes, baseline)
    XCTAssertTrue(try store.save(segment: payload, key: "current", ticket: ticket))
    XCTAssertNotNil(try Data(contentsOf: url).range(of: Data(marker.utf8)))
    try store.clearAll()
    let cleared = try Data(contentsOf: url)
    XCTAssertLessThan(cleared.count, purged.count)
    XCTAssertNil(cleared.range(of: Data(marker.utf8)))
    XCTAssertEqual(try store.usage().bytes, cleared.count)
    XCTAssertNil(try store.segment(key: "current", ticket: store.ticket()))
    XCTAssertFalse(store.isCurrent(ticket))
  }

  func testCoordinatorDistinguishesLaunchLogoutAndSwitch() async throws {
    let store = try AIConversationStore(url: nil)
    try store.switchOwner(to: "mid:1", purgeOthers: true)
    XCTAssertTrue(try store.save(AIThread(sourceKey: "video:1:1", title: "t"), ticket: store.ticket()))
    // A fresh launch: signed out until the saved login is restored. Rows stay, only unreadable.
    let launch = AIIdentityCoordinator(store: store)
    try await launch.apply(mid: nil, state: .needsLogin)
    XCTAssertEqual(store.currentOwner, AIConversationStore.anonymous)
    XCTAssertEqual(try store.threads(sourceKey: "video:1:1", ticket: store.ticket()), [])
    try await launch.apply(mid: 1, state: .appAuthorized)
    XCTAssertEqual(try store.threads(sourceKey: "video:1:1", ticket: store.ticket()).count, 1)
    // Only a revision change (new login flow opened): nothing happens.
    let before = store.ticket()
    try await launch.apply(mid: 1, state: .appAuthorized)
    XCTAssertTrue(store.isCurrent(before))
    // Signing out after the account was active removes everything.
    try await launch.apply(mid: nil, state: .needsLogin)
    try await launch.apply(mid: 1, state: .appAuthorized)
    XCTAssertEqual(try store.threads(sourceKey: "video:1:1", ticket: store.ticket()), [])
    // Switching accounts removes the previous account's rows.
    XCTAssertTrue(try store.save(AIThread(sourceKey: "video:2:2", title: "t"), ticket: store.ticket()))
    try await launch.apply(mid: 2, state: .appAuthorized)
    try await launch.apply(mid: 1, state: .appAuthorized)
    XCTAssertEqual(try store.threads(sourceKey: "video:2:2", ticket: store.ticket()), [])
  }
}
