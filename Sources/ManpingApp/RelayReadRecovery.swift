import ManpingCore

/// One extra local read per playback attempt. The existing watchdog owns all deadlines.
struct RelayReadRecovery {
  struct Sample {
    var generation: Int
    var position: Double
    var mediaClock: Double
    var bufferedAhead: Double?
    var video: MediaRelay.Delivery?
    var audio: MediaRelay.Delivery?
    var buffering: Bool
    var paused: Bool
    var ended: Bool
    var failed: Bool
    var automaticRelay: Bool
    var identity: PlayerModel.RecoveryIdentity
    var bufferWaitRevision = 0

    var eligible: Bool {
      automaticRelay && !paused && !ended && !failed && position.isFinite && mediaClock.isFinite
    }

    var stalled: Bool {
      eligible && buffering && bufferedAhead == 0 && position > 0 && video != nil
    }
  }

  /// Count growth observed on distinct ticks, timed by successful body sends. Never combine
  /// isolated bursts or let prefetched bytes on one track stand in for the other.
  private struct Growth {
    var baseline: Int
    var first: Double?
    var last: Double?

    mutating func observe(_ delivery: MediaRelay.Delivery, after previous: Int) {
      guard delivery.bytes > previous else { return }
      if let last, delivery.lastSend - last > 2.5 {
        first = nil
        baseline = previous
      }
      if first == nil { first = delivery.lastSend }
      last = delivery.lastSend
    }

    func sustained(bytes: Int, now: Double, chunkSize: Int) -> Bool {
      guard let first, let last else { return false }
      return last - first >= 1.5 && now >= last && now - last <= 2.5
        && bytes - baseline >= 3 * chunkSize
    }
  }

  private struct Watch {
    let armed: Bool
    var previous: Sample
    var lastSample: Double
    var video: Growth
    var audio: Growth

    init(_ sample: Sample, now: Double, armed: Bool) {
      self.armed = armed
      previous = sample
      lastSample = now
      video = Growth(baseline: sample.video?.bytes ?? 0)
      audio = Growth(baseline: sample.audio?.bytes ?? 0)
    }

    func matches(_ sample: Sample) -> Bool {
      sample.stalled && previous.generation == sample.generation
        && previous.identity == sample.identity
        && previous.bufferWaitRevision == sample.bufferWaitRevision
        && previous.position == sample.position && previous.mediaClock == sample.mediaClock
        && (sample.video?.bytes ?? 0) >= (previous.video?.bytes ?? 0)
        && (sample.audio == nil) == (previous.audio == nil)
        && (sample.audio?.bytes ?? 0) >= (previous.audio?.bytes ?? 0)
    }

    func sustained(through sample: Sample, now: Double, chunkSize: Int) -> Bool {
      guard video.sustained(bytes: previous.video?.bytes ?? 0, now: now, chunkSize: chunkSize)
      else { return false }
      guard let track = previous.audio else { return true }
      return (track.bytes > 0 && track.fullyCached && sample.audio?.fullyCached == true)
        || audio.sustained(bytes: track.bytes, now: now, chunkSize: chunkSize)
    }
  }

  private var watch: Watch?
  private var played: PlayerModel.RecoveryIdentity?
  private var awaitingRefresh = false
  private(set) var reloaded = false
  private var resumePosition: Double?

  /// A seek or replacement needs fresh playback evidence, even with a preserved watchdog.
  mutating func invalidate() {
    watch = nil
    played = nil
    resumePosition = nil
  }

  mutating func cancelWatch() { watch = nil }

  /// A rejected or cancelled identity check can never arm a retry of the old URLs.
  mutating func beginRefresh() {
    if watch?.armed == true { watch = nil }
    played = nil
    awaitingRefresh = true
  }

  mutating func didRefresh() {
    invalidate()
    awaitingRefresh = false
  }

  /// Called only after a successful identity-checked refresh of the exact same streams.
  /// A late reply cannot use new bytes to revive evidence that was stale when it arrived.
  mutating func preserveAfterRefresh(_ sample: Sample, now: Double, chunkSize: Int) -> Bool {
    guard awaitingRefresh, !reloaded, let watch, watch.matches(sample), now >= watch.lastSample,
      watch.sustained(through: sample, now: now, chunkSize: chunkSize)
    else { return false }
    awaitingRefresh = false
    played = sample.identity
    self.watch = Watch(sample, now: now, armed: true)
    return true
  }

  /// A transient zero followed by the requested start position is not playback progress.
  mutating func isProgressing(
    _ progress: inout PlaybackProgress, position: Double, presentedFrames: Int,
    presentationExpected: Bool, requiresFrames: Bool, buffering: Bool
  ) -> Bool {
    let advancing = progress.sample(
      position: position, presentedFrames: presentedFrames,
      presentationExpected: presentationExpected, requiresFrames: requiresFrames)
    guard let resumePosition else { return advancing }
    guard advancing, !buffering, position > resumePosition + 0.02 else {
      // Discard frames presented while reopening or returning to the requested start.
      progress = PlaybackProgress(
        position: position, presentedFrames: presentedFrames,
        presentationExpected: presentationExpected)
      return false
    }
    self.resumePosition = nil
    return true
  }

  mutating func sample(
    _ sample: Sample, now: Double, progressing: Bool, retriedExisting: Bool,
    chunkSize: Int
  ) -> Bool {
    guard !reloaded, sample.eligible else {
      watch = nil
      return false
    }
    if awaitingRefresh {
      if progressing || watch?.matches(sample) != true
        || watch?.sustained(through: sample, now: now, chunkSize: chunkSize) != true
      {
        watch = nil
      }
      return false
    }
    if progressing && !sample.buffering { played = sample.identity }
    guard played == sample.identity, !progressing, sample.stalled, let video = sample.video else {
      watch = nil
      return false
    }

    // Before the watchdog retry, observe only. A synchronous retry or a preserved refresh
    // starts a separate observation from the current counters, with the same one-read limit.
    guard !retriedExisting, var current = watch, current.matches(sample) else {
      watch = Watch(sample, now: now, armed: retriedExisting)
      return false
    }
    guard now > current.lastSample else { return false }
    let priorBytes = current.previous.video?.bytes ?? 0
    current.video.observe(video, after: priorBytes)
    if let audio = sample.audio {
      current.audio.observe(audio, after: current.previous.audio?.bytes ?? 0)
    }
    current.previous = sample
    current.lastSample = now
    watch = current
    guard current.armed, video.bytes > priorBytes,
      current.sustained(through: sample, now: now, chunkSize: chunkSize)
    else { return false }
    watch = nil
    reloaded = true
    resumePosition = sample.position
    return true
  }
}
