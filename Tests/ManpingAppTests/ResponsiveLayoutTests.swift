import AppKit
import SwiftUI
import XCTest

@testable import ManpingApp

@MainActor final class ResponsiveLayoutTests: XCTestCase {
  func testLiveToolbarUsesFreeSpaceForTheFilterTitleBeforeTheSpacer() throws {
    let row = LiveComposerToolbar {
      Color.clear.frame(width: 154, height: 28)
    } filter: {
      Button {
      } label: {
        LiveComposerActionLabel(title: "已屏蔽送礼", icon: "gift.slash").background(Color.red)
      }.buttonStyle(.plain)
    }
    let renderer = ImageRenderer(content: row)
    renderer.scale = 1
    for width in [340, 216, 340] {
      renderer.proposedSize = ProposedViewSize(width: CGFloat(width), height: nil)
      let image = try XCTUnwrap(renderer.cgImage)
      XCTAssertEqual(image.width, width)
      XCTAssertEqual(image.height, 28)
      let pixels = NSBitmapImageRep(cgImage: image)
      // The icon covers the last 30 pt. Only the full pill reaches 50 pt from the edge.
      XCTAssertGreaterThan(try XCTUnwrap(pixels.colorAt(x: width - 10, y: 14)).alphaComponent, 0.9)
      let title = try XCTUnwrap(pixels.colorAt(x: width - 50, y: 14))
      XCTAssertEqual(title.alphaComponent > 0.9, width == 340)
    }
  }

  func testLiveToolbarAdaptsEachLabelWithoutGrowingItsHeight() throws {
    for (title, icon) in [("已屏蔽送礼", "gift.slash"), ("礼物", "gift"), ("样式", "textformat")] {
      let renderer = ImageRenderer(content: LiveComposerActionLabel(title: title, icon: icon))
      renderer.scale = 1
      renderer.proposedSize = ProposedViewSize(width: 180, height: nil)
      let full = try XCTUnwrap(renderer.cgImage)
      renderer.proposedSize = ProposedViewSize(width: 36, height: nil)
      let compact = try XCTUnwrap(renderer.cgImage)
      XCTAssertEqual(full.height, 28)
      XCTAssertEqual(compact.height, 28)
      XCTAssertLessThanOrEqual(compact.width, 36)
      XCTAssertGreaterThanOrEqual(compact.width, 28)
      XCTAssertGreaterThan(full.width, compact.width)
    }
  }

  func testLiveChildAreaLeavesRoomForTwoCardsWithoutChangingTheSavedSidebars() {
    XCTAssertTrue(LiveAreaLayout.needsMenu(width: 652, main: 240, child: 200))
    XCTAssertTrue(LiveAreaLayout.needsMenu(width: 961, main: 240, child: 200))
    XCTAssertFalse(LiveAreaLayout.needsMenu(width: 962, main: 240, child: 200))
    XCTAssertTrue(LiveAreaLayout.needsMenu(width: 1048, main: 360, child: 320))
    XCTAssertFalse(LiveAreaLayout.needsMenu(width: 1048, main: 240, child: 200))
  }

  func testHighlightsLeaveRoomForTwoCompleteWorks() {
    let minimum = Theme.gridMinimum * 3 + Theme.gridSpacing * 2 + Theme.gridPadding * 2
    for viewport in stride(from: minimum, through: 2000, by: 1) {
      let pinned = SpaceHighlights.pinnedWidth(viewport: viewport)
      let remaining = viewport - Theme.gridPadding * 2 - Theme.gridSpacing - pinned
      XCTAssertGreaterThanOrEqual(pinned, Theme.gridMinimum)
      XCTAssertLessThanOrEqual(pinned, 340)
      XCTAssertGreaterThanOrEqual(remaining, Theme.gridMinimum * 2 + Theme.gridSpacing)
    }
  }

  func testArticleRailNeverCoversBodyAndFitsVertically() {
    XCTAssertFalse(ArticleFormat.roomForRail(CGSize(width: 847, height: 800)))
    XCTAssertFalse(ArticleFormat.roomForRail(CGSize(width: 1000, height: 399)))
    XCTAssertTrue(ArticleFormat.roomForRail(CGSize(width: 848, height: 400)))
  }

  func testFlowLayoutMeasuresLongTextInItsAvailableWidth() {
    let title = String(repeating: "需要换行的标题", count: 12)
    let single = NSHostingView(rootView: Text(title).fixedSize()).fittingSize
    let wrapped = NSHostingView(rootView: FlowLayout { Text(title) }.frame(width: 135)).fittingSize
    XCTAssertEqual(wrapped.width, 135, accuracy: 1)
    XCTAssertGreaterThan(wrapped.height, single.height * 2)
  }

  func testCardHoverWaitsForScrollingAndStopClearsPendingMotion() async throws {
    let grid = CardGridHover()
    let first = CardHoverState()
    let second = CardHoverState()
    grid.contentMoved(to: .zero)
    grid.report(first, frame: CGRect(x: 0, y: 0, width: 100, height: 100))
    grid.report(second, frame: CGRect(x: 0, y: 100, width: 100, height: 100))
    grid.pointer(.active(CGPoint(x: 50, y: 50)))
    XCTAssertTrue(first.hovered)
    XCTAssertFalse(second.hovered)

    grid.scrollPhase(true)
    grid.contentMoved(to: CGPoint(x: 0, y: -100))
    XCTAssertTrue(grid.paused)
    XCTAssertFalse(first.hovered)
    XCTAssertFalse(second.hovered)
    grid.scrollPhase(false)
    XCTAssertTrue(grid.paused)
    XCTAssertFalse(second.hovered)

    let deadline = Date().addingTimeInterval(2)
    while !second.hovered && Date() < deadline {
      try await Task.sleep(for: .milliseconds(10))
    }
    XCTAssertFalse(grid.paused)
    XCTAssertFalse(first.hovered)
    XCTAssertTrue(second.hovered)
    grid.pointer(.ended)
    XCTAssertFalse(second.hovered)

    grid.pointer(.active(CGPoint(x: 50, y: 50)))
    XCTAssertTrue(second.hovered)
    grid.contentMoved(to: .zero)
    grid.stop()
    XCTAssertFalse(first.hovered)
    XCTAssertFalse(second.hovered)
    let stoppedDeadline = Date().addingTimeInterval(0.4)
    while Date() < stoppedDeadline {
      try await Task.sleep(for: .milliseconds(10))
      XCTAssertFalse(first.hovered)
      XCTAssertFalse(second.hovered)
    }
  }

  func testCardHoverKeepsLiveCardsAcrossBatchSweepsAndPrefersLatestOverlap() async throws {
    let grid = CardGridHover()
    grid.contentMoved(to: .zero)
    var discarded: [CardHoverState] = (0..<128).map { _ in CardHoverState() }
    for card in discarded {
      grid.report(card, frame: CGRect(x: -100, y: -100, width: 10, height: 10))
    }
    discarded.removeAll()

    let cards = (0..<384).map { _ in CardHoverState() }
    for (index, card) in cards.enumerated() {
      grid.report(card, frame: CGRect(x: CGFloat(index * 20), y: 0, width: 10, height: 10))
    }
    grid.pointer(.active(CGPoint(x: 5, y: 5)))
    XCTAssertTrue(cards[0].hovered)
    grid.report(cards[383], frame: CGRect(x: 0, y: 0, width: 10, height: 10))
    let deadline = Date().addingTimeInterval(2)
    while !cards[383].hovered && Date() < deadline {
      try await Task.sleep(for: .milliseconds(10))
    }
    XCTAssertFalse(cards[0].hovered)
    XCTAssertTrue(cards[383].hovered)
    grid.pointer(.active(CGPoint(x: 25, y: 5)))
    XCTAssertFalse(cards[383].hovered)
    XCTAssertTrue(cards[1].hovered)
    grid.pointer(.ended)
    XCTAssertFalse(cards[1].hovered)
    grid.stop()
    withExtendedLifetime(cards) {}
  }
}
