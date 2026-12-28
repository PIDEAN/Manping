#if DEBUG
import AppKit
import Combine
import Foundation
import ManpingCore
import XCTest

@testable import ManpingApp

private struct LiveInteractionNoCredentials: AuthCredentialStore {
  func load() -> [HTTPCookie] { [] }
  func save(_ cookies: [HTTPCookie]) {}
  func loadToken() -> AppToken? { nil }
  func saveToken(_ token: AppToken?) {}
  func clear() {}
}

private struct LiveInteractionOffline: AuthTransport {
  func send(_ request: URLRequest) async throws -> AuthHTTPResponse {
    throw URLError(.notConnectedToInternet)
  }
}

/// No foreground activation, system keyboard events, or connection to a live room.
@MainActor private final class ConfirmationTestWindow: NSWindow {
  var keyForTest = true
  override var isKeyWindow: Bool { keyForTest }
}

@MainActor final class LiveInteractionModelTests: XCTestCase {
  func testReturnMonitorIsScopedToTheMountedKeyWindow() throws {
    _ = NSApplication.shared
    func window() -> ConfirmationTestWindow {
      ConfirmationTestWindow(contentRect: NSRect(x: 0, y: 0, width: 120, height: 80),
        styleMask: .titled, backing: .buffered, defer: false)
    }
    let confirmation = window(), other = window()
    let shield = ConfirmationEnterShield.Shield()
    confirmation.contentView?.addSubview(shield)
    defer { shield.removeFromSuperview() }
    XCTAssertNotNil(shield.monitor)
    // NSApplication does not dispatch key events to unordered windows. Feed the same events
    // directly to the local monitor's filter, without making a test window key on the desktop.
    func press(_ key: UInt16, in target: NSWindow) throws -> NSEvent? {
      let value = key == 36 ? "\r" : key == 76 ? "\u{3}" : "a"
      let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
        timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: target.windowNumber,
        context: nil, characters: value, charactersIgnoringModifiers: value, isARepeat: false, keyCode: key))
      XCTAssertTrue(event.window === target)
      return shield.filterKeyDown(event)
    }
    for key: UInt16 in [36, 76] {
      XCTAssertNil(try press(key, in: confirmation))
      XCTAssertEqual(try press(key, in: other)?.keyCode, key)
    }
    XCTAssertEqual(try press(0, in: confirmation)?.keyCode, 0)
    confirmation.keyForTest = false
    XCTAssertEqual(try press(36, in: confirmation)?.keyCode, 36)
    shield.removeFromSuperview()
    XCTAssertNil(shield.monitor)
    confirmation.keyForTest = true
    XCTAssertEqual(try press(76, in: confirmation)?.keyCode, 76)
  }

  func testGiftLockFollowsTheSelectedSourceSettingsAndRoom() async throws {
    let preferences = MemoryPreferences()
    let session = LiveInteractionSession(
      prepare: { _, _, _ in throw URLError(.notConnectedToInternet) }, pending: LivePendingGiftStore())
    let model = LiveInteractionModel(session: session, fixtures: true, gate: LiveMutationGate(), preferences: preferences)
    let gift = try XCTUnwrap(LiveGift(.object(["id": .integer(1), "price": .integer(100)])))
    XCTAssertTrue(model.paidGiftsLocked)
    XCTAssertFalse(model.paidLockedNotice)
    model.select(gift)
    XCTAssertTrue(model.paidLockedNotice)
    model.bagTab = true
    XCTAssertFalse(model.paidGiftsLocked)
    XCTAssertFalse(model.paidLockedNotice)
    model.bagTab = false
    XCTAssertTrue(model.paidLockedNotice)
    preferences.set(true, forKey: MacSettingKey.liveAllowPaidGifts.rawValue)
    model.reloadSettings()
    XCTAssertFalse(model.paidGiftsLocked)
    XCTAssertFalse(model.paidLockedNotice)
    preferences.set(false, forKey: MacSettingKey.liveAllowPaidGifts.rawValue)
    model.reloadSettings()
    XCTAssertTrue(model.paidGiftsLocked)
    XCTAssertFalse(model.paidLockedNotice)
    model.select(gift)
    model.retire()
    XCTAssertFalse(model.paidLockedNotice)
    XCTAssertNil(model.quote)
  }

  func testIdleSyncDoesNotPublishUnchangedState() async throws {
    let service = BiliService(transport: LiveInteractionOffline(), credentials: LiveInteractionNoCredentials())
    let context = LiveInteractionContext(
      identity: await service.authSnapshot(), accountMid: nil, roomID: 1, anchorID: 2, generation: 1)
    let envelope = try LiveEnvelope.parse(Data(#"{"code":0,"data":{}}"#.utf8))
    let session = LiveInteractionSession(
      prepare: { _, _, _ in { envelope } }, pending: LivePendingGiftStore())
    await session.bind(context)
    let model = LiveInteractionModel(session: session, fixtures: true, gate: LiveMutationGate())
    model.bind(context)
    defer { model.retire() }
    for _ in 0..<200 {
      if model.metadataReady { break }
      try await Task.sleep(for: .milliseconds(5))
    }
    XCTAssertTrue(model.metadataReady)
    await model.sync(context)

    var changes = 0
    let observation = model.objectWillChange.sink { changes += 1 }
    defer { observation.cancel() }
    await model.sync(context)
    await model.sync(context)
    XCTAssertEqual(changes, 0)

    // An actual change is still published, and subsequent reads are again silent.
    let chat = try XCTUnwrap(LiveSuperChat(.object([
      "id": .string("fixture"), "message": .string("hello"),
      "end_time": .integer(Int64(Date().timeIntervalSince1970) + 60),
    ])))
    try await session.mergeSuperChats([chat], expected: context)
    await model.sync(context)
    XCTAssertEqual(model.superChats, [chat])
    XCTAssertEqual(changes, 1)
    await model.sync(context)
    XCTAssertEqual(changes, 1)
  }
}
#endif
