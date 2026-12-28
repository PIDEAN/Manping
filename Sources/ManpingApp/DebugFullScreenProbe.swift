#if DEBUG
import AppKit
import ManpingCore

/// Runs only in the offline UI fixture. Each leg is timed from the toggle to AppKit's
/// did-enter/did-exit notification. The render counter measures mpv draws, not physical scanout.
@MainActor enum DebugFullScreenProbe {
  private static var started = false

  nonisolated static let localMedia: URL? = {
    let environment = ProcessInfo.processInfo.environment
    guard ProcessInfo.processInfo.arguments.contains("--ui-fixture"),
      environment["MANPING_FS_PROBE"] != nil, let path = environment["MANPING_FS_MEDIA"]
    else { return nil }
    return URL(fileURLWithPath: path)
  }()

  static func startIfRequested(model: AppModel) {
    let environment = ProcessInfo.processInfo.environment
    guard !started, DebugUIFixtures.enabled, let path = environment["MANPING_FS_PROBE"] else { return }
    started = true
    Task {
      let report = await run(model: model, environment: environment)
      do {
        let data = try JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys])
        try data.write(to: URL(fileURLWithPath: path), options: .atomic)
      } catch { print("Full-screen probe could not write its report: \(error)") }
      NSApp.terminate(nil)
    }
  }

  private static func sample(_ window: NSWindow, _ label: String) -> [String: Any] {
    let screen = window.screen
    func values(_ rect: NSRect) -> [CGFloat] { [rect.minX, rect.minY, rect.width, rect.height] }
    return [
      "label": label, "visible": window.isVisible, "miniaturized": window.isMiniaturized,
      "occlusionVisible": window.occlusionState.contains(.visible), "onActiveSpace": window.isOnActiveSpace,
      "key": window.isKeyWindow, "appActive": NSApp.isActive, "level": window.level.rawValue,
      "frontAtCenter": frontAtCenter(window),
      "fullScreen": window.styleMask.contains(.fullScreen), "frame": values(window.frame),
      "screen": screen?.localizedName as Any? ?? NSNull(),
      "screenFrame": screen.map { values($0.frame) } as Any? ?? NSNull(),
      "screenVisibleFrame": screen.map { values($0.visibleFrame) } as Any? ?? NSNull(),
    ]
  }

  private static func frontAtCenter(_ window: NSWindow) -> Bool {
    let point = NSPoint(x: window.frame.midX, y: window.frame.midY)
    return NSWindow.windowNumber(at: point, belowWindowWithWindowNumber: 0) == window.windowNumber
  }

  private static func wait(_ seconds: Double, until condition: () -> Bool) async -> Bool {
    let deadline = CACurrentMediaTime() + seconds
    while !condition() {
      if CACurrentMediaTime() >= deadline { return false }
      try? await Task.sleep(for: .milliseconds(50))
    }
    return true
  }

  private static func toggle(_ window: NSWindow, entering: Bool, counter: (() -> Int)?,
    action: () -> Void) async -> (completed: Bool, stalled: Bool, trace: [String: Any]) {
    var completedAt: CFTimeInterval?
    let center = NotificationCenter.default
    let token = center.addObserver(forName: entering ? NSWindow.didEnterFullScreenNotification : NSWindow.didExitFullScreenNotification,
      object: window, queue: .main) { _ in
        MainActor.assumeIsolated { completedAt = CACurrentMediaTime() }
      }
    defer { center.removeObserver(token) }
    let initial = counter?()
    var frames = initial
    let start = CACurrentMediaTime()
    var lastSample = start, lastAdvance = start, maxSampleGap = 0.0, maxDrawGap = 0.0
    action()
    // Include the first second back on the desktop, where an exit stall can outlast didExit.
    repeat {
      try? await Task.sleep(for: .milliseconds(25))
      let next = counter?()
      let now = CACurrentMediaTime()
      maxSampleGap = max(maxSampleGap, now - lastSample)
      if counter != nil { maxDrawGap = max(maxDrawGap, now - lastAdvance) }
      if next != frames { lastAdvance = now; frames = next }
      lastSample = now
      if let completedAt, now - completedAt >= 1 { break }
    } while lastSample - start < 12
    var trace: [String: Any] = ["leg": entering ? "enter" : "exit", "startUptimeSeconds": start,
      "maxMainSampleGapMs": (maxSampleGap * 1000).rounded()]
    if let completedAt { trace["notificationMs"] = ((completedAt - start) * 1000).rounded() }
    if let frames, let initial {
      trace["draws"] = frames - initial
      trace["maxObservedDrawGapMs"] = (maxDrawGap * 1000).rounded()
    }
    return (completedAt != nil, maxSampleGap >= 1 || maxDrawGap >= 1, trace)
  }

  private static func run(model: AppModel, environment: [String: String]) async -> [String: Any] {
    var samples: [[String: Any]] = [], transitions: [[String: Any]] = []
    func report(_ error: String? = nil) -> [String: Any] {
      var result: [String: Any] = ["passed": error == nil, "samples": samples, "transitions": transitions]
      if let error { result["error"] = error }
      return result
    }
    guard await wait(20, until: { model.fixtureReady }),
      let main = (NSApp.delegate as? AppDelegate)?.window else { return report("Fixture window unavailable") }
    NSApp.activate()
    main.makeKeyAndOrderFront(nil)
    model.open(Video(bvid: DebugUIFixtures.bvid, title: "全屏自检", aid: 100))
    guard await wait(10, until: { model.player.surface?.window === main }) else { return report("Player did not attach") }
    if environment["MANPING_FS_WINDOW"] == "detached" {
      model.togglePlaybackWindow()
      guard await wait(10, until: {
        guard let host = model.player.surface?.window else { return false }
        return host !== main && model.playbackDetached
      }) else { return report("Detached player did not attach") }
    }
    guard let surface = model.player.surface, let window = surface.window else { return report("Player window unavailable") }
    if environment["MANPING_FS_COMPACT"] == "1" {
      guard let coordinator = window.delegate as? M7PlaybackWindowCoordinator else {
        return report("Compact mode requires the detached player")
      }
      coordinator.applyDisplayMode("compact")
    }
    let requestedScreen = environment["MANPING_FS_SCREEN"]
    if let name = requestedScreen {
      guard let screen = NSScreen.screens.first(where: { $0.localizedName == name }) else {
        return report("Requested screen unavailable: \(name)")
      }
      window.setFrame(playerExitFrame(window.frame, screen: screen.frame, visible: screen.visibleFrame), display: true)
    }
    if let raw = environment["MANPING_FS_FRAME"] {
      let parts = raw.split(separator: ",", omittingEmptySubsequences: false)
      let v = parts.compactMap { Double($0) }
      guard parts.count == 4, v.count == 4, v.allSatisfy(\.isFinite), v[2] > 0, v[3] > 0 else {
        return report("Invalid initial frame")
      }
      window.setFrame(NSRect(x: v[0], y: v[1], width: v[2], height: v[3]), display: true)
    }
    guard await wait(5, until: { window.isKeyWindow && NSApp.isActive &&
      (requestedScreen == nil || window.screen?.localizedName == requestedScreen) }) else { return report("Initial window or screen did not match") }

    var counter: (() -> Int)?
    if let media = localMedia {
      guard FileManager.default.isReadableFile(atPath: media.path) else { return report("Local media unavailable") }
      model.player.load(video: media, audio: nil)
      model.player.set("loop-file", "inf")
      model.player.set("mute", "yes")
      guard await wait(10, until: { surface.renderReady }) else { return report("Video renderer unavailable") }
      let count = surface.diagnosticFrameCounter()
      let first = count()
      guard await wait(10, until: { model.player.time > 0 && count() > first + 2 }) else {
        return report("Local media did not start drawing")
      }
      counter = count
    }
    let cycles = min(10, max(1, Int(environment["MANPING_FS_CYCLES"] ?? "") ?? 1))
    for _ in 0..<cycles {
      samples.append(sample(window, "before"))
      let expectedLevel = window.level
      let displayID = window.screen?.cgDirectDisplayID
      for entering in [true, false] {
        let leg = await toggle(window, entering: entering, counter: counter, action: model.togglePlayerFullScreen)
        transitions.append(leg.trace)
        samples.append(sample(window, entering ? "fullScreen" : "afterExit"))
        guard leg.completed, window.styleMask.contains(.fullScreen) == entering else { return report("Transition did not complete") }
        guard model.player.surface === surface else { return report("Player surface replaced") }
        guard surface.window === window else { return report("Player surface left its window") }
        guard !leg.stalled else { return report("One-second gap in UI sampling or video draws") }
        if !entering && (!window.isKeyWindow || !NSApp.isActive || !window.isOnActiveSpace) {
          return report("Window lost the foreground after exit")
        }
      }
      // Stage Manager can shelve a window after the Space animation has finished.
      try? await Task.sleep(for: .milliseconds(1500))
      samples.append(sample(window, "settled"))
      guard window.isVisible, !window.isMiniaturized, window.occlusionState.contains(.visible), frontAtCenter(window),
        window.isOnActiveSpace, window.isKeyWindow, NSApp.isActive, window.level == expectedLevel,
        let screen = window.screen, screen.visibleFrame.contains(window.frame),
        !NSScreen.screens.contains(where: { $0.cgDirectDisplayID == displayID }) || screen.cgDirectDisplayID == displayID
      else { return report("Window did not stay in front on the expected desktop") }
    }
    return report()
  }
}
#endif
