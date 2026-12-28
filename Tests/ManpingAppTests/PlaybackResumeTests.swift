import ManpingCore
import XCTest

@testable import ManpingApp

@MainActor final class PlaybackResumeTests: XCTestCase {
  func testPooledDrawableNeedsOneSuccessfulScreenDrawFromCurrentBindingAndLoad() throws {
    var handoff = VideoHandoff()
    let first = UUID()
    let second = UUID()
    var ticket: UUID?
    let reveal: @MainActor @Sendable (UUID) -> Void = { ticket = $0 }
    XCTAssertFalse(handoff.bind(player: first, reveal: reveal))
    handoff.unbind()
    XCTAssertFalse(handoff.bind(player: first, reveal: reveal))
    handoff.unbind()
    XCTAssertTrue(handoff.bind(player: second, reveal: reveal))
    for result: Int32 in [-1, 0] {
      XCTAssertNil(handoff.screenDraw(result: result, audioOnly: false))
    }
    XCTAssertNil(handoff.screenDraw(result: 1, audioOnly: true))
    let oldLoad = try XCTUnwrap(handoff.screenDraw(result: 1, audioOnly: false))
    XCTAssertNil(handoff.screenDraw(result: 1, audioOnly: false))
    handoff.invalidate()
    let oldSurface = try XCTUnwrap(handoff.screenDraw(result: 1, audioOnly: false))
    oldLoad()
    XCTAssertFalse(handoff.confirm(try XCTUnwrap(ticket)))
    handoff.unbind()
    XCTAssertNil(handoff.screenDraw(result: 1, audioOnly: false))
    XCTAssertTrue(handoff.bind(player: second, reveal: reveal))
    let current = try XCTUnwrap(handoff.screenDraw(result: 1, audioOnly: false))
    oldSurface()
    XCTAssertFalse(handoff.confirm(try XCTUnwrap(ticket)))
    current()
    XCTAssertTrue(handoff.confirm(try XCTUnwrap(ticket)))
    XCTAssertFalse(handoff.confirm(try XCTUnwrap(ticket)))
    XCTAssertNil(handoff.screenDraw(result: 1, audioOnly: false))
    handoff.unbind()
    XCTAssertFalse(handoff.bind(player: second, reveal: reveal))
    XCTAssertTrue(handoff.bind(player: UUID(), reveal: reveal))
  }

  func testPlaybackPollCoalescesOnlyUnchangedLayerState() {
    var state = VideoPlaybackState()
    XCTAssertTrue(state.update(active: false, requestedVideo: true, audioOnly: false))
    XCTAssertFalse(state.update(active: false, requestedVideo: false, audioOnly: false))
    XCTAssertTrue(state.update(active: true, requestedVideo: false, audioOnly: false))
    XCTAssertFalse(state.update(active: true, requestedVideo: false, audioOnly: false))
    XCTAssertTrue(state.update(active: true, requestedVideo: true, audioOnly: false))
    XCTAssertTrue(state.videoNeeded)
    XCTAssertFalse(state.update(active: true, requestedVideo: true, audioOnly: false))
    state.suspendOffscreen()
    XCTAssertTrue(state.active)
    XCTAssertFalse(state.requestedVideo)
    XCTAssertFalse(state.videoNeeded)
    XCTAssertTrue(state.update(active: true, requestedVideo: true, audioOnly: false))
    XCTAssertTrue(state.update(active: true, requestedVideo: true, audioOnly: true))
    XCTAssertFalse(state.videoNeeded)
    XCTAssertFalse(state.update(active: true, requestedVideo: false, audioOnly: true))
    XCTAssertFalse(state.requestedVideo)
    XCTAssertTrue(state.update(active: true, requestedVideo: false, audioOnly: false))
    XCTAssertTrue(state.update(active: false, requestedVideo: false, audioOnly: false))
    XCTAssertFalse(state.active)
  }

  func testAudioOnlyStopsBothClocksWithoutStarvingUnselectedStartup() {
    for smooth in [false, true] {
      var clock = OffscreenVideoClock()
      func configure(exposed: Bool, video: Bool, audioOnly: Bool) {
        clock.configure(
          attached: true, exposed: exposed, active: true, smooth: smooth, refresh: 60,
          visible: exposed, videoNeeded: video, audioOnly: audioOnly)
      }
      configure(exposed: true, video: false, audioOnly: false)
      XCTAssertTrue(clock.usesDisplayLink)
      configure(exposed: true, video: true, audioOnly: true)
      XCTAssertFalse(clock.usesDisplayLink)
      XCTAssertFalse(clock.ownsVideo)
      configure(exposed: false, video: true, audioOnly: true)
      XCTAssertFalse(clock.ownsVideo)
      XCTAssertFalse(clock.running)
      XCTAssertFalse(clock.eventDriven)
      configure(exposed: false, video: true, audioOnly: false)
      XCTAssertTrue(clock.ownsVideo)
      XCTAssertEqual(clock.running, smooth)
      configure(exposed: false, video: false, audioOnly: true)
      XCTAssertFalse(clock.ownsVideo)
      XCTAssertFalse(clock.running)
      configure(exposed: true, video: false, audioOnly: false)
      XCTAssertTrue(clock.usesDisplayLink)
    }
  }

  func testPausedUpdatesRequireReadableReadySurfaceAndLiveTicket() {
    var gate = VideoUpdateGate()
    for stage in [VideoStartup.idle, .opening, .presenting, .ready] {
      for readable in [false, true] {
        for smooth in [false, true] {
          gate.configure(
            exposed: false, active: false, smooth: smooth, readable: readable, startup: stage)
          XCTAssertEqual(gate.paused, readable && stage == .ready)
          XCTAssertFalse(gate.acceptsPaused(gate.revision, requested: false))
          XCTAssertEqual(gate.acceptsPaused(gate.revision, requested: true), gate.paused)
        }
      }
    }
    let paused = gate.revision
    gate.configure(exposed: true, active: true, smooth: true, readable: true, startup: .ready)
    XCTAssertFalse(gate.acceptsPaused(paused, requested: true))
    XCTAssertFalse(gate.acceptsPaused(gate.revision, requested: true))
    gate.configure(exposed: true, active: false, smooth: true, readable: true, startup: .ready)
    XCTAssertTrue(gate.acceptsPaused(gate.revision, requested: true))
    XCTAssertFalse(gate.acceptsPaused(paused, requested: true))
    gate.invalidate()
    XCTAssertFalse(gate.acceptsPaused(paused, requested: true))
  }

  func testHiddenStartupGrantsOnlyOneFreshSyncedPresentationWithoutAClock() {
    func eligible(
      _ flags: UInt64 = 9, stage: VideoStartup = .presenting, attached: Bool = true,
      visible: Bool = false, active: Bool = false, pending: Bool = false, consumed: Bool = false
    ) -> Bool {
      stage.allowsHiddenFirstFrame(
        flags: flags, attached: attached, visible: visible, active: active, swapPending: pending,
        consumed: consumed)
    }
    XCTAssertTrue(eligible())
    for flags: UInt64 in [0, 1, 3, 5, 11, 13, 17] { XCTAssertFalse(eligible(flags)) }
    for stage in [VideoStartup.idle, .opening, .ready] { XCTAssertFalse(eligible(stage: stage)) }
    XCTAssertFalse(eligible(attached: false))
    XCTAssertFalse(eligible(visible: true))
    XCTAssertFalse(eligible(active: true))
    XCTAssertFalse(eligible(pending: true))
    XCTAssertFalse(eligible(consumed: true))
  }

  func testNewLoadBlocksRetainedFrameWithoutBlockingFirstPresentation() {
    let ticket = VideoUpdateGate()
    XCTAssertTrue(
      ticket.acceptsRestore(
        ticket.revision, exposed: true, active: false, flags: 0, swapPending: false))
    for flags: UInt64 in [0, 1, 3, 9, 13] {
      XCTAssertFalse(VideoStartup.idle.allowsDisplay(flags: flags))
      XCTAssertFalse(VideoStartup.opening.allowsDisplay(flags: flags))
      XCTAssertTrue(VideoStartup.ready.allowsDisplay(flags: flags))
    }
    for flags: UInt64 in [0, 3, 5, 13, 17] {
      XCTAssertFalse(VideoStartup.presenting.allowsDisplay(flags: flags))
    }
    XCTAssertTrue(VideoStartup.presenting.allowsDisplay(flags: 1))
    XCTAssertTrue(VideoStartup.presenting.allowsDisplay(flags: 9))
  }

  func testStartupRefreshRequiresCurrentExposedPlayback() {
    let tick = VideoRefresh(revision: 4, sequence: 7)
    func slot(
      revision: Int = 4, stage: VideoStartup = .presenting, attached: Bool = true,
      visible: Bool = true, exposed: Bool = true, active: Bool = true, video: Bool = true
    ) -> VideoRefresh? {
      tick.startupSlot(
        revision: revision, startup: stage, attached: attached, visible: visible,
        exposed: exposed, active: active, videoNeeded: video)
    }
    XCTAssertEqual(slot()?.sequence, 7)
    for stage in [VideoStartup.idle, .opening, .ready] { XCTAssertNil(slot(stage: stage)) }
    XCTAssertNil(slot(revision: 5))
    XCTAssertNil(slot(attached: false))
    XCTAssertNil(slot(visible: false))
    XCTAssertNil(slot(exposed: false))
    XCTAssertNil(slot(active: false))
    XCTAssertNil(slot(video: false))
  }

  func testStartupRedrawRechecksOnlyAfterItsOwnSwapAndReportsOnlySuccess() {
    let first = VideoRefresh(revision: 4, sequence: 7)
    let next = VideoRefresh(revision: 4, sequence: 8)
    var swap = VideoSwap()
    var events: [String] = []
    func drain(_ tick: VideoRefresh?, flags: UInt64 = 3, result: Int32 = 1) -> [String] {
      events.removeAll()
      swap.drainDisplay(
        refresh: tick, report: { events.append("swap") },
        flags: {
          events.append("flags")
          return flags
        },
        redraw: {
          events.append("draw")
          return result
        })
      return events
    }
    XCTAssertEqual(drain(next), [])
    for result: Int32 in [-1, 0, 1] {
      swap.completeDisplay(1, flags: 1, refresh: first)
      XCTAssertEqual(drain(first), [])
      XCTAssertTrue(swap.pending)
      let expected = ["swap", "flags", "draw"] + (result > 0 ? ["swap"] : [])
      XCTAssertEqual(drain(next, result: result), expected)
      XCTAssertFalse(swap.pending)
      XCTAssertEqual(drain(next), [])
    }
    for flags: UInt64 in [0, 1, 5, 9, 11, 13, 19] {
      swap.completeDisplay(1, flags: 9, refresh: first)
      XCTAssertEqual(drain(next, flags: flags), ["swap", "flags"])
    }
    swap.completeDisplay(1, flags: 9, refresh: first)
    XCTAssertEqual(drain(nil), ["swap"])
    XCTAssertFalse(swap.allowsRepeat(flags: 13, refresh: next))
    swap.completeDisplay(1, flags: 9, refresh: first)
    XCTAssertEqual(drain(VideoRefresh(revision: 5, sequence: 8)), ["swap"])
    XCTAssertFalse(swap.allowsRepeat(flags: 13, refresh: next))
    swap.completeDisplay(1, flags: 9, refresh: nil)
    XCTAssertEqual(drain(next), ["swap"])
    XCTAssertFalse(swap.allowsRepeat(flags: 13, refresh: next))
    swap.completeDisplay(1, flags: 9, refresh: first)
    XCTAssertTrue(swap.take(swap.revision))
    XCTAssertFalse(swap.allowsRepeat(flags: 13, refresh: next))
    swap.completeDisplay(1, flags: 9, refresh: first)
    XCTAssertEqual(drain(next), ["swap", "flags", "draw", "swap"])
    XCTAssertFalse(swap.allowsRepeat(flags: 13, refresh: next))
    swap.submit(offscreen: true)
    XCTAssertEqual(drain(next), ["swap"])
    XCTAssertEqual(swap.offscreenSwaps, 1)
    XCTAssertEqual(swap.offscreenSkipSwaps, 0)
  }

  func testStartupRepeatsRequireSuccessfulSyncedDrawAndALaterRefresh() {
    let first = VideoRefresh(revision: 4, sequence: 7)
    let next = VideoRefresh(revision: 4, sequence: 8)
    let later = VideoRefresh(revision: 4, sequence: 9)
    var swap = VideoSwap()
    func drain(_ tick: VideoRefresh) {
      var reports = 0
      swap.drainDisplay(
        refresh: tick, report: { reports += 1 }, flags: { 13 },
        redraw: {
          XCTFail("A repeat must go through CA")
          return 1
        })
      XCTAssertEqual(reports, 1)
    }
    XCTAssertFalse(swap.allowsRepeat(flags: 13, refresh: first))
    for flags: UInt64 in [0, 1, 3, 5, 11, 13, 25] {
      swap.completeDisplay(1, flags: flags, refresh: first)
      drain(next)
      XCTAssertFalse(swap.allowsRepeat(flags: 13, refresh: next))
    }
    for result: Int32 in [-1, 0] {
      swap.completeDisplay(result, flags: 9, refresh: first)
      XCTAssertFalse(swap.pending)
      XCTAssertFalse(swap.allowsRepeat(flags: 13, refresh: next))
    }
    swap.completeDisplay(1, flags: 9, refresh: first)
    XCTAssertFalse(swap.allowsRepeat(flags: 13, refresh: next))
    drain(next)
    XCTAssertFalse(swap.allowsRepeat(flags: 13, refresh: nil))
    XCTAssertFalse(swap.allowsRepeat(flags: 13, refresh: first))
    XCTAssertFalse(swap.allowsRepeat(flags: 13, refresh: VideoRefresh(revision: 5, sequence: 8)))
    for flags: UInt64 in [0, 1, 3, 5, 9, 11, 15, 29] {
      XCTAssertFalse(swap.allowsRepeat(flags: flags, refresh: next))
    }
    // pump, canDraw and draw revalidate the same slot without consuming it early.
    for _ in 0..<3 { XCTAssertTrue(swap.allowsRepeat(flags: 13, refresh: next)) }
    swap.completeDisplay(1, flags: 13, refresh: next)
    XCTAssertFalse(swap.allowsRepeat(flags: 13, refresh: later))
    drain(later)
    XCTAssertFalse(swap.allowsRepeat(flags: 13, refresh: next))
    XCTAssertTrue(swap.allowsRepeat(flags: 13, refresh: later))
    swap.forgetStartup()
    XCTAssertFalse(swap.allowsRepeat(flags: 13, refresh: later))
    XCTAssertEqual(swap.offscreenSwaps, 0)
  }

  func testOffscreenSkipRequiresTwoSmallDrawsAndStableCadence() {
    var clock = OffscreenVideoClock()
    var swap = VideoSwap()
    func eligible(_ flags: UInt64 = 1, capture: Bool = false, pending: Bool = false) -> Bool {
      clock.canSkip(flags: flags, capture: capture, swapPending: pending)
    }
    func warmUp() {
      for _ in 0..<2 {
        XCTAssertFalse(eligible())
        XCTAssertTrue(clock.completeDraw(1, trigger: .entry, swap: &swap, small: true))
      }
      XCTAssertTrue(eligible())
    }
    clock.configure(attached: true, exposed: false, active: true, smooth: false, refresh: 60)
    warmUp()
    XCTAssertFalse(eligible(capture: true))
    XCTAssertFalse(eligible(pending: true))
    for flags: UInt64 in [0, 3, 5, 9, 13, 17] { XCTAssertFalse(eligible(flags)) }
    XCTAssertTrue(clock.completeSkip(trigger: .wakeup, swap: &swap))
    XCTAssertTrue(clock.completeSkip(trigger: .fallback, swap: &swap))
    XCTAssertEqual(clock.frames, 2)
    XCTAssertEqual(clock.eventFrames, 2)
    XCTAssertEqual(clock.wakeFrames, 0)
    XCTAssertEqual(clock.skips, 2)
    XCTAssertEqual(clock.eventSkips, 2)
    XCTAssertEqual(clock.wakeSkips, 1)
    XCTAssertEqual(swap.offscreenSwaps, 2)
    XCTAssertEqual(swap.offscreenSkipSwaps, 2)
    XCTAssertFalse(swap.pending)
    XCTAssertTrue(clock.completeDraw(2, trigger: .wakeup, swap: &swap))
    warmUp()
    XCTAssertFalse(clock.completeDraw(-1, trigger: .entry, swap: &swap))
    XCTAssertEqual(clock.failures, 1)
    XCTAssertEqual(swap.offscreenSkipSwaps, 2)
    warmUp()
    clock.resetWarmup()  // Seek, media/target change or an ineligible frame.
    warmUp()
    clock.configure(attached: true, exposed: true, active: true, smooth: false, refresh: 60)
    clock.configure(attached: true, exposed: false, active: true, smooth: false, refresh: 60)
    XCTAssertFalse(eligible())
    XCTAssertTrue(PlayerModel.invalidatesCaptures("frame-step"))
    XCTAssertTrue(PlayerModel.invalidatesCaptures("frame-back-step"))
  }

  func testPacedSkipRequiresSlotAndOnlyItsOwnSwapCanDrain() {
    var clock = OffscreenVideoClock()
    var swap = VideoSwap()
    clock.configure(attached: true, exposed: false, active: true, smooth: true, refresh: 120)
    let ticket = clock.revision
    func eligible(_ flags: UInt64) -> Bool {
      clock.canSkip(flags: flags, capture: false, swapPending: swap.pending)
    }
    for now: UInt64 in [0, 8_333_333] {
      XCTAssertTrue(clock.tick(ticket, now: now))
      XCTAssertFalse(eligible(9))
      XCTAssertFalse(clock.completeDraw(1, trigger: .tick, swap: &swap, small: true))
      XCTAssertTrue(swap.take())
    }
    XCTAssertFalse(eligible(9))
    XCTAssertTrue(clock.tick(ticket, now: 16_666_666))
    XCTAssertTrue(eligible(9))
    XCTAssertTrue(eligible(13))
    for flags: UInt64 in [0, 1, 3, 5, 11, 15, 25] { XCTAssertFalse(eligible(flags)) }
    XCTAssertFalse(clock.completeSkip(trigger: .wakeup, swap: &swap))
    XCTAssertFalse(clock.slot)
    XCTAssertTrue(swap.pending)
    let drain = swap.revision
    XCTAssertFalse(clock.completeSkip(trigger: .wakeup, swap: &swap))
    XCTAssertEqual(swap.offscreenSkipSwaps, 0)
    XCTAssertTrue(clock.tick(ticket, now: 25_000_000))
    XCTAssertFalse(eligible(13))
    XCTAssertTrue(swap.take())
    XCTAssertTrue(eligible(13))
    XCTAssertFalse(clock.completeSkip(trigger: .tick, swap: &swap))
    clock.configure(attached: true, exposed: false, active: false, smooth: true, refresh: 120)
    XCTAssertFalse(clock.tick(ticket, now: 33_333_333))
    XCTAssertFalse(swap.take(drain))
    XCTAssertTrue(swap.take(swap.revision))
    XCTAssertFalse(swap.take())
    XCTAssertEqual(clock.skips, 2)
    XCTAssertEqual(clock.eventSkips, 0)
    XCTAssertEqual(clock.wakeSkips, 0)
    XCTAssertEqual(clock.frames, 2)
    XCTAssertEqual(swap.offscreenSkipSwaps, 2)
    XCTAssertEqual(swap.offscreenSwaps, 2)
  }

  func testRestoreCanServicePausedQueueWithoutWaitingForFallback() {
    var gate = VideoUpdateGate()
    let ticket = gate.revision
    func restore(_ flags: UInt64, active: Bool = false, pending: Bool = false, exposed: Bool = true)
      -> Bool
    {
      gate.acceptsRestore(
        ticket, exposed: exposed, active: active, flags: flags, swapPending: pending)
    }
    XCTAssertTrue(restore(0, active: true))
    XCTAssertFalse(restore(0, active: true, pending: true))
    for flags: UInt64 in [1, 3, 9, 13] {
      XCTAssertTrue(restore(flags))
      XCTAssertTrue(restore(flags, pending: true))
      XCTAssertFalse(restore(flags, active: true))
      XCTAssertFalse(restore(flags, exposed: false))
    }
    gate.invalidate()
    XCTAssertFalse(restore(3))
    XCTAssertFalse(restore(0, active: true))
  }

  func testOffscreenClockOnlyOwnsAttachedUnexposedSmoothVideo() {
    var clock = OffscreenVideoClock()
    func configure(
      attached: Bool = true, exposed: Bool = false, active: Bool = true, smooth: Bool = true,
      refresh: Double = 120, visible: Bool = true, videoNeeded: Bool = true
    ) {
      clock.configure(
        attached: attached, exposed: exposed, active: active, smooth: smooth, refresh: refresh,
        visible: visible, videoNeeded: videoNeeded)
      XCTAssertFalse(clock.ownsVideo && clock.usesDisplayLink)
      XCTAssertFalse(clock.running && clock.eventDriven)
    }
    configure(attached: false)
    XCTAssertFalse(clock.usesDisplayLink)
    configure(exposed: true)
    XCTAssertTrue(clock.usesDisplayLink)
    configure(smooth: false)
    XCTAssertTrue(clock.eventDriven)
    XCTAssertFalse(clock.usesDisplayLink)
    XCTAssertFalse(clock.running)
    configure(active: false)
    XCTAssertFalse(clock.usesDisplayLink)
    configure(videoNeeded: false)
    XCTAssertFalse(clock.usesDisplayLink)
    configure(refresh: 0)
    XCTAssertFalse(clock.running)
    XCTAssertFalse(clock.canDraw)
    XCTAssertEqual(clock.starts, 0)

    configure()
    let covered = clock.revision
    XCTAssertEqual(clock.interval, 8_333_333)
    XCTAssertTrue(clock.tick(covered, now: 1))
    configure(visible: false)  // Explicitly hidden or miniaturized while already covered.
    XCTAssertFalse(clock.usesDisplayLink)
    configure()  // A repeated visibility or player poll cannot mint another slot.
    XCTAssertEqual(clock.revision, covered)
    XCTAssertTrue(clock.slot)
    configure(exposed: true)
    XCTAssertFalse(clock.running)
    XCTAssertFalse(clock.slot)
    XCTAssertFalse(clock.tick(covered, now: 10_000_000))
    configure()
    XCTAssertFalse(clock.tick(covered, now: 20_000_000))
    let hidden = clock.revision
    configure(refresh: 60_000.0 / 1001)
    XCTAssertEqual(clock.interval, 16_683_333)
    XCTAssertFalse(clock.tick(hidden, now: 30_000_000))
    for reason in 0...3 {
      let previous = clock.revision
      XCTAssertTrue(clock.tick(previous, now: 40_000_000))
      switch reason {
      case 0: configure(active: false)  // Pause.
      case 1: configure(smooth: false)
      case 2: configure(videoNeeded: false)  // Audio-only or superseded media.
      default: configure(attached: false)  // Window change, check-in or close.
      }
      XCTAssertFalse(clock.running)
      XCTAssertFalse(clock.slot)
      XCTAssertEqual(clock.starts, clock.stops)
      configure()
      XCTAssertFalse(clock.tick(previous, now: 60_000_000))
    }
  }

  func testOrdinaryOffscreenEventsNeedNeitherExposureNorTimer() {
    var clock = OffscreenVideoClock()
    func configure(
      attached: Bool = true, exposed: Bool = false, active: Bool = true, visible: Bool = false,
      videoNeeded: Bool = true, refresh: Double = 120
    ) {
      clock.configure(
        attached: attached, exposed: exposed, active: active, smooth: false, refresh: refresh,
        visible: visible, videoNeeded: videoNeeded)
      XCTAssertFalse(clock.running)
      XCTAssertEqual(clock.starts, 0)
    }
    configure(refresh: 0)
    let hidden = clock.revision
    XCTAssertTrue(clock.ownsVideo)
    XCTAssertTrue(clock.eventDriven)
    XCTAssertFalse(clock.tick(hidden, now: 1))
    configure(visible: true)  // Covered.
    configure(refresh: 60)
    XCTAssertEqual(clock.revision, hidden)
    XCTAssertFalse(clock.usesDisplayLink)
    var swap = VideoSwap()
    XCTAssertFalse(clock.completeDraw(0, trigger: .wakeup, swap: &swap))
    XCTAssertTrue(clock.completeDraw(1, trigger: .entry, swap: &swap))
    XCTAssertTrue(clock.completeDraw(2, trigger: .wakeup, swap: &swap))
    XCTAssertFalse(clock.completeDraw(-1, trigger: .wakeup, swap: &swap))
    XCTAssertFalse(swap.pending)
    XCTAssertEqual(swap.offscreenSwaps, 2)
    XCTAssertEqual(clock.eventFrames, 2)
    XCTAssertEqual(clock.wakeFrames, 1)
    XCTAssertEqual(clock.frames, 2)
    XCTAssertEqual(clock.failures, 1)
    XCTAssertEqual(clock.ticks, 0)
    for reason in 0...3 {
      let ticket = clock.revision
      switch reason {
      case 0: configure(exposed: true, visible: true)
      case 1: configure(active: false)
      case 2: configure(visible: true, videoNeeded: false)
      default: configure(attached: false)
      }
      XCTAssertEqual(clock.usesDisplayLink, reason == 0)
      XCTAssertFalse(clock.ownsVideo)
      XCTAssertFalse(clock.canDraw)
      XCTAssertNotEqual(clock.revision, ticket)
      XCTAssertFalse(clock.completeDraw(1, trigger: .wakeup, swap: &swap))
      XCTAssertEqual(swap.offscreenSwaps, 2)
      XCTAssertEqual(clock.frames, 2)
      configure()
      XCTAssertTrue(clock.canDraw)
      XCTAssertNotEqual(clock.revision, ticket)
    }
  }

  func testOrdinaryOffscreenWaitsForResidualVsyncAndPendingSwaps() {
    var clock = OffscreenVideoClock()
    var swap = VideoSwap()
    func configure(smooth: Bool = false, blocked: Bool? = nil, refresh: Double = 120) {
      clock.configure(
        attached: true, exposed: false, active: true, smooth: smooth, refresh: refresh,
        swapPending: swap.pending, blocked: blocked)
    }
    configure(smooth: true)
    let smooth = clock.revision
    XCTAssertTrue(clock.tick(smooth, now: 0))
    XCTAssertFalse(clock.completeDraw(1, trigger: .tick, swap: &swap))
    XCTAssertTrue(swap.pending)
    configure()  // Host switches first, mpv still has a paced frame.
    XCTAssertEqual(clock.revision, smooth)
    XCTAssertFalse(clock.canDraw)
    XCTAssertTrue(clock.tick(smooth, now: 8_333_333))
    XCTAssertTrue(swap.take())
    configure()
    XCTAssertTrue(clock.slot)  // The next wake can use this slot exactly once.
    XCTAssertFalse(clock.completeDraw(1, trigger: .wakeup, swap: &swap))
    XCTAssertTrue(swap.pending)
    XCTAssertFalse(clock.completeDraw(1, trigger: .wakeup, swap: &swap))
    XCTAssertEqual(clock.frames, 2)
    XCTAssertEqual(clock.eventFrames, 0)
    configure(refresh: 60)
    XCTAssertFalse(clock.tick(smooth, now: 20_000_000))
    let moved = clock.revision
    XCTAssertTrue(clock.tick(moved, now: 30_000_000))
    XCTAssertTrue(swap.take())
    configure(blocked: false, refresh: 60)
    XCTAssertFalse(clock.tick(moved, now: 50_000_000))
    XCTAssertFalse(clock.running)
    XCTAssertTrue(clock.eventDriven)
    XCTAssertEqual(clock.starts, clock.stops)
    XCTAssertEqual(swap.offscreenSwaps, 2)

    configure(blocked: true)  // A late BLOCK_VSYNC, even during capture allocation.
    let residual = clock.revision
    for _ in 0..<10 {
      configure()
      configure(blocked: true)
      XCTAssertEqual(clock.revision, residual)
      XCTAssertFalse(clock.canDraw)
    }
    XCTAssertTrue(clock.tick(residual, now: 60_000_000))
    configure(blocked: false)
    XCTAssertTrue(clock.completeDraw(2, trigger: .tick, swap: &swap))
    XCTAssertEqual(swap.offscreenSwaps, 3)
    XCTAssertEqual(clock.eventFrames, 1)
    XCTAssertEqual(clock.wakeFrames, 0)
    XCTAssertEqual(clock.frames, 3)
    XCTAssertFalse(clock.running)
    XCTAssertEqual(clock.starts, clock.stops)
    XCTAssertFalse(clock.tick(residual, now: 70_000_000))
  }

  func testOffscreenFrameReadyCanUseOnlyOneSlotAndNeverCatchUp() {
    var clock = OffscreenVideoClock()
    clock.configure(attached: true, exposed: false, active: true, smooth: true, refresh: 120)
    let ticket = clock.revision
    clock.consume(1)  // Wakeup before the first tick.
    XCTAssertEqual(clock.frames, 0)
    XCTAssertTrue(clock.tick(ticket, now: 10_000_000))
    clock.consume(0)  // No queued frame yet after report_swap.
    XCTAssertTrue(clock.slot)
    clock.consume(1)
    XCTAssertFalse(clock.slot)
    clock.consume(1)
    XCTAssertEqual(clock.frames, 1)
    XCTAssertFalse(clock.tick(ticket, now: 10_000_001))
    XCTAssertTrue(clock.tick(ticket, now: 200_000_000))
    clock.consume(-1)
    XCTAssertFalse(clock.slot)
    XCTAssertEqual(clock.frames, 1)
    XCTAssertEqual(clock.failures, 1)
    XCTAssertTrue(clock.tick(ticket, now: 208_333_333))
    clock.consume(2)  // Full-resolution screenshot consumes the same slot.
    XCTAssertEqual(clock.frames, 2)
    XCTAssertEqual(clock.ticks, 3)
  }

  func testSwapDrainCannotCrossResumeOrCountScreenFramesAsOffscreen() {
    var swap = VideoSwap()
    XCTAssertFalse(swap.take())
    swap.submit(offscreen: true)
    let drain = swap.revision
    XCTAssertTrue(swap.take())
    XCTAssertFalse(swap.take(drain))
    XCTAssertEqual(swap.offscreenSwaps, 1)
    swap.submit(offscreen: false)
    XCTAssertFalse(swap.take(drain))
    XCTAssertTrue(swap.pending)
    XCTAssertTrue(swap.take())
    XCTAssertEqual(swap.offscreenSwaps, 1)
    swap.submit(offscreen: true)
    XCTAssertTrue(swap.take(swap.revision))
    XCTAssertFalse(swap.take())
    XCTAssertEqual(swap.offscreenSwaps, 2)
  }

  func testEarlyUpdateRequiresCurrentVisibleOrdinaryPlayback() {
    var gate = VideoUpdateGate()
    let detached = gate.revision
    gate.configure(exposed: false, active: true, smooth: false)
    XCTAssertFalse(gate.accepts(detached, flags: 1, swapPending: false))
    gate.configure(exposed: true, active: true, smooth: false)
    let live = gate.revision
    XCTAssertFalse(gate.accepts(detached, flags: 1, swapPending: false))
    XCTAssertTrue(gate.accepts(live, flags: 1, swapPending: false))
    XCTAssertFalse(gate.accepts(live, flags: 1, swapPending: true))
    for flags: UInt64 in [0, 2, 3, 5, 9, 17] {
      XCTAssertFalse(gate.accepts(live, flags: flags, swapPending: false))
    }
    for (exposed, active, smooth) in [
      (false, true, false), (true, false, false), (true, true, true),
    ] {
      let old = gate.revision
      gate.configure(exposed: exposed, active: active, smooth: smooth)
      XCTAssertFalse(gate.accepts(gate.revision, flags: 1, swapPending: false))
      gate.configure(exposed: true, active: true, smooth: false)
      XCTAssertFalse(gate.accepts(old, flags: 1, swapPending: false))
      XCTAssertTrue(gate.accepts(gate.revision, flags: 1, swapPending: false))
    }
    let previousMedia = gate.revision
    gate.invalidate()
    XCTAssertFalse(gate.accepts(previousMedia, flags: 1, swapPending: false))
  }

  func testPlaybackBoundaryIncludesLateDropsFromBothCounters() throws {
    let start = try XCTUnwrap(PlaybackBoundary(generation: 1, time: 5, vo: 1, decoder: 2))
    let end = try XCTUnwrap(PlaybackBoundary(generation: 1, time: 18, vo: 410, decoder: 5))
    let interval = try XCTUnwrap(start.interval(to: end, fps: 60))
    XCTAssertEqual(interval.frames, 780)
    XCTAssertEqual(interval.vo, 409)
    XCTAssertEqual(interval.decoder, 3)
    XCTAssertEqual(interval.percent, 412.0 / 780 * 100, accuracy: 0.000001)
  }

  func testPlaybackBoundaryRejectsMissingAndInvalidReadings() {
    for invalid: Double? in [nil, -1, .nan, .infinity, -.infinity] {
      XCTAssertNil(PlaybackBoundary(generation: 1, time: invalid, vo: 0, decoder: 0))
      XCTAssertNil(PlaybackBoundary(generation: 1, time: 5, vo: invalid, decoder: 0))
      XCTAssertNil(PlaybackBoundary(generation: 1, time: 5, vo: 0, decoder: invalid))
    }
    XCTAssertNil(PlaybackBoundary(generation: 1, time: 5, vo: 0.5, decoder: 0))
  }

  func testPlaybackBoundaryRejectsResetCountersAndInvalidWindows() throws {
    let start = try XCTUnwrap(PlaybackBoundary(generation: 1, time: 5, vo: 1, decoder: 2))
    for end in [
      PlaybackBoundary(generation: 2, time: 6, vo: 1, decoder: 2),
      PlaybackBoundary(generation: 1, time: 6, vo: 0, decoder: 3),
      PlaybackBoundary(generation: 1, time: 6, vo: 2, decoder: 1),
      PlaybackBoundary(generation: 1, time: 5, vo: 1, decoder: 2),
      PlaybackBoundary(generation: 1, time: 4, vo: 1, decoder: 2),
    ] {
      XCTAssertNil(start.interval(to: try XCTUnwrap(end), fps: 60))
    }
    let end = try XCTUnwrap(PlaybackBoundary(generation: 1, time: 7, vo: 1, decoder: 2))
    for fps in [0, -1, Double.nan, .infinity, .greatestFiniteMagnitude] {
      XCTAssertNil(start.interval(to: end, fps: fps))
    }
  }

  func testPlaybackMeasurementRequiresContinuousExposureAndOriginalThresholds() {
    let window = UUID()
    func passes(
      _ start: UUID?, _ end: UUID?, rendered: Int = 600, drop: Double = 0,
      hardware: String = "videotoolbox"
    ) -> Bool {
      PlaybackMeasurement(
        initialExposure: start, finalExposure: end, rendered: rendered, dropPercent: drop,
        hardware: hardware
      ).passed
    }
    XCTAssertTrue(passes(window, window, drop: 0.099))
    XCTAssertFalse(passes(window, window, drop: 0.1))
    XCTAssertFalse(passes(window, window, hardware: "no"))
    XCTAssertFalse(passes(window, window, rendered: 0))
    XCTAssertFalse(passes(nil, nil))
    XCTAssertFalse(passes(nil, window))
    XCTAssertFalse(passes(window, nil))
    XCTAssertFalse(passes(window, UUID()))  // Covered and restored between samples.
  }

  func testPauseFrameWaitsForFirstNonIdleConfirmationAfterPlaying() {
    let player = PlayerModel()
    defer { player.shutdown() }
    player.suspendAudioOnly()
    player.set("pause", "yes")
    XCTAssertFalse(player.awaitingPauseFrame)
    player.applyPauseSample(true, idle: false, reachedEnd: false)
    player.requestPlay()
    player.applyPauseSample(false, idle: false, reachedEnd: true)
    player.togglePause()
    let complete = player.beginPauseBarrier()
    XCTAssertTrue(player.awaitingPauseFrame)
    player.applyPauseSample(true, idle: false, reachedEnd: false)
    XCTAssertTrue(player.awaitingPauseFrame)
    XCTAssertTrue(complete(nil))
    player.applyPauseSample(true, idle: true, reachedEnd: false)
    XCTAssertTrue(player.awaitingPauseFrame)
    player.applyPauseSample(true, idle: false, reachedEnd: false)
    XCTAssertFalse(player.awaitingPauseFrame)
    player.applyPauseSample(true, idle: false, reachedEnd: false)
    XCTAssertFalse(player.awaitingPauseFrame)
  }

  func testPauseFrameExcludesSupersededIntentsAndOtherPlaybackModes() {
    let previous = PlayerModel.sessionAudioOnly
    defer { PlayerModel.sessionAudioOnly = previous }
    let player = PlayerModel()
    defer { player.shutdown() }
    player.suspendAudioOnly()
    player.applyPauseSample(false, idle: false, reachedEnd: true)
    player.togglePause()
    XCTAssertTrue(player.awaitingPauseFrame)
    player.requestPlay()
    XCTAssertFalse(player.awaitingPauseFrame)
    player.suspendForBrowsing()
    XCTAssertFalse(player.awaitingPauseFrame)
    player.finishBrowsing(resume: true)
    player.togglePause()
    player.advanceMediaGeneration()
    XCTAssertFalse(player.awaitingPauseFrame)
    player.applyPauseSample(false, idle: false, reachedEnd: true)
    player.setAudioOnly(true)
    player.set("pause", "yes")
    XCTAssertFalse(player.awaitingPauseFrame)
    player.setAudioOnly(false)
    var settings = MacSettings()
    _ = settings.set(.videoSmoothMotion, .bool(true), capabilities: [.videoSmoothMotion])
    player.configureRuntime(settings: settings)
    XCTAssertFalse(player.awaitingPauseFrame)
  }

  func testPauseFrameRequiresAnUnpacedPresentation() {
    func allows(_ flags: UInt64, active: Bool = false, smooth: Bool = false) -> Bool {
      VideoLayer.canPresentPauseFrame(flags: flags, active: active, smooth: smooth)
    }
    XCTAssertTrue(allows(1))  // PRESENT
    XCTAssertTrue(allows(3))  // PRESENT | REDRAW
    XCTAssertFalse(allows(0))
    XCTAssertFalse(allows(2))
    XCTAssertFalse(allows(9))  // PRESENT | BLOCK_VSYNC
    XCTAssertFalse(allows(1, active: true))
    XCTAssertFalse(allows(1, smooth: true))
  }

  // Drive the same callbacks as the serial mpv queue, without a real engine or timers.
  func testOldPollBetweenTogglesCannotReverseEitherDirection() {
    for initiallyPaused in [true, false] {
      let player = PlayerModel()
      player.paused = initiallyPaused
      player.togglePause()
      let first = player.beginPauseBarrier()
      player.applyPauseSample(initiallyPaused, idle: false, reachedEnd: false)
      XCTAssertEqual(player.paused, !initiallyPaused)
      XCTAssertFalse(player.powerAssertionHeld)
      XCTAssertEqual(player.liveTextResumeClears, 0)
      XCTAssertEqual(player.liveTextPauseAnalyses, 0)

      player.togglePause()
      let second = player.beginPauseBarrier()
      XCTAssertFalse(first("stale error"))
      XCTAssertNil(player.error)
      player.applyPauseSample(!initiallyPaused, idle: false, reachedEnd: false)
      XCTAssertEqual(player.paused, initiallyPaused)
      XCTAssertEqual(player.playbackIntended, !initiallyPaused)
      XCTAssertFalse(player.powerAssertionHeld)
      XCTAssertEqual(player.liveTextResumeClears, 0)
      XCTAssertEqual(player.liveTextPauseAnalyses, 0)
      XCTAssertTrue(second(nil))
      player.applyPauseSample(initiallyPaused, idle: false, reachedEnd: true)
      XCTAssertEqual(player.paused, initiallyPaused)
      let analyse = initiallyPaused && player.liveTextEnabled
      XCTAssertEqual(player.liveTextPauseAnalyses, analyse ? 1 : 0)
      XCTAssertEqual(player.liveTextResumeClears, analyse ? 0 : 1)
      player.shutdown()
    }
  }

  func testFileOptionsAfterCompletedSetterCannotReverseNextToggleEvenWhenLoadFinishesInSameTick() {
    for capturedPause in [false, true] {
      let player = PlayerModel()
      defer { player.shutdown() }
      player.suspendAudioOnly()
      var settings = MacSettings()
      _ = settings.set(.liveText, .bool(true), capabilities: [.liveText])
      player.configureRuntime(settings: settings)
      player.advanceMediaGeneration()
      player.set("pause", capturedPause ? "yes" : "no")
      player.togglePause()
      XCTAssertTrue(player.beginPauseBarrier()(nil))

      // mpv applies loadfile's old option after the setter. on_load and
      // FILE_LOADED can both be consumed between the read and main delivery.
      var loading = true
      let old = PlayerModel.samplePause(loading: loading) { capturedPause }
      loading = false
      player.applyPauseSample(old, idle: false, reachedEnd: false)
      XCTAssertEqual(player.paused, !capturedPause)
      XCTAssertEqual(player.playbackIntended, capturedPause)
      XCTAssertFalse(player.powerAssertionHeld)
      XCTAssertFalse(player.awaitingPauseFrame)
      XCTAssertEqual(player.liveTextPauseAnalyses, 0)
      XCTAssertEqual(player.liveTextResumeClears, 0)

      player.togglePause()
      XCTAssertEqual(player.paused, capturedPause)
      XCTAssertEqual(player.playbackIntended, !capturedPause)
      XCTAssertTrue(player.beginPauseBarrier()(nil))
      let fresh = PlayerModel.samplePause(loading: loading) { capturedPause }
      player.applyPauseSample(fresh, idle: false, reachedEnd: true)
      player.applyPauseSample(fresh, idle: false, reachedEnd: true)
      XCTAssertEqual(player.liveTextPauseAnalyses, capturedPause ? 1 : 0)
      XCTAssertEqual(player.liveTextResumeClears, capturedPause ? 0 : 1)
    }
  }

  func testLoadingPollCannotOutliveFailureStopShutdownOrNextMedia() {
    let player = PlayerModel()
    player.set("pause", "yes")
    XCTAssertTrue(player.beginPauseBarrier()("setter failed"))
    let old = PlayerModel.samplePause(loading: true) { false }
    player.applyPauseSample(old, idle: false, reachedEnd: false)
    XCTAssertTrue(player.paused)
    XCTAssertEqual(player.error, "setter failed")
    player.command(["stop"])
    player.applyPauseSample(old, idle: false, reachedEnd: false)
    XCTAssertFalse(player.powerAssertionHeld)
    XCTAssertTrue(player.paused)
    player.advanceMediaGeneration()
    let next = PlayerModel.samplePause(loading: false) { false }
    player.applyPauseSample(next, idle: false, reachedEnd: true)
    XCTAssertFalse(player.paused)
    XCTAssertEqual(player.liveTextResumeClears, 1)
    player.failPlayback("terminal")
    player.applyPauseSample(true, idle: false, reachedEnd: false)
    XCTAssertFalse(player.paused)
    XCTAssertFalse(player.powerAssertionHeld)
    player.shutdown()
    player.applyPauseSample(old, idle: false, reachedEnd: false)
    XCTAssertFalse(player.powerAssertionHeld)
    XCTAssertEqual(player.liveTextResumeClears, 1)
  }

  func testFailedSetterAndAudioOnlyChangeDoNotBlockLaterPolls() {
    let previous = PlayerModel.sessionAudioOnly
    defer { PlayerModel.sessionAudioOnly = previous }
    let player = PlayerModel()
    player.suspendAudioOnly()
    player.togglePause()
    let complete = player.beginPauseBarrier()
    player.setAudioOnly(true)
    player.applyPauseSample(false, idle: true, reachedEnd: false)
    XCTAssertTrue(player.paused)
    XCTAssertTrue(complete("pause failed"))
    XCTAssertEqual(player.error, "pause failed")
    player.applyPauseSample(false, idle: true, reachedEnd: false)
    XCTAssertFalse(player.paused)
    XCTAssertFalse(complete(nil))
  }

  func testMediaChangeRejectsOldCompletionEvenWithSameDisplayRevision() {
    let player = PlayerModel()
    player.togglePause()
    let old = player.beginPauseBarrier()
    player.advanceMediaGeneration()
    player.applyPauseSample(false, idle: true, reachedEnd: false)
    XCTAssertFalse(player.paused)
    let current = player.beginPauseBarrier()
    XCTAssertFalse(old("old media"))
    player.applyPauseSample(true, idle: true, reachedEnd: false)
    XCTAssertFalse(player.paused)
    XCTAssertTrue(current(nil))
    XCTAssertNil(player.error)
  }

  func testStopRawLoadFailureAndShutdownRejectOutstandingCompletion() {
    let player = PlayerModel()
    for command in [["stop"], ["loadfile", "test"]] {
      player.requestPlay()
      let complete = player.beginPauseBarrier()
      player.command(command)
      XCTAssertFalse(complete("stale error"))
      player.applyPauseSample(true, idle: true, reachedEnd: false)
      XCTAssertTrue(player.paused)
    }
    let beforeFailure = player.beginPauseBarrier()
    player.failPlayback("terminal")
    XCTAssertFalse(beforeFailure("stale error"))
    XCTAssertEqual(player.error, "terminal")
    player.applyPauseSample(false, idle: false, reachedEnd: false)
    XCTAssertTrue(player.paused)

    let closing = PlayerModel()
    let beforeShutdown = closing.beginPauseBarrier()
    closing.shutdown()
    XCTAssertFalse(beforeShutdown(nil))
    closing.applyPauseSample(true, idle: false, reachedEnd: false)
    XCTAssertFalse(closing.paused)
  }

  func testLiveTextReanalysesOnceWhenPollMissesBriefResume() {
    let player = PlayerModel()
    defer { player.shutdown() }
    player.suspendAudioOnly()
    var settings = MacSettings()
    _ = settings.set(.liveText, .bool(true), capabilities: [.liveText])
    player.configureRuntime(settings: settings)
    player.applyPauseSample(true, idle: false, reachedEnd: false)
    XCTAssertEqual(player.liveTextPauseAnalyses, 1)
    player.togglePause()
    let resume = player.beginPauseBarrier()
    player.applyPauseSample(true, idle: false, reachedEnd: false)
    XCTAssertEqual(player.liveTextPauseAnalyses, 1)
    player.togglePause()
    let pause = player.beginPauseBarrier()
    XCTAssertFalse(resume(nil))
    player.applyPauseSample(false, idle: false, reachedEnd: false)
    XCTAssertEqual(player.liveTextResumeClears, 0)
    XCTAssertTrue(pause(nil))
    player.applyPauseSample(true, idle: true, reachedEnd: false)
    XCTAssertEqual(player.liveTextPauseAnalyses, 1)
    player.applyPauseSample(true, idle: false, reachedEnd: false)
    player.applyPauseSample(true, idle: false, reachedEnd: false)
    XCTAssertEqual(player.liveTextPauseAnalyses, 2)

    player.requestPlay()
    player.suspendForBrowsing()
    player.applyPauseSample(true, idle: false, reachedEnd: false)
    player.applyPauseSample(false, idle: false, reachedEnd: false)
    XCTAssertTrue(player.paused)
    XCTAssertFalse(player.powerAssertionHeld)
    XCTAssertEqual(player.liveTextPauseAnalyses, 2)
  }

  func testOnlyLatestResumeSurvivesRapidPauseAndStalePoll() throws {
    let player = PlayerModel()
    player.suspendAudioOnly()
    player.requestPlay()
    let first = try XCTUnwrap(player.displayResumeIntent)
    player.command(["set", "pause", "yes"])
    player.paused = false  // A delayed playing sample cannot override the pause intent.
    XCTAssertNil(player.displayResumeIntent)
    player.requestPlay()
    let second = try XCTUnwrap(player.displayResumeIntent)
    XCTAssertNotEqual(second, first)
    player.paused = true  // A delayed paused sample precedes the confirmed resume.
    XCTAssertEqual(player.displayResumeIntent, second)
    XCTAssertFalse(player.powerAssertionHeld)
    XCTAssertEqual(player.liveTextResumeClears, 0)
  }

  func testBrowsingAndStopInvalidateEarlierResume() throws {
    let player = PlayerModel()
    player.suspendAudioOnly()
    player.requestPlay()
    let initial = try XCTUnwrap(player.displayResumeIntent)
    player.suspendForBrowsing()
    player.requestPlay()
    XCTAssertNil(player.displayResumeIntent)
    player.finishBrowsing(resume: true)
    let returned = try XCTUnwrap(player.displayResumeIntent)
    XCTAssertNotEqual(returned, initial)
    player.command(["stop"])
    XCTAssertNotEqual(player.displayResumeIntent, returned)
    player.failPlayback("test")
    player.requestPlay()
    XCTAssertNil(player.displayResumeIntent)
  }

  func testAudioOnlyRoundTripAndShutdownInvalidateResume() throws {
    let previous = PlayerModel.sessionAudioOnly
    defer { PlayerModel.sessionAudioOnly = previous }
    let player = PlayerModel()
    player.suspendAudioOnly()
    player.requestPlay()
    let initial = try XCTUnwrap(player.displayResumeIntent)
    player.setAudioOnly(true)
    XCTAssertNil(player.displayResumeIntent)
    player.setAudioOnly(false)
    XCTAssertNotEqual(player.displayResumeIntent, initial)
    player.shutdown()
    XCTAssertNil(player.displayResumeIntent)
  }
}
