import CoreGraphics
import Foundation
import ManpingCore
import Synchronization
import XCTest

@testable import ManpingApp

final class VideoFrameCaptureTests: XCTestCase {
  @MainActor
  func testPreparationRereadsAfterQueuedSeekAndSharesDeadline() async throws {
    let queue = DispatchQueue(label: "test.capture.client")
    let samples = Mutex(0)
    let deadline = DispatchTime.now() + .seconds(1)
    let preparation = VideoFramePreparation(deadline: deadline)
    func current() -> Bool { true }
    let result = await preparation.prepare(paused: true, on: queue, current: current) {
      let index = samples.withLock { count in
        count += 1
        return count
      }
      if index == 1 {
        queue.async { samples.withLock { $0 += 1 } }
        return .busy
      }
      guard index == 3 else { return .unavailable }
      return .ready(width: 7680, height: 4320, pts: 4.208333)
    }
    let request = try XCTUnwrap(result)
    XCTAssertEqual(request.width, 3840)
    XCTAssertEqual(request.height, 2160)
    XCTAssertEqual(request.expectedPTS(now: 0), 4.208333)
    XCTAssertEqual(request.deadline, deadline)
  }

  @MainActor
  func testPreparationCancellationAndDeadlineDoNotWaitForClientQueue() async {
    for reason in ["seek", "task", "deadline"] {
      let queue = DispatchQueue(label: "test.capture.stalled")
      queue.suspend()
      defer { queue.resume() }
      let preparation = VideoFramePreparation(
        deadline: .now() + .milliseconds(reason == "deadline" ? 40 : 1000))
      let task = Task { @MainActor in
        await preparation.prepare(paused: true, on: queue, current: { true }) {
          .ready(width: 1280, height: 720, pts: 4.125)
        }
      }
      await Task.yield()
      if reason == "seek" { preparation.cancel() }
      if reason == "task" { task.cancel() }
      let request = await task.value
      XCTAssertNil(request)
      if reason != "deadline" { XCTAssertLessThan(DispatchTime.now(), preparation.deadline) }
    }
  }

  @MainActor
  func testReplacedSurfaceRejectsPreviouslyPreparedPixels() async {
    let current = Mutex(true)
    let preparation = VideoFramePreparation()
    func matches() -> Bool { current.withLock { $0 } }
    let result = await preparation.prepare(
      paused: true, on: DispatchQueue(label: "test.capture.replaced"), current: matches
    ) {
      current.withLock { $0 = false }
      return .ready(width: 1280, height: 720, pts: 4.125)
    }
    XCTAssertNil(result)
  }

  func testPausedReadbackWaitsAcrossRepeatSwapAndFreshPresentation() {
    let request = VideoFrameRequest(width: 1280, height: 720, paused: true)
    var readback = PausedReadback()
    var swap = VideoSwap()
    func action(_ flags: UInt64, _ now: UInt64) -> PausedReadback.Action {
      readback.action(
        for: request, queued: true, attached: true, visible: true, active: false,
        startup: .ready, swapPending: swap.pending, flags: flags, now: now)
    }
    XCTAssertEqual(action(0, 0), .read)  // A previously settled pause is immediate.
    readback.transition(now: 1)
    XCTAssertEqual(action(0, 2), .wait)
    swap.submit(offscreen: true)
    XCTAssertEqual(action(13, 3), .wait)
    XCTAssertTrue(swap.take())
    XCTAssertEqual(action(13, 4), .present)
    readback.transition(now: 5)
    XCTAssertEqual(action(0, 6), .wait)
    XCTAssertEqual(action(9, 7), .present)
    readback.transition(now: 8)
    XCTAssertEqual(action(0, 16_000_007), .wait)
    XCTAssertEqual(action(0, 16_000_008), .read)
    XCTAssertEqual(action(1, request.deadline.uptimeNanoseconds), .cancel)
    XCTAssertFalse(swap.take())
    XCTAssertEqual(swap.offscreenSwaps, 1)
    XCTAssertTrue(request.isPending)
    request.finish(nil)
    XCTAssertEqual(action(0, 16_000_009), .ignore)
  }

  func testPausedReadbackRequiresLiveOwnershipAndMatchingStage() {
    let request = VideoFrameRequest(width: 1280, height: 720, paused: true)
    let readback = PausedReadback()
    func action(
      _ flags: UInt64 = 0, queued: Bool = true, attached: Bool = true, visible: Bool = true,
      active: Bool = false, startup: VideoStartup = .ready
    ) -> PausedReadback.Action {
      readback.action(
        for: request, queued: queued, attached: attached, visible: visible, active: active,
        startup: startup, swapPending: false, flags: flags, now: 0)
    }
    XCTAssertEqual(action(queued: false), .ignore)
    XCTAssertEqual(action(attached: false), .cancel)
    XCTAssertEqual(action(visible: false), .cancel)
    XCTAssertEqual(action(active: true), .cancel)
    XCTAssertEqual(action(startup: .idle), .cancel)
    XCTAssertEqual(action(startup: .opening), .wait)
    XCTAssertEqual(action(startup: .presenting), .wait)
    XCTAssertEqual(action(3, startup: .presenting), .wait)
    XCTAssertEqual(action(1, startup: .presenting), .present)
    XCTAssertEqual(action(3), .present)
    XCTAssertEqual(action(1), .present)
    XCTAssertEqual(action(), .read)
  }

  func testPausedHintExpiresAndAdjacentRequestsCannotSharePixels() {
    func request(_ time: Double, width: Int = 1280, paused: Bool = true) -> VideoFrameRequest {
      VideoFrameRequest(width: width, height: 720, paused: paused, pauseTime: time)
    }
    let frame = request(5)
    XCTAssertEqual(frame.expectedPTS(now: 0), 5)
    XCTAssertTrue(frame.expectedPTS(now: .max).isNaN)
    XCTAssertTrue(request(5, paused: false).expectedPTS(now: 0).isNaN)
    XCTAssertTrue(frame.sharesReadback(with: request(5)))
    XCTAssertFalse(frame.sharesReadback(with: request(5 + 1.0 / 60)))
    XCTAssertFalse(frame.sharesReadback(with: request(5, width: 160)))
    XCTAssertFalse(frame.sharesReadback(with: request(5, paused: false)))
  }

  func testOnlyTheDelayedIdleDrawCanReadBeforeDisplay() {
    let request = VideoFrameRequest(width: 320, height: 180, paused: false)
    let other = VideoFrameRequest(width: 320, height: 180, paused: false)
    func allows(
      _ idle: VideoFrameRequest?, active: Bool = true, paced: Bool = false, flags: UInt64 = 0,
      swapPending: Bool = false
    ) -> Bool {
      request.canReadBeforeDisplay(
        idleRequest: idle, active: active, paced: paced, flags: flags, swapPending: swapPending)
    }
    XCTAssertTrue(allows(request))
    XCTAssertFalse(allows(nil))
    XCTAssertFalse(allows(other))
    XCTAssertFalse(allows(request, active: false))
    XCTAssertFalse(allows(request, paced: true))
    XCTAssertFalse(allows(request, swapPending: true))
    XCTAssertFalse(allows(request, flags: 1))  // PRESENT
    XCTAssertFalse(allows(request, flags: 3))  // PRESENT | REDRAW
    XCTAssertFalse(allows(request, paced: true, flags: 9))  // PRESENT | BLOCK_VSYNC
    let paused = VideoFrameRequest(width: 320, height: 180, paused: true)
    XCTAssertFalse(
      paused.canReadBeforeDisplay(
        idleRequest: paused, active: true, paced: false, flags: 0, swapPending: false))
  }

  func testSeekInvalidatesOutstandingCapturesOnlyWhenACommandIsIssued() {
    for precise in [false, true] {
      let seek = MpvRuntimePlan.seek(24, precise: precise)
      let invalid = MpvRuntimePlan.seek(.nan, precise: precise)
      XCTAssertTrue(PlayerModel.invalidatesCaptures(seek?.first))
      XCTAssertFalse(PlayerModel.invalidatesCaptures(invalid?.first))
    }
    XCTAssertTrue(PlayerModel.invalidatesCaptures("loadfile"))
    XCTAssertTrue(PlayerModel.invalidatesCaptures("stop"))
    XCTAssertFalse(PlayerModel.invalidatesCaptures("sub-add"))
  }

  func testPlayingCaptureWaitsForARealFrameUnlessTheRedrawIsOneToOne() {
    let request = VideoFrameRequest(width: 3840, height: 2160, paused: false)
    XCTAssertNil(
      request.source(paced: false, blocks: false, fresh: false, active: true, exact: false))
    XCTAssertEqual(
      request.source(paced: false, blocks: false, fresh: false, active: true, exact: true),
      .display)
    XCTAssertEqual(
      request.source(paced: false, blocks: false, fresh: true, active: true, exact: false),
      .native)
  }

  func testPacedDrawOnlyBlitsAndPausedCaptureKeepsNativeGeometry() {
    let request = VideoFrameRequest(width: 3840, height: 2160, paused: true)
    XCTAssertEqual(
      request.source(paced: true, blocks: true, fresh: true, active: true, exact: false),
      .display)
    XCTAssertEqual(
      request.source(paced: true, blocks: false, fresh: false, active: true, exact: false),
      .display)
    XCTAssertNil(
      request.source(paced: false, blocks: true, fresh: true, active: false, exact: true))
    XCTAssertEqual(
      request.source(paced: false, blocks: false, fresh: false, active: false, exact: false),
      .native)
  }

  func testSDRImageRetainsTopRowFirstReadback() throws {
    let bytes: [UInt8] = [
      255, 0, 0, 255, 0, 255, 0, 255,
      0, 0, 255, 255, 32, 64, 128, 255,
    ]
    let image = try XCTUnwrap(
      VideoFramePixels(width: 2, height: 2, linear: false) { destination in
        bytes.withUnsafeBytes {
          destination.copyMemory(from: $0.baseAddress!, byteCount: $0.count)
        }
        return true
      }?.image())
    // Only the CGImage owns the provider now.
    XCTAssertEqual(image.width, 2)
    XCTAssertEqual(image.height, 2)
    XCTAssertEqual(image.bytesPerRow, 8)
    XCTAssertEqual(image.bitsPerComponent, 8)
    let data = try XCTUnwrap(image.dataProvider?.data)
    XCTAssertEqual(data as Data, Data(bytes))
  }

  func testLinear2020BecomesSRGBAndClipsHighlights() throws {
    let samples: [Float] = [0, 0, 0, 1, 0.18, 0.18, 0.18, 1, 2, 2, 2, 1]
    let image = try XCTUnwrap(
      VideoFramePixels(width: 3, height: 1, linear: true) { destination in
        samples.withUnsafeBytes {
          destination.copyMemory(from: $0.baseAddress!, byteCount: $0.count)
        }
        return true
      }?.image())
    XCTAssertEqual(image.bitsPerComponent, 8)
    XCTAssertEqual(image.bitsPerPixel, 32)
    let bytes = try XCTUnwrap(image.dataProvider?.data) as Data
    XCTAssertGreaterThanOrEqual(bytes.count, 12)
    for channel in 0..<3 {
      XCTAssertLessThanOrEqual(bytes[channel], 2)
      XCTAssertEqual(Double(bytes[4 + channel]), 118, accuracy: 3)
      XCTAssertGreaterThanOrEqual(bytes[8 + channel], 253)
    }
  }

  func testReadbackFailureDiscardsPixelsAndInvalidGeometrySkipsRead() {
    XCTAssertNil(VideoFramePixels(width: 4, height: 2, linear: false) { _ in false })
    for width in [0, -1, 8193, Int.max] {
      XCTAssertNil(
        VideoFramePixels(width: width, height: 1, linear: true) { _ in
          XCTFail("Invalid width must not allocate or read pixels")
          return true
        })
    }
  }

  func testCancellationBeforeRegistrationRejectsSubmission() {
    let request = VideoFrameRequest(width: 4, height: 2, paused: true)
    request.finish(nil)
    XCTAssertFalse(request.install { _ in XCTFail("Already cancelled") })
    XCTAssertFalse(request.isPending)
  }

  func testConcurrentCompletionAndCancellationResumeOnlyOnce() throws {
    let request = VideoFrameRequest(width: 4, height: 2, paused: false)
    let image = try XCTUnwrap(
      VideoFramePixels(width: 4, height: 2, linear: false) { _ in true }?.image())
    let count = Mutex(0)
    XCTAssertTrue(
      request.install { _ in
        XCTAssertFalse(request.isPending)
        count.withLock { $0 += 1 }
      })
    DispatchQueue.concurrentPerform(iterations: 16) { index in
      request.finish(index.isMultiple(of: 2) ? image : nil)
    }
    XCTAssertEqual(count.withLock { $0 }, 1)
  }
}
