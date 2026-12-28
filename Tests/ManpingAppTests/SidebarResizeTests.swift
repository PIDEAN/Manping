#if DEBUG
import XCTest

@testable import ManpingApp

final class SidebarResizeTests: XCTestCase {
  func testDragUsesOriginalStoredWidthAndCommitsOnlyOnFinish() {
    var resize = SidebarResizeState()
    let range = 180.0...420.0
    let storedWidth = 240.0
    XCTAssertEqual(resize.displayedWidth(storedWidth: storedWidth, range: range), 240)
    resize.update(storedWidth: storedWidth, translation: 35, range: range)
    XCTAssertEqual(resize.displayedWidth(storedWidth: storedWidth, range: range), 275)
    resize.update(storedWidth: storedWidth, translation: 500, range: range)
    XCTAssertEqual(resize.displayedWidth(storedWidth: storedWidth, range: range), 420)
    resize.update(storedWidth: storedWidth, translation: -100, range: range)
    XCTAssertEqual(resize.displayedWidth(storedWidth: storedWidth, range: range), 180)
    resize.update(storedWidth: storedWidth, translation: 60, range: range)
    XCTAssertEqual(resize.finish(), 300)
    XCTAssertNil(resize.finish(), "the completed width can only be committed once")
    XCTAssertEqual(resize.displayedWidth(storedWidth: 300, range: range), 300)
  }

  func testCancelledDragRestoresStoredWidthAndResetsOrigin() {
    var resize = SidebarResizeState()
    let range = 150.0...320.0
    resize.update(storedWidth: 200, translation: 60, range: range)
    resize.cancel()
    XCTAssertEqual(resize.displayedWidth(storedWidth: 200, range: range), 200)
    XCTAssertNil(resize.finish())
    resize.update(storedWidth: 220, translation: 10, range: range)
    XCTAssertEqual(resize.finish(), 230)
  }

  func testAccessibilityAdjustmentAndStoredWidthAreClamped() {
    let range = 180.0...400.0
    let resize = SidebarResizeState()
    XCTAssertEqual(resize.displayedWidth(storedWidth: 100, range: range), 180)
    XCTAssertEqual(SidebarResizeState.adjustedWidth(240, increment: true, range: range), 260)
    XCTAssertEqual(SidebarResizeState.adjustedWidth(240, increment: false, range: range), 220)
    XCTAssertEqual(SidebarResizeState.adjustedWidth(390, increment: true, range: range), 400)
    XCTAssertEqual(SidebarResizeState.adjustedWidth(185, increment: false, range: range), 180)
  }
}
#endif
