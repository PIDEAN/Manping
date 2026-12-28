import ManpingCore
import XCTest

@testable import ManpingApp

final class RelayReadRecoveryTests: XCTestCase {
  private let chunk = 1 << 20

  private func stalled(_ chunks: Int, at time: Double? = nil) -> RelayReadRecovery.Sample {
    .init(
      generation: 1, position: 11.1, mediaClock: 11.168, bufferedAhead: 0,
      video: .init(bytes: chunks * chunk, lastSend: time ?? Double(chunks)), audio: nil,
      buffering: true, paused: false, ended: false, failed: false, automaticRelay: true,
      identity: .init(media: 1, intent: 1))
  }

  private func played() -> RelayReadRecovery {
    var policy = RelayReadRecovery()
    var playing = stalled(11)
    playing.buffering = false
    XCTAssertFalse(
      policy.sample(playing, now: 18, progressing: true, retriedExisting: false, chunkSize: chunk))
    return policy
  }

  private func armed() -> RelayReadRecovery {
    var policy = played()
    XCTAssertFalse(
      policy.sample(
        stalled(11), now: 24, progressing: false, retriedExisting: true, chunkSize: chunk))
    return policy
  }

  @MainActor func testControllerRejectsDirectManualDisabledAndDetachedSessions() async throws {
    for relay in [true, false] {
      let defaults = MemoryPreferences(values: [
        MacSettingKey.cdnMultiSource.rawValue: relay, MacSettingKey.cdnAuto.rawValue: false,
      ])
      let controller = CDNController(defaults: defaults, pathMonitor: nil)
      defer { controller.detach() }
      let stream = MediaStream(
        quality: 80, codec: "avc", url: URL(string: "http://127.0.0.1:1/video.mp4")!,
        bandwidth: 8_000_000, label: "fixture")
      let prepared = await controller.prepare(
        video: stream, audio: nil, avoidP2P: false, allowProbe: false)
      let ticket = try XCTUnwrap(prepared?.ticket)
      let player = PlayerModel()
      controller.attach(
        player: player, ticket: ticket, reload: { _, _ in XCTFail("Unexpected reload") },
        downgrade: { false })
      XCTAssertEqual(controller.allowsRelayReadRecovery, relay)
      if relay {
        controller.select(host: stream.url.host)
        XCTAssertFalse(controller.allowsRelayReadRecovery)
        controller.select(host: nil)
        XCTAssertTrue(controller.allowsRelayReadRecovery)
        var settings = MacSettings.load(from: defaults)
        settings.set(.cdnStallRecovery, .bool(false), capabilities: [.cdnStallRecovery])
        controller.apply(settings)
        XCTAssertFalse(controller.allowsRelayReadRecovery)
      }
      controller.detach()
      XCTAssertFalse(controller.allowsRelayReadRecovery)
    }
  }

  #if DEBUG
    private struct NoNetwork: CDNRangeFetching {
      func fetch(_ url: URL, range: ClosedRange<Int>, timeout: TimeInterval) async
        -> CDNFetchOutcome
      {
        CDNFetchOutcome(
          status: 503, data: Data(), ttfbMs: 1, durationMs: 1, totalLength: nil,
          contentType: nil, error: nil)
      }
    }

    @MainActor func testPendingRefreshSurvivesIntentAndNetworkChangesButNeverReplacesNewMedia()
      async throws
    {
      enum Change: CaseIterable {
        case pause, resume, audioOnly, browsing, network, proxy, replaced, seek, detached, cancelled
      }
      let initialAudioOnly = PlayerModel.sessionAudioOnly
      defer { PlayerModel.sessionAudioOnly = initialAudioOnly }
      for change in Change.allCases {
        PlayerModel.sessionAudioOnly = false
        let prefs = MemoryPreferences(values: [
          MacSettingKey.cdnMultiSource.rawValue: true, MacSettingKey.cdnAuto.rawValue: false,
        ])
        let controller = CDNController(defaults: prefs, fetcher: NoNetwork(), pathMonitor: nil)
        controller.networkChanged("first", satisfied: true)
        let player = PlayerModel()
        defer {
          controller.detach()
          player.shutdown()
        }
        func stream(_ version: String) -> MediaStream {
          MediaStream(
            quality: 80, codec: "avc",
            url: URL(string: "http://127.0.0.1:1/video.mp4?version=\(version)")!,
            bandwidth: 8_000_000, label: "fixture")
        }
        let prepared = await controller.prepare(
          video: stream("before"), audio: nil, avoidP2P: false, allowProbe: false)
        let first = try XCTUnwrap(prepared)
        var resume: CheckedContinuation<Void, Never>?
        var reloads: [URL] = []
        var pauseAtReload: Bool?
        controller.attach(
          player: player, ticket: first.ticket,
          reload: { url, _ in
            reloads.append(url)
            pauseAtReload = player.paused
          }, downgrade: { false },
          refresh: {
            // A late transport reply can arrive even after the request was cancelled.
            await withCheckedContinuation { resume = $0 }
            if change == .cancelled { throw CancellationError() }
            return (stream("after"), nil)
          })
        XCTAssertTrue(controller.allowsRelayReadRecovery)
        let task = try XCTUnwrap(controller.debugBeginAddressRefresh())
        let deadline = Date().addingTimeInterval(1)
        while resume == nil && Date() < deadline { await Task.yield() }
        let reply = try XCTUnwrap(resume)
        switch change {
        case .pause: player.set("pause", "yes")
        case .resume:
          player.set("pause", "yes")
          player.set("pause", "no")
        case .audioOnly: player.setAudioOnly(true)
        case .browsing:
          player.suspendForBrowsing()
          player.finishBrowsing(resume: true)
        case .network: controller.networkChanged("second", satisfied: true)
        case .proxy: controller.configureProxy(nil, media: .onStall)
        case .replaced: player.advanceMediaGeneration()
        case .seek: player.seek(3)
        case .detached: controller.detach()
        case .cancelled: break
        }
        reply.resume()
        await task.value
        let accepted = ![Change.replaced, .seek, .detached, .cancelled].contains(change)
        XCTAssertEqual(reloads.count, accepted ? 1 : 0, "\(change)")
        if let url = reloads.first { XCTAssertNotEqual(url, first.video) }
        if change == .pause { XCTAssertEqual(pauseAtReload, true) }
        if change == .resume { XCTAssertEqual(pauseAtReload, false) }
        XCTAssertEqual(controller.refreshAttempts, 1)
        XCTAssertEqual(controller.relayPreservedRefreshes, 0)
        XCTAssertNil(controller.debugBeginAddressRefresh())
      }
    }
  #endif

  private func refreshing(
    times: [Double] = [19, 20, 22, 24], chunks: [Int] = [11, 13, 15, 15],
    started: Bool = true, audio: [MediaRelay.Delivery]? = nil
  ) -> (RelayReadRecovery, RelayReadRecovery.Sample) {
    var policy = started ? played() : RelayReadRecovery()
    var sample = stalled(0)
    for (index, now) in times.enumerated() {
      let lastSend = index > 0 && chunks[index] == chunks[index - 1] ? sample.video?.lastSend : now
      sample = stalled(chunks[index], at: lastSend)
      sample.audio = audio?[index]
      XCTAssertFalse(
        policy.sample(
          sample, now: now, progressing: false, retriedExisting: false, chunkSize: chunk))
    }
    policy.beginRefresh()
    return (policy, sample)
  }

  func testPreservedRefreshStartsANewReadWindowWithoutRenewingDeadline() {
    var watchdog = PlaybackRecovery(now: 0)
    XCTAssertEqual(watchdog.sample(now: 18, progressing: true, paused: false), .none)
    XCTAssertEqual(watchdog.sample(now: 24, progressing: false, paused: false), .retry)
    var (policy, sample) = refreshing()
    sample.video = .init(bytes: 17 * chunk, lastSend: 24.2)
    XCTAssertTrue(policy.preserveAfterRefresh(sample, now: 24.25, chunkSize: chunk))
    XCTAssertFalse(policy.reloaded)
    XCTAssertFalse(policy.preserveAfterRefresh(sample, now: 24.3, chunkSize: chunk))
    for second in 25...57 {
      let now = Double(second)
      XCTAssertEqual(watchdog.sample(now: now, progressing: false, paused: false), .none)
      let reload = policy.sample(
        stalled(second - 7, at: now), now: now, progressing: false,
        retriedExisting: false, chunkSize: chunk)
      XCTAssertEqual(reload, second == 27)
      XCTAssertEqual(watchdog.remainingSeconds, 58 - now)
    }
    XCTAssertEqual(watchdog.sample(now: 58, progressing: false, paused: false), .fail)
    XCTAssertEqual(watchdog.terminalAt, 58)
  }

  func testProgressDisarmsPreservedRefreshAndSubsequentStallsShareOneRead() {
    var (policy, sample) = refreshing()
    XCTAssertTrue(policy.preserveAfterRefresh(sample, now: 24, chunkSize: chunk))
    for second in 25...48 {
      let now = Double(second)
      let playing = [25, 35, 40].contains(second)
      sample = stalled(second)
      sample.buffering = !playing
      let reload = policy.sample(
        sample, now: now, progressing: playing,
        retriedExisting: second == 31 || second == 46, chunkSize: chunk)
      XCTAssertEqual(reload, second == 34)
    }
  }

  func testRefreshNeedsPlaybackAndRecentSustainedSendsBeforeTheRequest() {
    for (times, chunks, started) in [
      ([19.0, 20, 22, 24], [0, 0, 0, 0], true),
      ([19.0, 20, 22, 24], [11, 13, 15, 15], false),
      ([19.0, 20, 22, 24], [11, 11, 18, 18], true),
      ([19.0, 20, 22, 24], [11, 12, 13, 13], true),
      ([19.0, 22, 23.49, 24], [11, 14, 18, 18], true),
      ([19.0, 20, 22.51, 24], [11, 14, 18, 18], true),
      ([19.0, 19.5, 21, 24], [11, 14, 18, 18], true),
    ] {
      var (policy, sample) = refreshing(times: times, chunks: chunks, started: started)
      sample.video = .init(bytes: 25 * chunk, lastSend: 24.1)
      XCTAssertFalse(policy.preserveAfterRefresh(sample, now: 24.1, chunkSize: chunk))
    }
    var (late, sample) = refreshing()
    XCTAssertFalse(late.preserveAfterRefresh(sample, now: 24.501, chunkSize: chunk))
    var (exact, boundary) = refreshing(times: [19, 20, 21.5, 24], chunks: [11, 12, 14, 14])
    XCTAssertTrue(exact.preserveAfterRefresh(boundary, now: 24, chunkSize: chunk))
  }

  func testRefreshRechecksBothTracksAndCannotBorrowGrowth() {
    let cached = MediaRelay.Delivery(bytes: 512, lastSend: 9, fullyCached: true)
    let partial = MediaRelay.Delivery(bytes: 512, lastSend: 9)
    let moving = [19, 20, 22, 24].map {
      MediaRelay.Delivery(bytes: $0 * chunk, lastSend: Double($0))
    }
    for (audio, allowed) in [
      (Array(repeating: cached, count: 4), true), (moving, true),
      (Array(repeating: partial, count: 4), false),
      (
        Array(repeating: MediaRelay.Delivery(bytes: 0, lastSend: 0, fullyCached: true), count: 4),
        false
      ),
    ] {
      var (policy, sample) = refreshing(audio: audio)
      XCTAssertEqual(policy.preserveAfterRefresh(sample, now: 24.2, chunkSize: chunk), allowed)
    }
    var (stuck, sample) = refreshing(chunks: [11, 11, 11, 11], audio: moving)
    XCTAssertFalse(stuck.preserveAfterRefresh(sample, now: 24, chunkSize: chunk))
    var (evicted, latest) = refreshing(audio: Array(repeating: cached, count: 4))
    latest.audio = partial
    XCTAssertFalse(evicted.preserveAfterRefresh(latest, now: 24, chunkSize: chunk))
    var (preserved, fresh) = refreshing(audio: Array(repeating: cached, count: 4))
    XCTAssertTrue(preserved.preserveAfterRefresh(fresh, now: 24, chunkSize: chunk))
    for second in 25...30 {
      fresh.video = .init(bytes: second * chunk, lastSend: Double(second))
      fresh.audio = partial
      XCTAssertFalse(
        preserved.sample(
          fresh, now: Double(second), progressing: false,
          retriedExisting: false, chunkSize: chunk))
    }
  }

  func testRefreshCannotReuseInterruptedOrSupersededEvidence() {
    let interruptions: [(inout RelayReadRecovery.Sample) -> Void] = [
      { $0.paused = true }, { $0.ended = true }, { $0.failed = true },
      { $0.automaticRelay = false },
      { $0.bufferWaitRevision += 1 }, { $0.bufferedAhead = nil }, { $0.bufferedAhead = 0.1 },
      { $0.buffering = false },
      { $0.video = nil }, { $0.audio = .init(bytes: 1, lastSend: 20) },
      { $0.position += 0.01 }, { $0.mediaClock += 0.001 }, { $0.generation += 1 },
      { $0.identity = .init(media: 2, intent: 1) }, { $0.identity = .init(media: 1, intent: 3) },
    ]
    for interrupt in interruptions {
      var (policy, original) = refreshing()
      var sample = original
      interrupt(&sample)
      XCTAssertFalse(policy.preserveAfterRefresh(sample, now: 24.1, chunkSize: chunk))
      XCTAssertFalse(
        policy.sample(
          sample, now: 24.2, progressing: false,
          retriedExisting: false, chunkSize: chunk))
      XCTAssertFalse(policy.preserveAfterRefresh(original, now: 24.3, chunkSize: chunk))
    }
    var (progress, recovered) = refreshing()
    XCTAssertFalse(
      progress.sample(
        recovered, now: 24.1, progressing: true, retriedExisting: false, chunkSize: chunk))
    XCTAssertFalse(progress.preserveAfterRefresh(recovered, now: 24.2, chunkSize: chunk))
    var (cancelled, obsolete) = refreshing()
    cancelled.cancelWatch()
    XCTAssertFalse(cancelled.preserveAfterRefresh(obsolete, now: 24.2, chunkSize: chunk))
    var (replaced, old) = refreshing()
    replaced.invalidate()
    XCTAssertFalse(replaced.preserveAfterRefresh(old, now: 24.2, chunkSize: chunk))
  }

  @MainActor func testRefreshRequiresExactMetadataAndOrderedSignedURLs() {
    func stream(
      _ signature: String = "a%2Fb", _ backups: [String] = ["one", "two"],
      bandwidth: Int = 100
    ) -> MediaStream {
      MediaStream(
        quality: 80, codec: "avc", url: URL(string: "https://example.invalid/v?sig=\(signature)")!,
        bandwidth: bandwidth, label: "test",
        backupURLs: backups.map { URL(string: "https://example.invalid/b?sig=\($0)")! })
    }
    XCTAssertTrue(CDNController.unchanged(stream(), stream()))
    XCTAssertTrue(CDNController.unchanged(nil, nil))
    XCTAssertFalse(CDNController.unchanged(stream(), nil))
    XCTAssertFalse(CDNController.unchanged(nil, stream()))
    XCTAssertFalse(CDNController.unchanged(stream(), stream("a%2fb")))
    XCTAssertFalse(CDNController.unchanged(stream(), stream("a%2Fb", ["two", "one"])))
    XCTAssertFalse(CDNController.unchanged(stream(), stream("a%2Fb", ["one", "two", "three"])))
    XCTAssertFalse(CDNController.unchanged(stream(), stream(bandwidth: 101)))
  }

  @MainActor func testUnknownBufferAndNewPlaybackIntentAreDistinct() {
    let player = PlayerModel()
    XCTAssertNil(player.knownBufferedAhead)
    XCTAssertEqual(player.bufferedAhead, 0)
    for ahead: Double? in [nil, .infinity, .nan, -1, 0.1] {
      player.applyBufferSample(waiting: true, ahead: 0)
      XCTAssertEqual(player.knownBufferedAhead, 0)
      let revision = player.bufferWaitRevision
      player.applyBufferSample(waiting: true, ahead: ahead)
      if ahead != 0.1 { XCTAssertNil(player.knownBufferedAhead) }
      player.applyBufferSample(waiting: true, ahead: 0)
      XCTAssertEqual(player.bufferWaitRevision, revision + 1)
    }
    let revision = player.bufferWaitRevision
    player.applyBufferSample(waiting: false, ahead: 0)
    player.applyBufferSample(waiting: true, ahead: 0)
    XCTAssertEqual(player.bufferWaitRevision, revision + 1)
    let initial = player.recoveryIdentity
    player.suspendForBrowsing()
    player.finishBrowsing(resume: true)
    XCTAssertNotEqual(player.recoveryIdentity, initial)
    let resumed = player.recoveryIdentity
    player.advanceMediaGeneration()
    XCTAssertNotEqual(player.recoveryIdentity, resumed)
    player.shutdown()
    XCTAssertNil(player.recoveryIdentity)
  }

  func testNetworkAudioUsesThePrimaryLoopbackWhitelist() {
    let primary = "http://127.0.0.1:8089/primary/media.mp4"
    XCTAssertNotNil(PerformanceOptions.networkURL(primary))
    for rejected in [
      primary + "?sig=1", primary + "#fragment", "http://[::1]:8089/backup/media.mp4",
      "http://127.0.0.1:80/primary/media.mp4", "http://example.invalid:8089/primary/media.mp4",
    ] {
      XCTAssertNil(PerformanceOptions.networkURL(rejected))
    }
  }

  func testLatencyStallReopensOnceWithoutExtendingTheMidstreamDeadline() {
    var watchdog = PlaybackRecovery(now: 0)
    var policy = played()
    XCTAssertEqual(watchdog.sample(now: 18, progressing: true, paused: false), .none)
    var reloads: [Double] = []
    for second in 19...57 {
      let now = Double(second)
      let action = watchdog.sample(now: now, progressing: false, paused: false)
      XCTAssertEqual(action, second == 24 ? .retry : .none)
      let sample = stalled(11 + max(0, second - 31), at: now)
      if policy.sample(
        sample, now: now, progressing: false, retriedExisting: action == .retry, chunkSize: chunk)
      {
        XCTAssertEqual(second, 34)
        reloads.append(sample.position)
      }
      XCTAssertEqual(watchdog.remainingSeconds, 58 - now)
    }
    XCTAssertEqual(reloads, [11.1])
    XCTAssertEqual(watchdog.sample(now: 58, progressing: false, paused: false), .fail)
    XCTAssertEqual(watchdog.terminalAt, 58)
    XCTAssertFalse(
      policy.sample(
        stalled(50), now: 59, progressing: false, retriedExisting: true, chunkSize: chunk))
  }

  func testReloadNeedsFreshFramesAndTimeBeyondTheRequestedPosition() {
    var policy = armed()
    XCTAssertFalse(
      policy.sample(
        stalled(13, at: 25), now: 25, progressing: false, retriedExisting: false, chunkSize: chunk))
    XCTAssertTrue(
      policy.sample(
        stalled(15, at: 27), now: 27, progressing: false, retriedExisting: false, chunkSize: chunk))
    var progress = PlaybackProgress(
      position: 11.1, presentedFrames: 300, presentationExpected: true)
    func advancing(_ position: Double, frames: Int, buffering: Bool = false) -> Bool {
      policy.isProgressing(
        &progress, position: position, presentedFrames: frames, presentationExpected: true,
        requiresFrames: true, buffering: buffering)
    }
    XCTAssertFalse(advancing(0, frames: 300))
    XCTAssertFalse(advancing(11.1, frames: 300))
    XCTAssertFalse(advancing(11.2, frames: 300))
    XCTAssertFalse(advancing(11.3, frames: 301, buffering: true))
    XCTAssertFalse(advancing(11.4, frames: 301))
    XCTAssertTrue(advancing(11.5, frames: 302))
    for second in 35...42 {
      XCTAssertFalse(
        policy.sample(
          stalled(second), now: Double(second), progressing: false, retriedExisting: second == 35,
          chunkSize: chunk))
    }
  }

  func testNoStartupRetryOrSingleBurstCanReopenTheReader() {
    var startup = RelayReadRecovery()
    var withoutRetry = played()
    var burst = armed()
    for second in 25...40 {
      let now = Double(second)
      XCTAssertFalse(
        startup.sample(
          stalled(second), now: now, progressing: false, retriedExisting: second == 25,
          chunkSize: chunk))
      XCTAssertFalse(
        withoutRetry.sample(
          stalled(second), now: now, progressing: false, retriedExisting: false, chunkSize: chunk))
      XCTAssertFalse(
        burst.sample(
          stalled(20), now: now, progressing: false, retriedExisting: false, chunkSize: chunk))
    }
    let bursts: [(Double, Int)] = [(41, 25), (41, 30), (41.5, 31), (45, 36), (46, 36)]
    for (time, chunks) in bursts {
      XCTAssertFalse(
        burst.sample(
          stalled(chunks, at: time), now: time, progressing: false, retriedExisting: false,
          chunkSize: chunk))
    }
  }

  func testInterruptedEvidenceCannotBeReused() {
    let interruptions: [(inout RelayReadRecovery.Sample) -> Void] = [
      { $0.paused = true }, { $0.ended = true }, { $0.failed = true },
      { $0.automaticRelay = false }, { $0.video = nil },
      { $0.video = .init(bytes: 0, lastSend: 0) },
      { $0.bufferedAhead = 0.01 }, { $0.buffering = false }, { $0.position += 0.01 },
      { $0.position -= 1 }, { $0.mediaClock += 0.1 }, { $0.generation += 1 },
    ]
    for interrupt in interruptions {
      var policy = armed()
      for second in 25...33 {
        var sample = stalled(second)
        if second == 26 { interrupt(&sample) }
        XCTAssertFalse(
          policy.sample(
            sample, now: Double(second), progressing: false, retriedExisting: false,
            chunkSize: chunk))
      }
    }
  }

  func testSeekCloseRefreshAndRealProgressDiscardTheObservation() {
    enum Event: CaseIterable { case seek, close, refresh, cancelledRefresh, recovered }
    for event in Event.allCases {
      var policy = armed()
      XCTAssertFalse(
        policy.sample(
          stalled(15, at: 25), now: 25, progressing: false, retriedExisting: false, chunkSize: chunk
        ))
      switch event {
      case .seek, .close: policy.invalidate()
      case .refresh:
        policy.beginRefresh()
        policy.didRefresh()
      case .cancelledRefresh: policy.beginRefresh()
      case .recovered:
        XCTAssertFalse(
          policy.sample(
            stalled(16, at: 26), now: 26, progressing: true, retriedExisting: false,
            chunkSize: chunk))
      }
      for second in 27...34 {
        var sample = stalled(second)
        let late = event == .cancelledRefresh
        if late && second == 27 { sample.buffering = false }
        XCTAssertFalse(
          policy.sample(
            sample, now: Double(second), progressing: late && second == 27,
            retriedExisting: late && second == 28, chunkSize: chunk))
      }
    }
  }
}
