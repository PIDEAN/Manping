import AppKit
import Combine
import ManpingCore
import CMpv
import OpenGL.GL3
import QuartzCore
import SwiftUI

/// A timeout, cancellation and pixel conversion can finish on different queues.
final class VideoFrameRequest: @unchecked Sendable {
  let width: Int
  let height: Int
  let paused: Bool
  private let pauseTime: Double?
  private let prepared = DispatchTime.now()
  let deadline: DispatchTime
  private let lock = NSLock()
  private var finished = false
  private var completion: (@Sendable (CGImage?) -> Void)?

  init(
    width: Int, height: Int, paused: Bool, pauseTime: Double? = nil,
    deadline: DispatchTime = .now() + .seconds(2)
  ) {
    self.deadline = deadline
    self.width = width
    self.height = height
    self.paused = paused
    self.pauseTime = paused ? pauseTime : nil
  }

  var isPending: Bool { lock.withLock { !finished } }

  enum Source { case display, native }

  // time-pos can precede the last VO frame. It can also follow audio, sparse
  // video or a remapped timeline, so only use it during the transition.
  func expectedPTS(now: UInt64) -> Double {
    guard paused, let pauseTime, now < prepared.uptimeNanoseconds + 160_000_000 else {
      return .nan
    }
    return pauseTime
  }

  func sharesReadback(with other: VideoFrameRequest) -> Bool {
    width == other.width && height == other.height && paused == other.paused
      && pauseTime == other.pauseTime
  }

  /// Only the request's own delayed draw can sample an idle VO before rendering to CA.
  /// Any queued presentation (including a redraw) belongs to the screen render first.
  func canReadBeforeDisplay(
    idleRequest: VideoFrameRequest?, active: Bool, paced: Bool, flags: UInt64, swapPending: Bool
  ) -> Bool {
    self === idleRequest && !paused && active && !paced && flags == 0 && !swapPending
  }

  /// A BLOCK_VSYNC frame needs a legal paced draw, even during a playback transition.
  /// Only a real frame holds the VO until report_swap. A forced redraw can race
  /// next_frame, so use its display target only if the pixel geometry is identical.
  func source(
    paced: Bool, blocks: Bool, fresh: Bool, active: Bool, exact: @autoclosure () -> Bool
  ) -> Source? {
    if paced { return .display }
    if blocks { return nil }
    if fresh || (paused && !active) { return .native }
    return exact() ? .display : nil
  }

  /// Cancellation can arrive before the task installs its continuation.
  func install(_ callback: @escaping @Sendable (CGImage?) -> Void) -> Bool {
    lock.withLock {
      guard !finished, completion == nil else { return false }
      completion = callback
      return true
    }
  }

  func finish(_ image: CGImage?) {
    let callback = lock.withLock {
      finished = true
      defer { completion = nil }
      return completion
    }
    callback?(image)
  }
}

/// RESET deliberately retains the last image. A fresh presentation can unblock
/// startup, but a redraw of that retained image must wait for this load's RESTART.
enum VideoStartup {
  case idle, opening, presenting, ready

  init(_ value: bili_mpv_video_stage) {
    switch value {
    case BILI_VIDEO_OPENING: self = .opening
    case BILI_VIDEO_PRESENTING: self = .presenting
    case BILI_VIDEO_READY: self = .ready
    default: self = .idle
    }
  }

  func allowsDisplay(flags: UInt64) -> Bool {
    self == .ready || (self == .presenting && (flags == 1 || flags == 9))
  }

  func allowsHiddenFirstFrame(
    flags: UInt64, attached: Bool, visible: Bool, active: Bool, swapPending: Bool, consumed: Bool
  ) -> Bool {
    self == .presenting && attached && !visible && !active && !swapPending && !consumed
      && flags == 9
  }
}

/// A pooled drawable can outlive its player. Keep the cover across rehosting
/// until the main thread acknowledges a screen draw for this binding and load.
struct VideoHandoff {
  private var owner: UUID?
  private var covered = false
  private var reveal: (@MainActor @Sendable (UUID) -> Void)?
  private var submitted: UUID?

  mutating func bind(player: UUID, reveal: @escaping @MainActor @Sendable (UUID) -> Void) -> Bool {
    if let owner, owner != player { covered = true }
    owner = player
    submitted = nil
    self.reveal = covered ? reveal : nil
    return covered
  }

  mutating func unbind() {
    reveal = nil
    submitted = nil
  }

  mutating func invalidate() { submitted = nil }

  mutating func screenDraw(result: Int32, audioOnly: Bool) -> (@MainActor @Sendable () -> Void)? {
    guard let reveal, submitted == nil, result > 0, !audioOnly else { return nil }
    let ticket = UUID()
    submitted = ticket
    return { reveal(ticket) }
  }

  mutating func confirm(_ ticket: UUID) -> Bool {
    guard ticket == submitted else { return false }
    covered = false
    unbind()
    return true
  }
}

/// Only a pending paused capture needs these checks. After a draw allow the VO
/// to enqueue a successor (notably REPEAT followed by a fresh BLOCK_VSYNC).
struct PausedReadback {
  enum Action { case ignore, cancel, wait, present, read }
  private var settledAt: UInt64 = 0

  mutating func transition(now: UInt64) { settledAt = now + 16_000_000 }

  func action(
    for request: VideoFrameRequest, queued: Bool, attached: Bool, visible: Bool,
    active: Bool, startup: VideoStartup, swapPending: Bool, flags: UInt64, now: UInt64
  ) -> Action {
    guard queued, request.isPending else { return .ignore }
    guard request.paused, now < request.deadline.uptimeNanoseconds, attached, visible, !active,
      startup != .idle
    else { return .cancel }
    if swapPending { return .wait }
    if flags != 0 { return startup.allowsDisplay(flags: flags) ? .present : .wait }
    return startup == .ready && now >= settledAt ? .read : .wait
  }
}

/// The readback owns a single allocation. The provider keeps it alive after conversion returns.
struct VideoFramePixels: Sendable {
  private let width: Int
  private let height: Int
  private let linear: Bool
  private let storage: Data

  init?(width: Int, height: Int, linear: Bool, read: (UnsafeMutableRawPointer) -> Bool) {
    guard (1...8192).contains(width), (1...8192).contains(height) else { return nil }
    let size = width * height * (linear ? 16 : 4)
    guard let bytes = calloc(1, size) else { return nil }
    guard read(bytes) else {
      free(bytes)
      return nil
    }
    storage = Data(bytesNoCopy: bytes, count: size, deallocator: .free)
    self.width = width
    self.height = height
    self.linear = linear
  }

  func image() -> CGImage? {
    let flags: CGBitmapInfo = linear ? [.floatComponents, .byteOrder32Little] : []
    let bits = linear ? 32 : 8
    guard let provider = CGDataProvider(data: storage as CFData),
      let sRGB = CGColorSpace(name: CGColorSpace.sRGB),
      let space = linear ? CGColorSpace(name: CGColorSpace.extendedLinearITUR_2020) : sRGB,
      let source = CGImage(
        width: width, height: height, bitsPerComponent: bits, bitsPerPixel: bits * 4,
        bytesPerRow: width * (linear ? 16 : 4), space: space,
        bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue | flags.rawValue),
        provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
    else { return nil }
    guard linear else { return source }
    // Highlights above SDR white clip, as in any SDR still.
    guard
      let context = CGContext(
        data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
        space: sRGB, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
    else { return nil }
    context.draw(source, in: CGRect(x: 0, y: 0, width: width, height: height))
    return context.makeImage()
  }
}

// Bound once in init, before publishing callbacks. The callbacks only enter the
// layer's synchronized render methods and never keep the CA layer alive.
private final class WeakVideoLayer: @unchecked Sendable {
  weak var layer: VideoLayer?
}

/// An early CA request can outlive its window, playback intent, or media. Revalidate
/// its ticket and NEXT_FRAME_INFO inside both CA callbacks before touching the VO.
struct VideoUpdateGate {
  private(set) var revision = 0
  private(set) var enabled = false
  private(set) var paused = false

  mutating func invalidate() { revision &+= 1 }

  mutating func configure(
    exposed: Bool, active: Bool, smooth: Bool, readable: Bool = false, startup: VideoStartup = .idle
  ) {
    let next = exposed && active && !smooth
    let stopped = readable && !active && startup == .ready
    if enabled != next || paused != stopped { invalidate() }
    enabled = next
    paused = stopped
  }

  func acceptsPaused(_ ticket: Int, requested: @autoclosure () -> Bool) -> Bool {
    paused && revision == ticket && requested()
  }

  func accepts(_ ticket: Int, flags: UInt64, swapPending: Bool) -> Bool {
    // Only PRESENT alone. REDRAW, REPEAT, BLOCK_VSYNC and unknown flags stay
    // on the existing display-link/timer path.
    enabled && revision == ticket && !swapPending && flags == 1
  }

  // A stopped clock has no wakeup to handle the queued pause frame. During
  // playback only an idle VO can be redrawn outside the normal presentation.
  func acceptsRestore(
    _ ticket: Int, exposed: Bool, active: Bool, flags: UInt64, swapPending: Bool
  ) -> Bool {
    revision == ticket && exposed && (!active || (flags == 0 && !swapPending))
  }
}

/// Ordinary audio-synced frames are due on arrival. Only smooth playback and
/// outstanding display-sync work need a timer, with one slot per refresh.
struct OffscreenVideoClock {
  enum Trigger { case wakeup, entry, fallback, tick }

  private(set) var revision = 0
  private(set) var ownsVideo = false
  private(set) var eventDriven = false
  private var residual = false
  private(set) var interval: Int?
  private(set) var usesDisplayLink = false
  private(set) var starts = 0
  private(set) var stops = 0
  private(set) var ticks = 0
  private(set) var frames = 0
  private(set) var eventFrames = 0
  private(set) var wakeFrames = 0
  private(set) var skips = 0
  private(set) var eventSkips = 0
  private(set) var wakeSkips = 0
  private var smallDraws = 0
  private(set) var failures = 0
  private(set) var slot = false
  private var lastTick: UInt64?
  var running: Bool { interval != nil }
  var canDraw: Bool { eventDriven || slot }

  mutating func resetWarmup() { smallDraws = 0 }

  // Only ordinary PRESENT or a display-synced PRESENT (possibly REPEAT).
  // libmpv must still validate the actual movement under its own frame lock.
  func matchesCadence(flags: UInt64) -> Bool {
    return eventDriven ? flags == 1 : slot && (flags == 9 || flags == 13)
  }

  func canSkip(flags: UInt64, capture: Bool, swapPending: Bool) -> Bool {
    smallDraws == 2 && !capture && !swapPending && matchesCadence(flags: flags)
  }

  mutating func configure(
    attached: Bool, exposed: Bool, active: Bool, smooth: Bool, refresh: Double,
    visible: Bool = true, videoNeeded: Bool = true, audioOnly: Bool = false,
    swapPending: Bool = false, blocked: Bool? = nil
  ) {
    let owns = attached && !exposed && active && videoNeeded && !audioOnly
    // Window and playback polls must preserve a pending BLOCK_VSYNC transition.
    // Only the render queue has observed whether that frame is still queued.
    residual = owns && !smooth && (swapPending || (blocked ?? residual))
    let events = owns && !smooth && !residual
    let next =
      owns && !events && (1...1000).contains(refresh)
      ? Int((1_000_000_000 / refresh).rounded()) : nil
    // Track selection can lag the first BLOCK_VSYNC frame during startup.
    usesDisplayLink = attached && visible && active && exposed && !audioOnly
    guard owns != ownsVideo || events != eventDriven || next != interval else { return }
    resetWarmup()
    if running { stops += 1 }
    revision &+= 1
    ownsVideo = owns
    eventDriven = events
    interval = next
    if running { starts += 1 }
    lastTick = nil
    slot = false
  }

  mutating func tick(_ ticket: Int, now: UInt64) -> Bool {
    guard let interval, revision == ticket else { return false }
    // A coalesced or late timer delivery must not generate a catch-up burst.
    if let lastTick, now < lastTick + UInt64(interval / 2) { return false }
    lastTick = now
    ticks += 1
    slot = true
    return true
  }

  mutating func consume(_ result: Int32, small: Bool = false) {
    guard canDraw, result != 0 else { return }
    slot = false
    if result > 0 {
      smallDraws = small ? min(2, smallDraws + 1) : 0
      frames += 1
      if eventDriven { eventFrames += 1 }
    } else {
      resetWarmup()
      failures += 1
    }
  }

  /// True only when the caller must report this draw immediately. A paced
  /// draw stays pending until its next refresh or a final lifecycle drain.
  mutating func completeDraw(
    _ result: Int32, trigger: Trigger, swap: inout VideoSwap, small: Bool = false
  ) -> Bool {
    guard canDraw, !swap.pending else { return false }
    consume(result, small: small)
    guard result > 0 else { return false }
    if eventDriven, trigger == .wakeup { wakeFrames += 1 }
    swap.submit(offscreen: true)
    return eventDriven && swap.take()
  }

  mutating func completeSkip(trigger: Trigger, swap: inout VideoSwap) -> Bool {
    guard canDraw, !swap.pending else { return false }
    slot = false
    skips += 1
    if eventDriven {
      eventSkips += 1
      if trigger == .wakeup { wakeSkips += 1 }
    }
    swap.submit(offscreen: true, skipped: true)
    return eventDriven && swap.take()
  }
}

/// A queued link callback and its CA transaction share one refresh. The
/// revision changes when the window, media or playback configuration changes.
struct VideoRefresh {
  let revision: Int
  let sequence: UInt64

  func startupSlot(
    revision: Int, startup: VideoStartup, attached: Bool, visible: Bool, exposed: Bool,
    active: Bool, videoNeeded: Bool
  ) -> Self? {
    guard self.revision == revision, startup == .presenting, attached, visible, exposed,
      active, videoNeeded else { return nil }
    return self
  }
}

/// The final asynchronous drain belongs only to the draw that scheduled it.
/// A rapid resume or pool checkout can already have submitted another frame.
struct VideoSwap {
  private(set) var revision = 0
  private(set) var pending = false
  private enum Source { case display, offscreen, skip }
  private var source = Source.display
  private var startupDisplay: (refresh: VideoRefresh, synced: Bool)?
  private(set) var offscreenSwaps = 0
  private(set) var offscreenSkipSwaps = 0

  mutating func submit(offscreen: Bool, skipped: Bool = false) {
    startupDisplay = nil
    revision &+= 1
    pending = true
    source = skipped ? .skip : (offscreen ? .offscreen : .display)
  }

  private func followsDisplay(_ refresh: VideoRefresh?) -> Bool {
    guard let refresh, let previous = startupDisplay?.refresh else { return false }
    return previous.revision == refresh.revision && previous.sequence < refresh.sequence
  }

  func allowsRepeat(flags: UInt64, refresh: VideoRefresh?) -> Bool {
    flags == 13 && !pending && startupDisplay?.synced == true && followsDisplay(refresh)
  }

  mutating func forgetStartup() { startupDisplay = nil }

  mutating func completeDisplay(_ result: Int32, flags: UInt64, refresh: VideoRefresh?) {
    guard result > 0 else {
      forgetStartup()
      return
    }
    let synced = flags == 9 || allowsRepeat(flags: flags, refresh: refresh)
    submit(offscreen: false)
    if let refresh { startupDisplay = (refresh, synced) }
  }

  /// A wake may have seen a queued redraw while the preceding swap was still
  /// pending. Recheck once after reporting it, never redraw the retained image to CA.
  mutating func drainDisplay(
    refresh: VideoRefresh?, report: () -> Void, flags: () -> UInt64, redraw: () -> Int32
  ) {
    if let refresh, let previous = startupDisplay?.refresh,
      refresh.revision == previous.revision, refresh.sequence <= previous.sequence
    {
      return
    }
    let displayed = followsDisplay(refresh) ? startupDisplay : nil
    guard take() else { return }
    report()
    guard let displayed else { return }
    if flags() == 3 {
      if redraw() > 0 { report() }
    } else if displayed.synced {
      // Only this path can carry proof across a swap. A lifecycle drain,
      // an offscreen draw or a paused pump must never authorize a repeat.
      startupDisplay = displayed
    }
  }

  mutating func take(_ ticket: Int? = nil) -> Bool {
    guard pending, ticket == nil || ticket == revision else { return false }
    forgetStartup()
    pending = false
    if source == .offscreen { offscreenSwaps += 1 }
    if source == .skip { offscreenSkipSwaps += 1 }
    return true
  }
}

// CA may enter drawing callbacks with the CGL context already locked. Always acquire
// CGL before gate when both are needed; mpv only sets dirty and signals a dispatch source.
final class VideoLayer: CAOpenGLLayer {
  private let target = WeakVideoLayer()
  private let gate = NSRecursiveLock()
  private var engine: OpaquePointer?
  private let context: CGLContextObj
  private let pixel: CGLPixelFormatObj
  let floating: Bool
  private let renderQueue = DispatchQueue(
    label: "io.github.pidean.manping.video.render", qos: .userInteractive)
  private var displaySource: DispatchSourceTimer?
  /// During playback frames are pumped on the display's vsync (a CVDisplayLink thread), so a
  /// 120 fps stream on a 120 Hz panel is not phase-drifting against a fixed 8 ms poll.
  private var link: CVDisplayLink?
  private var linkDisplay: CGDirectDisplayID = CGMainDisplayID()
  /// Guards `pumpQueued` and the link revision. The display link callback must never take `gate`: stopping the
  /// link while holding `gate` waits for an in-flight callback.
  private let pumpLock = NSLock()
  private var pumpQueued = false
  private var force = true
  private var visible = false
  private var attached = false
  private var videoNeeded = false
  private var audioOnly = false
  private var handoff = VideoHandoff()
  private var refresh = 0.0
  private var offscreen = OffscreenVideoClock()
  private var offscreenTimer: DispatchSourceTimer?
  private var linkRevision = 0
  private var linkSequence: UInt64 = 0
  private var exposed = false
  private var updates = VideoUpdateGate()
  private var startup = VideoStartup.idle
  private var hiddenFirstFrameConsumed = false
  private var updateDraw: Int?
  private var pausedUpdateDraw: Int?
  private var restoreDraw: Int?
  private var playbackActive = false {
    didSet { drawingPlayback = playbackActive && pauseDraw == nil }
  }
  // A resume can restart pacing while CA is still handling the old pause request.
  // Keep that transaction on the paused path until it has unwound.
  private var drawingPlayback = false
  private var smoothMotion = false
  private var vsyncDraw: VideoRefresh?
  private var pauseRevision = 0
  private var pauseDraw: Int?
  private var swap = VideoSwap()
  private var swapPending: Bool { swap.pending }
  private static let blockVsync: UInt64 = 1 << 3
  private static let framePresent: UInt64 = 1 << 0
  private static let redraw: UInt64 = 1 << 1
  private var pendingCaptures: [VideoFrameRequest] = []
  private var pausedCaptures: [VideoFrameRequest] = []
  private var pausedReadback = PausedReadback()
  private var idleCapture: VideoFrameRequest?
  private let captureQueue = DispatchQueue(
    label: "io.github.pidean.manping.video.capture", qos: .userInitiated)
  init(engine: OpaquePointer) throws {
    var chosen: CGLPixelFormatObj?
    var count: GLint = 0
    let base: [CGLPixelFormatAttribute] = [
      kCGLPFAOpenGLProfile,
      CGLPixelFormatAttribute(kCGLOGLPVersion_3_2_Core.rawValue), kCGLPFAAccelerated,
      kCGLPFADoubleBuffer,
    ]
    let hdr =
      base + [
        kCGLPFAColorSize, CGLPixelFormatAttribute(64), kCGLPFAColorFloat,
        CGLPixelFormatAttribute(0),
      ]
    let result = CGLChoosePixelFormat(hdr, &chosen, &count)
    floating = result == kCGLNoError && chosen != nil
    if !floating {
      CGLChoosePixelFormat(
        base + [kCGLPFAColorSize, CGLPixelFormatAttribute(24), CGLPixelFormatAttribute(0)], &chosen,
        &count)
    }
    guard let chosen else { throw NSError(domain: "CGL pixel format", code: Int(result.rawValue)) }
    pixel = chosen
    var ctx: CGLContextObj?
    let status = CGLCreateContext(chosen, nil, &ctx)
    guard let ctx else {
      CGLReleasePixelFormat(chosen)
      throw NSError(domain: "CGL context", code: Int(status.rawValue))
    }
    context = ctx
    self.engine = engine
    super.init()
    target.layer = self
    contentsFormat = floating ? .RGBA16Float : .RGBA8Uint
    isOpaque = true
    CGLSetCurrentContext(context)
    let wakeup = DispatchSource.makeUserDataAddSource(queue: renderQueue)
    wakeup.setEventHandler { @Sendable [target] in target.layer?.pumpUpdate() }
    wakeup.activate()
    let render = bili_mpv_render_create_with_wakeup(engine, wakeup as? DispatchSource)
    CGLSetCurrentContext(nil)
    guard render >= 0 else {
      self.engine = nil
      throw NSError(domain: "mpv render", code: Int(render))
    }
    isAsynchronous = false
    let timer = DispatchSource.makeTimerSource(queue: renderQueue)
    timer.schedule(deadline: .now(), repeating: .milliseconds(250), leeway: .milliseconds(10))
    timer.setEventHandler { @Sendable [target] in target.layer?.pump() }
    displaySource = timer
    timer.resume()
  }
  /// Presents a frame if mpv has one (or a redraw was forced). Always runs on `renderQueue`.
  fileprivate func pump(
    linkTicket: VideoRefresh? = nil, restoreTicket: Int? = nil, pausedRequest: VideoFrameRequest? = nil,
    pausedTicket: Int? = nil
  ) {
    let isVsync = linkTicket != nil
    if isVsync { pumpLock.withLock { pumpQueued = false } }
    CGLLockContext(context)
    gate.lock()
    if let pausedTicket, !updates.acceptsPaused(pausedTicket, requested: true) {
      gate.unlock()
      CGLUnlockContext(context)
      return
    }
    if let pausedRequest {
      guard !playbackActive, attached, !swapPending, pausedRequest.isPending,
        pausedCaptures.contains(where: { $0 === pausedRequest })
      else {
        gate.unlock()
        CGLUnlockContext(context)
        return
      }
    }
    // Reuse the existing 250 ms fallback for missed update notifications.
    if let engine, !isVsync, restoreTicket == nil, offscreen.eventDriven {
      serviceOffscreen(engine, trigger: .fallback)
    }
    guard let engine, visible, !offscreen.ownsVideo,
      linkTicket == nil || linkTicket?.revision == linkRevision
    else {
      gate.unlock()
      CGLUnlockContext(context)
      return
    }
    guard CGLSetCurrentContext(context) == kCGLNoError,
      canRestore(restoreTicket, engine: engine)
    else {
      gate.unlock()
      CGLUnlockContext(context)
      return
    }
    // Keep dirty for the fallback if CA defers or refuses the paused wake.
    let pending =
      pausedTicket == nil
      ? bili_mpv_render_pending(engine) != 0 : bili_mpv_render_requested(engine) != 0
    var flags = bili_mpv_render_frame_flags(engine)
    let refresh = startupSlot(linkTicket)
    if isVsync || !playbackActive, swapPending {
      swap.drainDisplay(refresh: refresh, report: { bili_mpv_report_swap(engine) }, flags: {
        flags = bili_mpv_render_frame_flags(engine)
        return flags
      }) {
        var blocked: Int32 = 0
        return bili_mpv_render_offscreen_checked(
          engine, floating ? 1 : 0, 0, 0, nil, Int32(BILI_STARTUP_REDRAW), &blocked)
      }
    }
    let blocks = flags & Self.blockVsync != 0
    let paced = playbackActive && (smoothMotion || blocks)
    // Display-sync repeats/interpolates even without a fresh source frame. A timer or a CA
    // layout redraw must not consume BLOCK_VSYNC frames between display-link ticks.
    let display: Bool
    if let pausedTicket {
      display = updates.acceptsPaused(pausedTicket, requested: pending || flags != 0)
    } else {
      display =
        allowsDisplay(flags: flags, refresh: refresh) && (pausedRequest == nil || flags != 0)
        && (paced ? isVsync : (pending || force || (!playbackActive && flags != 0)))
    }
    vsyncDraw = display ? linkTicket : nil
    if display {
      if pausedTicket == nil { force = true }
      pausedUpdateDraw = pausedTicket
      restoreDraw = restoreTicket
    }
    gate.unlock()
    CGLUnlockContext(context)
    if display { displayFrame() }
    gate.withLock {
      vsyncDraw = nil
      pausedUpdateDraw = nil
      restoreDraw = nil
    }
  }
  private func startupSlot(_ ticket: VideoRefresh?) -> VideoRefresh? {
    ticket?.startupSlot(
      revision: linkRevision, startup: startup, attached: attached, visible: visible,
      exposed: exposed, active: drawingPlayback, videoNeeded: videoNeeded)
  }
  private func allowsDisplay(flags: UInt64, refresh: VideoRefresh?) -> Bool {
    startup.allowsDisplay(flags: flags) || swap.allowsRepeat(flags: flags, refresh: refresh)
  }
  private func canRestore(_ ticket: Int?, engine: OpaquePointer) -> Bool {
    guard let ticket else { return true }
    return force
      && updates.acceptsRestore(
        ticket, exposed: attached && exposed, active: playbackActive,
        flags: bili_mpv_render_frame_flags(engine), swapPending: swapPending)
  }
  private func offscreenTick(_ ticket: Int) {
    CGLLockContext(context)
    defer { CGLUnlockContext(context) }
    gate.lock()
    defer { gate.unlock() }
    guard let engine, offscreen.tick(ticket, now: DispatchTime.now().uptimeNanoseconds) else {
      return
    }
    serviceOffscreen(engine, trigger: .tick)
  }

  /// CGL and gate held, on renderQueue. Only a tick can drain a paced swap.
  /// mpv may queue the next frame asynchronously in response to that swap.
  private func serviceOffscreen(_ engine: OpaquePointer, trigger: OffscreenVideoClock.Trigger) {
    let tick = trigger == .tick
    guard offscreen.canDraw, tick || !swapPending else { return }
    let previous = CGLGetCurrentContext()
    guard CGLSetCurrentContext(context) == kCGLNoError else {
      offscreen.consume(-1)
      return
    }
    defer { CGLSetCurrentContext(previous) }
    let drained = tick && swap.take()
    if drained { bili_mpv_report_swap(engine) }
    _ = bili_mpv_render_pending(engine)
    let flags = bili_mpv_render_frame_flags(engine)
    guard flags & Self.framePresent != 0 else {
      // Keep the slot open for a wake following report_swap, but never poll
      // indefinitely after the last display-synced frame.
      if tick, !smoothMotion, !drained { updatePacing(blocked: false) }
      return
    }
    if !offscreen.slot, flags & Self.blockVsync != 0 {
      updatePacing(blocked: true)
      return
    }
    pendingCaptures.removeAll { !$0.isPending }
    var result: Int32 = -1
    var blocked: Int32 = 0
    let slot: Int32 = offscreen.slot ? 1 : 0
    if offscreen.canSkip(flags: flags, capture: !pendingCaptures.isEmpty, swapPending: swapPending)
    {
      let consumed = bili_mpv_consume_hidden(engine, slot)
      if consumed == 1 {
        if offscreen.completeSkip(trigger: trigger, swap: &swap) { bili_mpv_report_swap(engine) }
        return
      }
      offscreen.resetWarmup()
      if consumed < 0 {
        offscreen.consume(consumed)
        return
      }
      // The queue may have changed. The checked FBO path re-reads flags
      // before allocation and immediately before drawing.
    }
    let small = pendingCaptures.isEmpty && offscreen.matchesCadence(flags: flags)
    if visible, startup == .ready, let first = pendingCaptures.first {
      let linear = floating && edrOutput
      let pixels = VideoFramePixels(width: first.width, height: first.height, linear: linear) {
        result = bili_mpv_render_offscreen_checked(
          engine, linear ? 1 : 0, Int32(first.width), Int32(first.height), $0, slot, &blocked)
        return result == 2
      }
      // A frame may expire or become paced during allocation. Keep its original
      // request and deadline until a draw actually consumes the capture target.
      if result != 0 {
        var captures: [VideoFrameRequest] = []
        pendingCaptures.removeAll { request in
          guard request.width == first.width, request.height == first.height else { return false }
          captures.append(request)
          return true
        }
        deliver(pixels, to: captures)
      }
    } else {
      result = bili_mpv_render_offscreen_checked(
        engine, floating ? 1 : 0, 0, 0, nil, slot, &blocked)
    }
    if !smoothMotion, (blocked != 0) != offscreen.running {
      updatePacing(blocked: blocked != 0)
    }
    if offscreen.completeDraw(result, trigger: trigger, swap: &swap, small: small) {
      bili_mpv_report_swap(engine)
    }
  }

  /// Leave dirty, force and vsyncDraw to the normal pump. If CA rejects or defers
  /// this transaction, the display link can still pick up the very same update.
  private func pumpUpdate(offscreenTicket: Int? = nil) {
    CGLLockContext(context)
    gate.lock()
    var startupFrame = false
    var pausedTicket: Int?
    if let engine, offscreen.ownsVideo {
      if offscreenTicket == nil || offscreenTicket == offscreen.revision {
        serviceOffscreen(engine, trigger: offscreenTicket == nil ? .wakeup : .entry)
      }
    } else if offscreenTicket == nil, let engine, attached, startup == .presenting,
      CGLSetCurrentContext(context) == kCGLNoError
    {
      let flags = bili_mpv_render_frame_flags(engine)
      if visible, startup.allowsDisplay(flags: flags) {
        // Use the normal pump. Active BLOCK_VSYNC still needs a display-link tick.
        startupFrame = true
      } else if flags != 0, !swapPending, !visible || flags != 13 {
        // RESET may queue a redraw of the old image. Service the VO without
        // putting it on screen. A hidden paused startup has no display link.
        let first = startup.allowsHiddenFirstFrame(
          flags: flags, attached: attached, visible: visible, active: playbackActive,
          swapPending: swapPending, consumed: hiddenFirstFrameConsumed)
        var blocked: Int32 = 0
        let mode = first ? BILI_PAUSED_STARTUP : (flags == 3 ? BILI_STARTUP_REDRAW : 0)
        if bili_mpv_render_offscreen_checked(
          engine, floating ? 1 : 0, 0, 0, nil, Int32(mode), &blocked) > 0
        {
          swap.forgetStartup()
          if first { hiddenFirstFrameConsumed = true }
          bili_mpv_report_swap(engine)
        }
      }
    } else if offscreenTicket == nil, updates.paused {
      pausedTicket = updates.revision
    } else if offscreenTicket == nil, let engine, visible, updates.enabled, pauseDraw == nil {
      CGLSetCurrentContext(context)
      let flags = bili_mpv_render_frame_flags(engine)
      if updates.accepts(updates.revision, flags: flags, swapPending: swapPending) {
        updateDraw = updates.revision
      }
    }
    let display = updateDraw != nil
    gate.unlock()
    CGLUnlockContext(context)
    if startupFrame { pump() }
    if let pausedTicket { pump(pausedTicket: pausedTicket) }
    guard display else { return }
    displayFrame()
    gate.withLock { updateDraw = nil }
  }
  // Never hold either render lock while acquiring Core Animation's transaction lock.
  private func displayFrame() {
    setNeedsDisplay()
    display()
    CATransaction.flush()
  }
  func cancelPauseFrame() {
    gate.withLock {
      invalidateStartupRefresh()
      pauseRevision &+= 1
      pausedReadback.transition(now: DispatchTime.now().uptimeNanoseconds)
      updates.invalidate()
      offscreen.resetWarmup()
    }
  }
  func presentPauseFrame() {
    let revision = gate.withLock { pauseRevision }
    renderQueue.async { [target] in target.layer?.pumpPauseFrame(revision) }
  }
  static func canPresentPauseFrame(flags: UInt64, active: Bool, smooth: Bool) -> Bool {
    !active && !smooth && flags & (framePresent | blockVsync) == framePresent
  }
  // The stopped display link cannot pick up a last queued frame before mpv's 200 ms
  // timeout. Leave the dirty bit and force alone; CA rechecks the ticket and frame.
  private func pumpPauseFrame(_ revision: Int) {
    CGLLockContext(context)
    gate.lock()
    guard let engine, visible, revision == pauseRevision, !playbackActive, !smoothMotion else {
      gate.unlock()
      CGLUnlockContext(context)
      return
    }
    CGLSetCurrentContext(context)
    let display = Self.canPresentPauseFrame(
      flags: bili_mpv_render_frame_flags(engine), active: playbackActive, smooth: smoothMotion)
    if display { pauseDraw = revision }
    gate.unlock()
    CGLUnlockContext(context)
    guard display else { return }
    displayFrame()
    gate.withLock {
      pauseDraw = nil
      drawingPlayback = playbackActive
    }
  }
  /// Called on the display link thread once per refresh; coalesces into one queued pump.
  private func vsync() {
    let ticket = pumpLock.withLock { () -> VideoRefresh? in
      guard !pumpQueued else { return nil }
      pumpQueued = true
      linkSequence &+= 1
      return VideoRefresh(revision: linkRevision, sequence: linkSequence)
    }
    if let ticket { renderQueue.async { [target] in target.layer?.pump(linkTicket: ticket) } }
  }
  /// Gate held. Invalidate both the pending link callback and a transaction
  /// already handed to CA, even if the display link keeps running.
  private func invalidateStartupRefresh(entering stage: VideoStartup? = nil) {
    guard startup == .presenting || stage == .presenting else { return }
    pumpLock.withLock { linkRevision &+= 1 }
    vsyncDraw = nil
    swap.forgetStartup()
  }
  /// Call with `gate` held; querying the period must not briefly start an idle display link.
  private func ensureLink() {
    guard link == nil else { return }
    var created: CVDisplayLink?
    guard CVDisplayLinkCreateWithCGDisplay(linkDisplay, &created) == kCVReturnSuccess, let created else { return }
    CVDisplayLinkSetOutputHandler(created) { [target] _, _, _, _, _ in
      target.layer?.vsync()
      return kCVReturnSuccess
    }
    link = created
  }
  /// Call with `gate` held.
  private func updateLink(running: Bool) {
    if running {
      ensureLink()
      if let link, !CVDisplayLinkIsRunning(link) { CVDisplayLinkStart(link) }
    } else if let link, CVDisplayLinkIsRunning(link) {
      CVDisplayLinkStop(link)
      pumpLock.withLock { linkRevision &+= 1 }
      vsyncDraw = nil
    }
  }
  /// Follows the window to another screen so vsync matches the panel showing the video.
  func setDisplay(_ id: CGDirectDisplayID?, fallbackFPS: Int) -> Double {
    gate.lock()
    defer { gate.unlock() }
    if let id, id != linkDisplay {
      invalidateStartupRefresh()
      offscreen.resetWarmup()
      linkDisplay = id
      if let link { CVDisplayLinkSetCurrentCGDisplay(link, id) }
    }
    // Create the link even while paused so the first refresh override is not a guessed 60.
    ensureLink()
    let period = id == nil ? nil : link.map(CVDisplayLinkGetNominalOutputVideoRefreshPeriod)
    let rate = DisplayRefreshRate.hertz(
      periodValue: period?.timeValue ?? 0, timeScale: period?.timeScale ?? 0, fallback: fallbackFPS)
    if refresh != rate {
      invalidateStartupRefresh()
      offscreen.resetWarmup()
      refresh = rate
      updatePacing()
    }
    return rate
  }
  func setSmoothMotion(_ value: Bool) {
    gate.lock()
    offscreen.resetWarmup()
    if smoothMotion != value {
      invalidateStartupRefresh()
      updates.invalidate()
    }
    smoothMotion = value
    updatePacing()
    force = true
    gate.unlock()
  }
  override init(layer: Any) {
    let source = layer as! VideoLayer
    pixel = CGLRetainPixelFormat(source.pixel)
    context = CGLRetainContext(source.context)
    floating = source.floating
    // Presentation copies must not own or access the live mpv engine.
    super.init(layer: layer)
  }
  required init?(coder: NSCoder) { fatalError() }
  deinit {
    if let link { CVDisplayLinkStop(link) }
    CGLReleaseContext(context)
    CGLReleasePixelFormat(pixel)
  }
  override func copyCGLPixelFormat(forDisplayMask mask: UInt32) -> CGLPixelFormatObj {
    CGLRetainPixelFormat(pixel)
  }
  override func copyCGLContext(forPixelFormat pf: CGLPixelFormatObj) -> CGLContextObj {
    CGLRetainContext(context)
  }
  /// mpv's target is linear BT.2020 (EDR) rather than sRGB; captures convert accordingly.
  private var edrOutput = false
  /// The layer's backing store: half floats for EDR, HDR sources and diagnostics; 8-bit RGBA for
  /// SDR output. mpv still renders into the context's own framebuffer either way.
  func configureDisplay(edr: Bool, deep: Bool, scale: CGFloat) {
    let deep = floating && deep
    gate.lock()
    invalidateStartupRefresh()
    edrOutput = edr
    gate.unlock()
    invalidateFrame()
    contentsFormat = deep ? .RGBA16Float : .RGBA8Uint
    colorspace = CGColorSpace(name: edr ? CGColorSpace.extendedLinearITUR_2020 : CGColorSpace.sRGB)
    wantsExtendedDynamicRangeContent = edr
    contentsScale = scale
  }
  /// Gate held. Only one owner may pace the VO. Cancelled timer events and
  /// already queued display-link pumps cannot cross an ownership change.
  private func updatePacing(blocked: Bool? = nil) {
    let revision = offscreen.revision
    offscreen.configure(
      attached: attached, exposed: exposed, active: playbackActive && engine != nil,
      smooth: smoothMotion, refresh: refresh, visible: visible, videoNeeded: videoNeeded,
      audioOnly: audioOnly, swapPending: swapPending, blocked: blocked)
    if offscreen.revision != revision {
      offscreenTimer?.cancel()
      offscreenTimer = nil
      updateLink(running: false)
      if let interval = offscreen.interval {
        let ticket = offscreen.revision
        let timer = DispatchSource.makeTimerSource(flags: .strict, queue: renderQueue)
        timer.schedule(
          deadline: .now() + .nanoseconds(interval), repeating: .nanoseconds(interval),
          leeway: .microseconds(200))
        timer.setEventHandler { @Sendable [target] in target.layer?.offscreenTick(ticket) }
        offscreenTimer = timer
        timer.activate()
      }
    }
    let wasPaused = updates.paused
    updates.configure(
      exposed: exposed && visible, active: playbackActive, smooth: smoothMotion,
      readable: attached && visible && !offscreen.ownsVideo, startup: startup)
    if let engine {
      let wake =
        updates.enabled || updates.paused || offscreen.ownsVideo
        || (attached && startup == .presenting)
      bili_mpv_render_enable_wakeup(engine, wake ? 1 : 0)
    }
    updateLink(running: offscreen.usesDisplayLink)
    if updates.paused && !wasPaused {
      // The final presentation can race subscription or be waiting for the last swap.
      let ticket = updates.revision
      renderQueue.async { [target] in target.layer?.pump(pausedTicket: ticket) }
    }
    if blocked == nil, offscreen.eventDriven, revision != offscreen.revision {
      // A frame may have arrived before enabling the coalesced callback.
      let ticket = offscreen.revision
      renderQueue.async { [target] in target.layer?.pumpUpdate(offscreenTicket: ticket) }
    }
    if !offscreen.usesDisplayLink, !offscreen.ownsVideo, swapPending {
      let ticket = swap.revision
      renderQueue.async { [target] in target.layer?.finishSwap(ticket) }
    }
  }
  func bind(player: UUID, reveal: @escaping @MainActor @Sendable (UUID) -> Void) -> Bool {
    gate.withLock { handoff.bind(player: player, reveal: reveal) }
  }
  func unbind() { gate.withLock { handoff.unbind() } }
  func confirmDisplay(_ ticket: UUID) -> Bool { gate.withLock { handoff.confirm(ticket) } }
  func setVideoStartup(_ stage: VideoStartup) {
    gate.withLock {
      guard stage != startup else { return }
      invalidateStartupRefresh(entering: stage)
      startup = stage
      hiddenFirstFrameConsumed = false
      updates.invalidate()
      offscreen.resetWarmup()
      if stage == .opening || stage == .idle {
        handoff.invalidate()
        force = true
      }
      updatePacing()
      // Cover callbacks that raced subscription, and a frame already held
      // offscreen when RESTART arrived. Recheck the live stage in the pump.
      if stage == .presenting {
        renderQueue.async { [target] in target.layer?.pumpUpdate() }
      } else if stage == .ready, force, visible {
        renderQueue.async { [target] in target.layer?.pump() }
      }
    }
  }
  func setVisible(_ value: Bool, exposed: Bool = false, attached: Bool = false) {
    gate.lock()
    let stopping = visible && !value
    let joining = (!self.attached || visible != value) && attached && startup == .presenting
    let restoring = !self.exposed && value && exposed && attached
    if visible != value || self.attached != attached || self.exposed != (value && exposed) {
      invalidateStartupRefresh()
      offscreen.resetWarmup()
      updates.invalidate()
    }
    visible = value
    self.attached = attached
    self.exposed = value && exposed
    if restoring { force = true }
    if stopping {
      pendingCaptures.removeAll()
      pausedCaptures.removeAll()
    }
    updatePacing()
    let ticket = updates.revision
    gate.unlock()
    if joining { renderQueue.async { [target] in target.layer?.pumpUpdate() } }
    if restoring { renderQueue.async { [target] in target.layer?.pump(restoreTicket: ticket) } }
  }
  func setPlaybackActive(_ value: Bool, videoNeeded: Bool = true, audioOnly: Bool = false) {
    gate.lock()
    let stopping = playbackActive && !value
    if playbackActive != value || self.videoNeeded != (value && videoNeeded)
      || self.audioOnly != audioOnly
    {
      invalidateStartupRefresh()
      offscreen.resetWarmup()
      updates.invalidate()
    }
    playbackActive = value
    self.videoNeeded = value && videoNeeded
    self.audioOnly = audioOnly
    if audioOnly { handoff.invalidate() }
    if stopping {
      pendingCaptures.removeAll()
      pausedReadback.transition(now: DispatchTime.now().uptimeNanoseconds)
    }
    if value { pausedCaptures.removeAll() }
    updatePacing()
    gate.unlock()
  }
  func suspendOffscreen() {
    gate.withLock {
      invalidateStartupRefresh()
      updates.invalidate()
      offscreen.resetWarmup()
      videoNeeded = false
      updatePacing()
    }
  }
  /// Drain a real outstanding swap when pacing stops, without waiting on the UI thread.
  private func finishSwap(_ ticket: Int) {
    CGLLockContext(context)
    defer { CGLUnlockContext(context) }
    gate.lock()
    defer { gate.unlock() }
    guard let engine, swapPending, !offscreen.ownsVideo, !offscreen.usesDisplayLink else { return }
    CGLSetCurrentContext(context)
    if swap.take(ticket) {
      bili_mpv_report_swap(engine)
      if startup == .presenting {
        renderQueue.async { [target] in target.layer?.pumpUpdate() }
      }
    }
  }
  func invalidateFrame() {
    gate.lock()
    force = true
    offscreen.resetWarmup()
    gate.unlock()
  }
  override func canDraw(
    inCGLContext ctx: CGLContextObj, pixelFormat pf: CGLPixelFormatObj,
    forLayerTime t: CFTimeInterval, displayTime ts: UnsafePointer<CVTimeStamp>?
  ) -> Bool {
    CGLLockContext(context)
    defer { CGLUnlockContext(context) }
    gate.lock()
    defer { gate.unlock() }
    guard let engine, visible, !offscreen.ownsVideo, !playbackActive || !swapPending else {
      return false
    }
    guard CGLSetCurrentContext(context) == kCGLNoError,
      canRestore(restoreDraw, engine: engine)
    else { return false }
    let flags = bili_mpv_render_frame_flags(engine)
    guard allowsDisplay(flags: flags, refresh: startupSlot(vsyncDraw)) else { return false }
    if let pausedUpdateDraw {
      return updates.acceptsPaused(
        pausedUpdateDraw, requested: flags != 0 || bili_mpv_render_requested(engine) != 0)
    }
    if let updateDraw {
      return updates.accepts(
        updateDraw, flags: flags, swapPending: swapPending)
    }
    let active = drawingPlayback
    if !active, let pauseDraw {
      return pauseDraw == pauseRevision
        && Self.canPresentPauseFrame(
          flags: flags, active: playbackActive, smooth: smoothMotion)
    }
    let pending = bili_mpv_render_pending(engine) != 0
    let blocks = flags & Self.blockVsync != 0
    if active && (smoothMotion || blocks) { return vsyncDraw != nil }
    return pending || force || (!active && flags != 0)
  }
  override func draw(
    inCGLContext ctx: CGLContextObj, pixelFormat pf: CGLPixelFormatObj,
    forLayerTime t: CFTimeInterval, displayTime ts: UnsafePointer<CVTimeStamp>?
  ) {
    var captures: [VideoFrameRequest] = []
    var pixels: VideoFramePixels?
    var readback = Readback.busy
    var reveal: (@MainActor @Sendable () -> Void)?
    defer {
      // Let displayFrame flush its CA transaction first. Never enter the UI
      // while holding either render lock, including for draws during layout.
      if let reveal { renderQueue.async { DispatchQueue.main.async(execute: reveal) } }
    }
    defer { if !captures.isEmpty { deliver(pixels, to: captures) } }
    CGLLockContext(context)
    defer { CGLUnlockContext(context) }
    gate.lock()
    defer { gate.unlock() }
    guard let engine, visible, !offscreen.ownsVideo, !playbackActive || !swapPending else { return }
    guard CGLSetCurrentContext(context) == kCGLNoError,
      canRestore(restoreDraw, engine: engine)
    else { return }
    let flags = bili_mpv_render_frame_flags(engine)
    let refresh = startupSlot(vsyncDraw)
    guard allowsDisplay(flags: flags, refresh: refresh) else { return }
    if let pausedUpdateDraw {
      guard
        updates.acceptsPaused(
          pausedUpdateDraw, requested: flags != 0 || bili_mpv_render_requested(engine) != 0)
      else { return }
    }
    if let updateDraw {
      guard updates.accepts(updateDraw, flags: flags, swapPending: swapPending) else { return }
    }
    let active = drawingPlayback
    if !active, let pauseDraw {
      guard pauseDraw == pauseRevision,
        Self.canPresentPauseFrame(
          flags: flags, active: playbackActive, smooth: smoothMotion)
      else { return }
      pauseRevision &+= 1
    }
    let blocks = flags & Self.blockVsync != 0
    let paced = active && (smoothMotion || blocks)
    guard !paced || vsyncDraw != nil else { return }
    vsyncDraw = nil
    if !pendingCaptures.isEmpty { pendingCaptures.removeAll { !$0.isPending } }
    let first = startup == .ready ? pendingCaptures.first : nil
    if let first,
      first.canReadBeforeDisplay(
        idleRequest: idleCapture, active: playbackActive, paced: paced, flags: flags,
        swapPending: swapPending)
    {
      // The bridge rechecks NEXT_FRAME_INFO. If a frame races even that check, the
      // immediately following screen render presents it and owns the only swap.
      idleCapture = nil
      readback = readPixels(first, engine: engine, blit: false)
    }
    // The framebuffer Core Animation hands us follows the pixel format (half floats when
    // `floating`), whatever the layer's contentsFormat; tell mpv what it really draws into.
    let result = bili_mpv_render(engine, floating ? 1 : 0)
    if result > 0 { force = false }
    if result > 0, let first {
      let fresh = flags & (Self.framePresent | Self.redraw) == Self.framePresent
      if case .busy = readback,
        let source = first.source(
          paced: paced, blocks: blocks, fresh: fresh, active: playbackActive,
          exact: matchesViewport(first))
      {
        readback = readPixels(first, engine: engine, blit: source == .display)
      }
      if case .finished(let image) = readback {
        pixels = image
        // A burst targeting this frame needs one readback and one colour conversion.
        pendingCaptures.removeAll { request in
          guard request.sharesReadback(with: first) else { return false }
          captures.append(request)
          return true
        }
      }
    }
    super.draw(inCGLContext: ctx, pixelFormat: pf, forLayerTime: t, displayTime: ts)
    if attached { reveal = handoff.screenDraw(result: result, audioOnly: audioOnly) }
    if paced {
      swap.completeDisplay(result, flags: flags, refresh: refresh)
    } else if result > 0 {
      swap.forgetStartup()
      bili_mpv_report_swap(engine)
    }
    if result > 0, !playbackActive, flags != 0 {
      pausedReadback.transition(now: DispatchTime.now().uptimeNanoseconds)
    }
  }

  private func matchesViewport(_ request: VideoFrameRequest) -> Bool {
    var viewport = [GLint](repeating: 0, count: 4)
    glGetIntegerv(GLenum(GL_VIEWPORT), &viewport)
    return viewport[0] == 0 && viewport[1] == 0
      && viewport[2] == request.width && viewport[3] == request.height
  }

  func captureFrame(_ request: VideoFrameRequest) {
    // A hidden window or stalled display link may never draw. The deadline must be
    // independent of both the render queue and the queue doing colour conversion.
    DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: request.deadline) {
      request.finish(nil)
    }
    renderQueue.async { [target] in
      guard let layer = target.layer else {
        request.finish(nil)
        return
      }
      layer.prepareCapture(request)
    }
  }

  fileprivate func prepareCapture(_ request: VideoFrameRequest) {
    let accepted = gate.withLock {
      guard request.isPending, engine != nil, visible, attached, startup != .idle else {
        return false
      }
      offscreen.resetWarmup()
      if request.paused {
        guard !playbackActive else { return false }
        pausedCaptures.removeAll { !$0.isPending }
        pausedCaptures.append(request)
      } else {
        pendingCaptures.removeAll { !$0.isPending }
        pendingCaptures.append(request)
      }
      return true
    }
    guard accepted else {
      request.finish(nil)
      return
    }
    if request.paused {
      // Let concurrent screenshot and Live Text submissions join the same batch.
      renderQueue.async { [target] in target.layer?.checkPausedCapture(request, attempt: 0) }
      return
    }
    // Leave normal playback on its existing cadence. Give an idle redraw one chance
    // through the same pump; it still respects display-sync and BLOCK_VSYNC.
    renderQueue.asyncAfter(deadline: .now() + .milliseconds(80)) { [target] in
      guard let layer = target.layer, request.isPending else { return }
      let redraw = layer.gate.withLock {
        guard layer.pendingCaptures.contains(where: { $0 === request }) else { return false }
        layer.idleCapture = request
        layer.force = true
        return true
      }
      if redraw {
        layer.pump()
        layer.gate.withLock { layer.idleCapture = nil }
      }
    }
  }

  /// Run on renderQueue. A busy read never owns a swap or resets the deadline.
  private func checkPausedCapture(_ request: VideoFrameRequest, attempt: Int) {
    var captures: [VideoFrameRequest] = []
    var pixels: VideoFramePixels?
    var retry = false
    var present = false
    var pausedTicket: Int?
    defer {
      if !captures.isEmpty { deliver(pixels, to: captures) }
      if retry, request.isPending {
        if present { pump(pausedRequest: request, pausedTicket: pausedTicket) }
        let delay = attempt < 4 ? 8 : (attempt < 10 ? 20 : 60)
        renderQueue.asyncAfter(deadline: .now() + .milliseconds(delay)) { [target] in
          target.layer?.checkPausedCapture(request, attempt: attempt + 1)
        }
      }
    }
    CGLLockContext(context)
    defer { CGLUnlockContext(context) }
    gate.lock()
    defer { gate.unlock() }
    pausedCaptures.removeAll { !$0.isPending }
    let queued = pausedCaptures.contains(where: { $0 === request })
    guard let engine, CGLSetCurrentContext(context) == kCGLNoError else {
      guard queued else { return }
      pausedCaptures.removeAll { $0 === request }
      captures = [request]
      return
    }
    let now = DispatchTime.now().uptimeNanoseconds
    let action = pausedReadback.action(
      for: request, queued: queued, attached: attached, visible: visible, active: playbackActive,
      startup: startup, swapPending: swapPending, flags: bili_mpv_render_frame_flags(engine),
      now: now)
    switch action {
    case .ignore:
      // Another request may have taken this batch for conversion already.
      return
    case .cancel:
      pausedCaptures.removeAll { $0 === request }
      captures = [request]
    case .wait, .present:
      retry = true
      present = action == .present
      if updates.paused { pausedTicket = updates.revision }
    case .read:
      let pts = request.expectedPTS(now: now)
      switch readPixels(request, engine: engine, blit: false, expectedPTS: pts) {
      case .busy:
        retry = true
        // CA may have deferred the wake or the fallback transaction.
        // A timed-out current image has an update but no NEXT_FRAME_INFO.
        if updates.paused, bili_mpv_render_requested(engine) != 0 {
          pausedTicket = updates.revision
          present = true
        }
      case .finished(let image):
        pixels = image
        pausedCaptures.removeAll { other in
          guard request.sharesReadback(with: other),
            pts.isFinite || !other.expectedPTS(now: now).isFinite
          else { return false }
          captures.append(other)
          return true
        }
      }
    }
  }

  private enum Readback {
    case busy
    case finished(VideoFramePixels?)
  }

  /// Requires CGL → gate. No client API calls, image conversion or callbacks here.
  private func readPixels(
    _ request: VideoFrameRequest, engine: OpaquePointer, blit: Bool, expectedPTS: Double = .nan
  ) -> Readback {
    let linear = floating && edrOutput
    var result: Int32 = -1
    let pixels = VideoFramePixels(width: request.width, height: request.height, linear: linear) {
      result = bili_mpv_capture_checked(
        engine, Int32(request.width), Int32(request.height), linear ? 1 : 0,
        blit ? 1 : 0, expectedPTS, $0)
      return result == 1
    }
    return result == 0 ? .busy : .finished(pixels)
  }

  private func deliver(_ pixels: VideoFramePixels?, to requests: [VideoFrameRequest]) {
    captureQueue.async {
      guard requests.contains(where: { $0.isPending }) else { return }
      let image = pixels?.image()
      for request in requests { request.finish(image) }
    }
  }
  var isLive: Bool { gate.lock(); defer { gate.unlock() }; return engine != nil }
  func statistics() -> String {
    gate.lock()
    defer { gate.unlock() }
    guard let engine else { return "stopped" }
    var result = [CChar](repeating: 0, count: 512)
    bili_mpv_render_stats(engine, &result, result.count)
    return String(cString: result) + " pollMilliseconds=250 " + offscreenEvidence
  }
  var offscreenEvidence: String {
    gate.withLock {
      "offscreenActive=\(offscreen.ownsVideo ? 1 : 0) offscreenStarts=\(offscreen.starts)"
        + " offscreenStops=\(offscreen.stops) offscreenTicks=\(offscreen.ticks)"
        + " offscreenFrames=\(offscreen.frames) offscreenFailures=\(offscreen.failures)"
        + " offscreenSwaps=\(swap.offscreenSwaps) offscreenTimer=\(offscreen.running ? 1 : 0)"
        + " offscreenEventFrames=\(offscreen.eventFrames)"
        + " offscreenWakeFrames=\(offscreen.wakeFrames)"
        + " offscreenPacedFrames=\(offscreen.frames - offscreen.eventFrames)"
        + " offscreenSkips=\(offscreen.skips) offscreenSkipSwaps=\(swap.offscreenSkipSwaps)"
        + " offscreenEventSkips=\(offscreen.eventSkips)"
        + " offscreenWakeSkips=\(offscreen.wakeSkips)"
        + " offscreenPacedSkips=\(offscreen.skips - offscreen.eventSkips)"
    }
  }
  func stop() {
    isAsynchronous = false
    CGLLockContext(context)
    defer { CGLUnlockContext(context) }
    gate.lock()
    defer { gate.unlock() }
    invalidateStartupRefresh()
    handoff.unbind()
    displaySource?.cancel()
    displaySource = nil
    offscreenTimer?.cancel()
    offscreenTimer = nil
    offscreen.configure(attached: false, exposed: false, active: false, smooth: false, refresh: 0)
    pendingCaptures.removeAll()
    pausedCaptures.removeAll()
    if let link { CVDisplayLinkStop(link) }
    link = nil
    guard let engine else { return }
    CGLSetCurrentContext(context)
    if swap.take() { bili_mpv_report_swap(engine) }
    bili_mpv_render_destroy(engine)
    CGLSetCurrentContext(nil)
    // Queued CA/timer callbacks acquire both locks and see nil before touching mpv.
    self.engine = nil
  }
}
