#if DEBUG
import AppKit
import ManpingCore
import Combine
import Foundation

/// Debug-only: samples the real playback path once per second and writes a JSON report,
/// so real-network playback (quality, codec, decoder, CDN, stalls) can be verified without
/// screenshots. Scripted `actions` ("t:action[=value]" separated by ",") exercise the same
/// model entry points the UI uses. The report never contains media URLs or credentials.
@MainActor enum DebugPlaybackReport {
  private static var timer: Timer?
  private static var samples: [[String: Any]] = []
  private static var pauseActions: [[String: Any]] = []
  /// objectWillChange emissions since the last sample: each one re-renders every observing view.
  private static var appChanges = 0, playerChanges = 0, cdnChanges = 0
  private static var observations: [AnyCancellable] = []

  static func start(model: AppModel, path: String, seconds: Double, actions: String) {
    samples = []
    pauseActions = []
    let started = Date()
    observations = [
      model.objectWillChange.sink { _ in appChanges += 1 },
      model.cdn.objectWillChange.sink { _ in cdnChanges += 1 },
    ]
    var observedPlayer: ObjectIdentifier?
    for action in actions.split(separator: ",") {
      let parts = action.split(separator: ":", maxSplits: 1).map(String.init)
      guard parts.count == 2, let at = Double(parts[0]) else { continue }
      Timer.scheduledTimer(withTimeInterval: at, repeats: false) { _ in
        MainActor.assumeIsolated { perform(parts[1], model: model, started: started) }
      }
    }
    DanmakuMotionProbe.enable()
    timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { _ in
      MainActor.assumeIsolated {
        let elapsed = Date().timeIntervalSince(started)
        if observedPlayer != ObjectIdentifier(model.player) {
          observedPlayer = ObjectIdentifier(model.player)
          observations.append(model.player.objectWillChange.sink { _ in playerChanges += 1 })
        }
        var sample = snapshot(model: model, elapsed: elapsed)
        sample["appChanges"] = appChanges; sample["playerChanges"] = playerChanges; sample["cdnChanges"] = cdnChanges
        appChanges = 0; playerChanges = 0; cdnChanges = 0
        samples.append(sample)
        if elapsed >= seconds {
          timer?.invalidate()
          var report: [String: Any] = ["samples": samples, "final": samples.last ?? [:]]
          if DebugUIFixtures.enabled { report["pauseActions"] = pauseActions }
          if let data = try? JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys]) {
            try? data.write(to: URL(fileURLWithPath: path))
          }
          // An error alert is window-modal and makes terminate(_:) a no-op; exit directly.
          model.shutdown()
          exit(0)
        }
      }
    }
  }

  /// Accessory apps cannot reliably enter a native Space. Exercise the immersive layout at
  /// the display's real pixel size without activating the app or changing the user's Space.
  static func showImmersiveFixture(model: AppModel) {
    guard DebugUIFixtures.enabled, let window = (NSApp.delegate as? AppDelegate)?.window,
      let screen = window.screen else { return }
    (window as? PlayerHostWindow)?.usesUnconstrainedFixtureFrame = true
    model.setWindowFullScreen(true, detached: false)
    window.styleMask = [.borderless]
    window.setFrame(screen.frame, display: true)
  }

  private static func perform(_ action: String, model: AppModel, started: Date) {
    let parts = action.split(separator: "=", maxSplits: 1).map(String.init)
    switch parts[0] {
    case "seek": if let value = parts.dropFirst().first.flatMap(Double.init) { model.player.seek(value) }
    case "pause":
      let player = model.player
      guard DebugUIFixtures.enabled else { player.togglePause(); return }
      let t = Date().timeIntervalSince(started), before = player.paused
      player.togglePause()
      pauseActions.append(["t": t, "before": before, "after": player.paused])
    case "screenshot": model.takePlayerScreenshot()
    case "capture-frame":
      guard DebugUIFixtures.enabled,
        let index = ProcessInfo.processInfo.arguments.firstIndex(of: "--ui-playback-report"),
        ProcessInfo.processInfo.arguments.indices.contains(index + 1) else { return }
      let output = URL(fileURLWithPath: ProcessInfo.processInfo.arguments[index + 1])
        .deletingPathExtension().appendingPathExtension("png")
      Task {
        guard let image = await model.player.captureFrame() else { print("Playback frame capture failed"); return }
        if await PlaybackFrameWriter.shared.save(image, to: output, jpeg: false) {
          print("Playback frame capture ready: \(image.width)x\(image.height)")
        } else { print("Playback frame capture write failed") }
      }
    case "audio-only": model.player.setAudioOnly(parts.dropFirst().first != "0")
    case "quality":
      if let qn = parts.dropFirst().first.flatMap(Int.init),
        let stream = model.manifest?.video.first(where: { $0.quality == qn }) { model.changeQuality(stream) }
    case "codec":
      if let prefix = parts.dropFirst().first,
        let stream = model.manifest?.video.first(where: { $0.quality == model.selectedStream?.quality && $0.codec.hasPrefix(prefix) }) {
        model.changeQuality(stream)
      }
    case "cdn": if let host = parts.dropFirst().first { model.cdn.select(host: host) }
    case "cdn-auto": model.cdn.select(host: nil)
    case "cdn-probe": model.cdn.reprobe()
    case "speed": if let value = parts.dropFirst().first.flatMap(Double.init) { model.player.setSpeed(value) }
    case "next": model.playNext()
    // Full-screen transitions: toggle the window showing the picture, or move it to the
    // standalone window. `danmaku-sample` fills every lane with scrolling, top and bottom lines
    // from the current position, so captured frames show the danmaku size during transitions.
    case "screen":
      // Move only this fixture's own window; never activate it or move the user's pointer.
      guard DebugUIFixtures.enabled, let id = parts.dropFirst().first.flatMap(UInt32.init),
        let screen = NSScreen.screens.first(where: {
          ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value == id
        }), let window = (NSApp.delegate as? AppDelegate)?.window else { return }
      let size = window.frame.size
      window.setFrameOrigin(NSPoint(x: screen.frame.midX - size.width / 2, y: screen.frame.midY - size.height / 2))
    case "smooth-motion":
      guard DebugUIFixtures.enabled else { return }
      model.settingsModel.set(.videoSmoothMotion, .bool(parts.dropFirst().first != "0"))
    case "surround":
      guard DebugUIFixtures.enabled, let value = parts.dropFirst().first else { return }
      model.settingsModel.set(.fullscreenSurround, .text(value))
    case "stage-fullscreen": showImmersiveFixture(model: model)
    case "fullscreen":
      // As the menu item: the player when something plays, otherwise the main window.
      if model.hasPlayback { model.togglePlayerFullScreen() }
      else { (NSApp.delegate as? AppDelegate)?.window?.toggleFullScreen(nil) }
    case "detach": model.togglePlaybackWindow()
    case "danmaku-sample":
      let start = model.player.time
      model.player.commentsEnabled = true
      model.player.replaceDanmaku(comments: (0..<600).map { index in
        let mode = index % 10 == 0 ? 5 : index % 10 == 5 ? 4 : 1
        return DanmakuComment(time: start + Double(index) * 0.12, mode: mode,
          color: [0xffffff, 0xfee440, 0x7bdff2][index % 3], text: "全屏转场弹幕样本 \(index) · 字号应保持一致")
      })
    // Live rooms.
    case "cdn-stall": model.cdn.debugSimulateStall()
    case "proxy-media": if let mode = parts.dropFirst().first.flatMap(MediaRoute.init(rawValue:)) { model.setProxyMediaRoute(mode) }
    case "live-quality": if let qn = parts.dropFirst().first.flatMap(Int.init) { model.livePlayback?.changeQuality(qn) }
    case "live-refresh": model.livePlayback?.refresh()
    // Simulates a dropped stream: mpv stops, the watchdog must notice and reconnect.
    case "live-break": model.player.command(["stop"])
    // Simulates an upstream failure: the stream errors out like a dead CDN edge.
    case "live-fail": model.player.command(["loadfile", "http://127.0.0.1:9/dead.flv"])
    default: break
    }
  }

  private static func snapshot(model: AppModel, elapsed: Double) -> [String: Any] {
    let player = model.player
    var sample: [String: Any] = [
      "t": (elapsed * 10).rounded() / 10,
      "time": player.time.isFinite ? player.time : -1,
      "duration": player.duration.isFinite ? player.duration : -1,
      "paused": player.paused,
      "hwdec": player.hardware,
      "status": player.status,
      "error": player.error ?? model.error ?? "",
      "qn": model.livePlayback?.stream?.currentQuality ?? (model.pgcPlayback?.selectedStream ?? model.selectedStream)?.quality ?? 0,
      "codec": model.livePlayback?.stream?.label ?? (model.pgcPlayback?.selectedStream ?? model.selectedStream)?.codec ?? "",
      "proxy": ["status": model.cdn.proxyStatus, "active": model.cdn.proxyActive, "mode": model.cdn.mediaRoute.rawValue,
        "pool": model.cdn.proxiedPoolHosts, "results": model.cdn.results.filter { MediaRelay.isProxyKey($0.host) }
          .map { "\($0.host):\($0.ok ? String(format: "%.1f", $0.mbps) : ($0.error ?? "fail"))" }] as [String: Any],
      "live": model.livePlayback.map { live -> [String: Any] in
        ["status": live.room?.status.title ?? "", "ended": live.ended, "reconnecting": live.reconnecting ?? "",
         "reconnects": live.reconnects, "chat": live.chat.lines.count, "chatConnected": live.chat.connected, "chatEvents": live.chatEvents, "chatBuvid": live.chatHasBuvid,
         "watched": live.watched ?? -1, "online": live.online ?? -1, "lines": live.stream?.urls.count ?? 0, "error": live.error ?? "",
         "available": live.playback?.available.map(\.qn) ?? []]
      } ?? [:],
      // Login state only; never the account name or id.
      "signedIn": model.account != "登录",
      "available": (model.pgcPlayback?.manifest ?? model.manifest)?.video.map { "\($0.quality):\($0.codec.prefix(4))" } ?? [],
      "cacheSeconds": player.metrics["demuxer-cache-duration"] ?? -1,
      "drops": player.metrics["frame-drop-count"] ?? -1,
      "decoderDrops": player.metrics["decoder-frame-drop-count"] ?? -1,
      "fps": player.metrics["estimated-vf-fps"] ?? -1,
      "mistimed": player.metrics["mistimed-frame-count"] ?? -1,
      "displayUpdates": player.displayUpdates,
      "avsync": player.metrics["avsync"] ?? NSNull(),
      "display": player.surface?.displayEvidence ?? "",
      "render": player.surface?.renderEvidence ?? "",
      "screen": { () -> [String: Any] in
        guard let window = player.surface?.window, let screen = window.screen else { return [:] }
        return ["name": screen.localizedName, "maximumFPS": screen.maximumFramesPerSecond,
          "scale": window.backingScaleFactor, "windowFrame": NSStringFromRect(window.frame),
          "immersive": model.immersiveMainPlayback, "screenFrame": NSStringFromRect(screen.frame),
          "surfaceSize": NSStringFromSize(player.surface?.bounds.size ?? .zero)]
      }(),
      "displayFps": player.metrics["display-fps"] ?? -1,
      "displayFpsOverride": player.metrics["display-fps-override"] ?? -1,
      "estimatedDisplayFps": player.metrics["estimated-display-fps"] ?? -1,
      "smoothMotion": player.videoSmoothMotion,
      "surround": model.appSettings.text(.fullscreenSurround),
      "preferences": PerformanceEnvironment.persistentDefaults == nil ? "memory" : "app-domain",
      "vsyncJitter": player.metrics["vsync-jitter"] ?? -1,
      "videoMbps": (player.metrics["video-bitrate"] ?? 0) / 1_000_000,
      "media": player.mediaEvidence,
      "cdnActive": model.cdn.activeHost ?? "",
      "cdnPool": model.cdn.poolHosts,
      "cdnResults": model.cdn.results.prefix(10).map { "\($0.host):\($0.ok ? String(format: "%.1f", $0.mbps) : ($0.error ?? "fail")):\($0.stage.rawValue)" },
      "relayMbps": (model.cdn.snapshot.combinedMbps * 10).rounded() / 10,
      "relayHosts": model.cdn.snapshot.hosts.filter { $0.totalBytes > 0 }.map { "\($0.host):\(String(format: "%.1f", $0.recentMbps)):\($0.totalBytes / 1024)KB:f\($0.failures)" },
      "relayHedges": model.cdn.snapshot.hedgedRequests,
      "dmMotion": DanmakuMotionProbe.drain(),
      "dmRender": DanmakuView.diagnosticEvidence.filter { $0.key.hasPrefix("frame") },
      "dmPeakUs": DanmakuView.drainFramePeak(),
      "dmClock": { let d = player.danmakuClock.drainDiagnostics(); return ["samples": d.samples, "resets": d.resets, "maxErrorMs": Int(d.maxError * 1000)] }(),
      "relayRetries": model.cdn.snapshot.retries,
      "cdnEvents": model.cdn.events.suffix(8).map(\.text),
      "stalls": model.cdn.stalls,
      "buffering": player.buffering,
      "bufferAhead": player.bufferedAhead,
    ]
    if let video = model.selected { sample["video"] = video.bvid }
    return sample
  }
}
#endif
