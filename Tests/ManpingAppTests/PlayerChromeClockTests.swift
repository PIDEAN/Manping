import AppKit
import ImageIO
import ManpingCore
import SwiftUI
import XCTest
@testable import ManpingApp

@MainActor private final class ChromeClockProbe: ObservableObject {
  @Published var visible = true
  @Published var override: Double? = nil
  var times: [Double] = []
  var identities: Set<UUID> = []
}

private struct ChromeClockProbeContent: View {
  let clock: PlaybackClock
  @ObservedObject var probe: ChromeClockProbe
  var body: some View {
    PlayerChromeClockReader(clock: clock, override: probe.override) { time in
      ChromeClockProbeLabel(time: time, probe: probe)
    }.playerChromeFade(probe.visible)
  }
}

private struct ChromeClockProbeLabel: View {
  let time: Double
  let probe: ChromeClockProbe
  @State private var identity = UUID()
  var body: some View {
    let _ = probe.times.append(time)
    let _ = probe.identities.insert(identity)
    Text(String(time))
  }
}

@MainActor final class PlayerChromeClockTests: XCTestCase {
  func testTimelineHoverOutlivesActionsAndReadsCurrentWidth() {
    var width: CGFloat = 200
    var fraction: Double?
    weak var oldPlayer: PlayerModel?
    let hover: (HoverPhase) -> Void
    do {
      let player = PlayerModel()
      oldPlayer = player
      // Deliberately retain the player in unrelated actions to detect a captured timeline.
      let timeline = PlaybackTimeline(
        clock: player.clock, duration: 60,
        bufferedAhead: { player.bufferedAhead }, seek: { player.seek($0) })
      hover = timeline.hoverHandler(
        width: Binding(get: { width }, set: { width = $0 }),
        fraction: Binding(get: { fraction }, set: { fraction = $0 }))
    }
    XCTAssertNil(oldPlayer)
    hover(.active(CGPoint(x: 50, y: 0)))
    XCTAssertEqual(fraction, 0.25)
    width = 100
    for (x, expected) in [
      (CGFloat(50), 0.5), (-1, 0), (0, 0), (100, 1), (101, 1),
      (.nan, 0), (.infinity, 0), (-.infinity, 0),
    ] {
      hover(.active(CGPoint(x: x, y: 0)))
      XCTAssertEqual(fraction, expected)
    }
    width = 0
    hover(.active(CGPoint(x: 50, y: 0)))
    XCTAssertEqual(fraction, 0)
    width = 200
    hover(.active(CGPoint(x: 150, y: 0)))
    XCTAssertEqual(fraction, 0.75)
    hover(.ended)
    XCTAssertEqual(fraction, PlaybackTimeline.debugHover)
  }

  func testChapterTimesIncludeHoursAndIgnoreInvalidTimes() {
    XCTAssertEqual(PlaybackTimeline.format(61.5), "01:01")
    XCTAssertEqual(PlaybackTimeline.format(3723), "1:02:03")
    for value in [-1.0, .nan, .infinity, .greatestFiniteMagnitude] {
      XCTAssertEqual(PlaybackTimeline.format(value), "00:00")
    }
  }

  func testTimelineDensityTracksDurationReplacementAndAppend() {
    let player = PlayerModel()
    let lines = (0..<40).map { DanmakuComment(time: Double($0), text: "sample") }
    player.replaceDanmaku(comments: lines)
    let initial = player.danmakuDensity(duration: 100)
    XCTAssertFalse(initial.isEmpty)
    XCTAssertEqual(initial, player.timeline.density(duration: 100))
    XCTAssertEqual(player.danmakuDensity(duration: 100), initial)
    XCTAssertTrue(player.danmakuDensity(duration: .nan).isEmpty)
    XCTAssertEqual(player.danmakuDensity(duration: 40), player.timeline.density(duration: 40))
    player.timeline.append(DanmakuComment(time: 40, text: "last"))
    XCTAssertEqual(player.danmakuDensity(duration: 40), player.timeline.density(duration: 40))
    player.replaceDanmaku(comments: [])
    XCTAssertTrue(player.danmakuDensity(duration: 40).isEmpty)
  }

  func testFrameWriterPreservesDimensionsAndFormatAndReportsWriteFailure() async throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let bitmap = try XCTUnwrap(
      CGContext(
        data: nil, width: 384, height: 216, bitsPerComponent: 8,
        bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
        bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
    let image = try XCTUnwrap(bitmap.makeImage())
    for jpeg in [false, true] {
      let url = folder.appendingPathComponent(jpeg ? "frame.jpg" : "frame.png")
      let saved = await PlaybackFrameWriter.shared.save(image, to: url, jpeg: jpeg)
      XCTAssertTrue(saved)
      let source = try XCTUnwrap(CGImageSourceCreateWithURL(url as CFURL, nil))
      XCTAssertEqual(CGImageSourceGetType(source) as String?, jpeg ? "public.jpeg" : "public.png")
      let result = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
      XCTAssertEqual(result.width, image.width)
      XCTAssertEqual(result.height, image.height)
    }
    let failed = await PlaybackFrameWriter.shared.save(
      image, to: folder.appendingPathComponent("absent/frame.png"), jpeg: false)
    XCTAssertFalse(failed)
  }

  private func settle(_ host: NSView) async throws {
    for _ in 0..<8 {
      host.layoutSubtreeIfNeeded()
      try await Task.sleep(for: .milliseconds(10))
    }
  }

  func testChromeStopsClockRedrawsWhileHiddenAndResumesAtCurrentTime() async throws {
    _ = NSApplication.shared
    let clock = PlaybackClock(), probe = ChromeClockProbe()
    let host = NSHostingView(rootView: ChromeClockProbeContent(clock: clock, probe: probe))
    host.frame = CGRect(x: 0, y: 0, width: 200, height: 100)
    try await settle(host)
    clock.time = 1
    try await settle(host)
    XCTAssertEqual(probe.times.last, 1)

    probe.visible = false
    try await settle(host)
    let hiddenCount = probe.times.count
    for time in 2...4 {
      clock.time = Double(time)
      try await settle(host)
    }
    XCTAssertEqual(probe.times.count, hiddenCount)

    probe.visible = true
    try await settle(host)
    XCTAssertEqual(probe.times.last, 4)
    clock.time = 5
    try await settle(host)
    XCTAssertEqual(probe.times.last, 5)
    XCTAssertEqual(probe.identities.count, 1, "The fade keeps the content mounted")

    probe.override = 42
    try await settle(host)
    XCTAssertEqual(probe.times.last, 42)
    let overrideCount = probe.times.count
    clock.time = 6
    try await settle(host)
    XCTAssertEqual(probe.times.count, overrideCount)
    probe.override = nil
    try await settle(host)
    XCTAssertEqual(probe.times.last, 6)
  }
}
