/// Control Center extrapolates from the last position and rate it received.
public struct NowPlayingProgress: Sendable {
  private let time: Double
  private let duration: Double
  private let paused: Bool
  private let speed: Double
  private let uptime: Double

  public init(time: Double, duration: Double, paused: Bool, speed: Double, uptime: Double) {
    self.time = time; self.duration = duration; self.paused = paused; self.speed = speed; self.uptime = uptime
  }

  public func needsUpdate(since last: Self?, live: Bool, refreshRequested: Bool = false) -> Bool {
    guard let last, !refreshRequested, paused == last.paused, speed == last.speed else { return true }
    guard !live else { return false }
    if duration != last.duration { return true }
    let elapsed = uptime - last.uptime
    let expected = last.time + elapsed * (last.paused ? 0 : last.speed)
    return elapsed >= 30 || abs(time - expected) > 1
  }
}
