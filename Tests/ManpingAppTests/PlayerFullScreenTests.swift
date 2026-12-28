import AppKit
import XCTest
@testable import ManpingApp

final class PlayerFullScreenTests: XCTestCase {
  @MainActor
  func testDetachedLoadFinishingRetainsTheHostingView() {
    let coordinator = M7PlaybackWindowCoordinator()
    let content = NSView()
    coordinator.present(content: content, mainWindow: nil, hideMain: false, displayMode: "default", onClose: {})
    coordinator.present(content: NSView(), mainWindow: nil, hideMain: false, displayMode: nil, onClose: {})
    XCTAssertTrue(coordinator.window?.contentView === content)
    coordinator.close()
  }

  @MainActor
  func testCompactWindowBecomesPrimaryBeforeEnteringFullScreen() {
    let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 800, height: 500),
      styleMask: [.titled, .resizable], backing: .buffered, defer: false)
    window.level = .floating
    window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
    preparePlaybackWindowForFullScreen(window)
    XCTAssertEqual(window.level, .normal)
    XCTAssertTrue(window.collectionBehavior.contains(.primary))
    XCTAssertFalse(window.collectionBehavior.contains(.fullScreenAuxiliary))
    XCTAssertFalse(window.collectionBehavior.contains(.canJoinAllSpaces))
  }

  @MainActor
  func testCompactWindowRestoresRoleAndFrameAfterExitOrFailedEntry() {
    let coordinator = M7PlaybackWindowCoordinator()
    coordinator.present(content: NSView(), mainWindow: nil, hideMain: false, displayMode: "compact", onClose: {})
    guard let window = coordinator.window else { return XCTFail("Missing playback window") }
    let frame = window.frame
    let notification = Notification(name: NSWindow.willEnterFullScreenNotification, object: window)
    for fails in [false, true] {
      coordinator.windowWillEnterFullScreen(notification)
      XCTAssertEqual(window.level, .normal)
      XCTAssertTrue(window.collectionBehavior.contains(.primary))
      window.setFrameOrigin(NSPoint(x: frame.minX + 20, y: frame.minY + 20))
      if fails { coordinator.windowDidFailToEnterFullScreen(window) }
      else { coordinator.windowDidExitFullScreen(Notification(name: NSWindow.didExitFullScreenNotification, object: window)) }
      XCTAssertEqual(window.frame, frame)
      XCTAssertEqual(window.level, .floating)
      XCTAssertTrue(window.collectionBehavior.contains(.fullScreenAuxiliary))
    }
    coordinator.close()
  }

  @MainActor
  func testOnlyPlaybackRequestsALiveWindowForTheSpaceTransition() {
    let window = NSWindow()
    let transition = PlayerFullScreenTransition { _ in }
    XCTAssertNil(transition.windowsToEnter(window, playing: false))
    XCTAssertNil(transition.windowsToExit(window, playing: true))
    XCTAssertEqual(transition.windowsToEnter(window, playing: true), [window])
    XCTAssertEqual(transition.windowsToExit(window, playing: true), [window])
    XCTAssertNil(transition.windowsToExit(window, playing: false))
    transition.reset()
    XCTAssertNil(transition.windowsToExit(window, playing: true))
  }

  @MainActor
  func testLayoutStaysImmersiveUntilExitCompletesAndFailedExitCanRetry() {
    var immersive = false
    let transition = PlayerFullScreenTransition { immersive = $0 }
    transition.willEnter()
    transition.willExit(playerDisplayID: 4)
    XCTAssertTrue(immersive)
    XCTAssertEqual(transition.exitDisplayID, 4)
    // A failed exit re-establishes full screen; another exit may be on a different display.
    transition.willEnter()
    XCTAssertTrue(immersive)
    XCTAssertNil(transition.exitDisplayID)
    transition.willExit(playerDisplayID: 1)
    XCTAssertEqual(transition.exitDisplayID, 1)
    transition.reset()
    XCTAssertFalse(immersive)
    XCTAssertNil(transition.exitDisplayID)
  }

  func testRestoresOnExternalScreenLeftOfBuiltInDisplay() {
    let screen = NSRect(x: -1920, y: 135, width: 1920, height: 1080)
    let visible = NSRect(x: -1920, y: 185, width: 1856, height: 1000)
    let alreadyRestored = NSRect(x: -1700, y: 215, width: 1280, height: 850)
    XCTAssertEqual(playerExitFrame(alreadyRestored, screen: screen, visible: visible), alreadyRestored)
    let stale = NSRect(x: 80, y: 100, width: 1280, height: 850)
    XCTAssertEqual(playerExitFrame(stale, screen: screen, visible: visible),
                   NSRect(x: -1632, y: 260, width: 1280, height: 850))
  }

  func testExitFramesFitCurrentVisibleScreen() {
    let screen = NSRect(x: 0, y: 0, width: 1440, height: 900)
    let visible = NSRect(x: 0, y: 25, width: 1440, height: 850)
    let cases: [(NSRect, NSRect)] = [
      (NSRect(x: 100, y: 100, width: 800, height: 600), NSRect(x: 100, y: 100, width: 800, height: 600)),
      (NSRect(x: 100, y: 300, width: 800, height: 600), NSRect(x: 100, y: 275, width: 800, height: 600)),
      (screen, visible),
      (NSRect(x: 2000, y: 100, width: 800, height: 600), NSRect(x: 320, y: 150, width: 800, height: 600)),
      (NSRect(x: 0, y: 0, width: 1600, height: 1000), visible),
      (NSRect(x: 1300, y: 100, width: 800, height: 600), NSRect(x: 320, y: 150, width: 800, height: 600)),
    ]
    for (saved, expected) in cases {
      let result = playerExitFrame(saved, screen: screen, visible: visible)
      XCTAssertEqual(result, expected)
      XCTAssertTrue(visible.contains(result), "\(result) outside \(visible)")
    }
  }
}
