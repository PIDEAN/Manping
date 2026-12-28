import Foundation

/// Lets at most `limit` download tasks run at once and releases the rest in arrival order.
/// A batch of dozens of episodes would otherwise open dozens of transfers and merges together.
public struct DownloadAdmission: Sendable {
  public static let defaultLimit = 3
  public let limit: Int
  public private(set) var active: Set<String> = []
  public private(set) var waiting: [String] = []

  public init(limit: Int = DownloadAdmission.defaultLimit) { self.limit = max(1, limit) }

  public func contains(_ id: String) -> Bool { active.contains(id) || waiting.contains(id) }

  /// True when `id` may start now; false when it waits for a slot or is already known.
  public mutating func enqueue(_ id: String) -> Bool {
    guard !contains(id) else { return false }
    if active.count < limit { active.insert(id); return true }
    waiting.append(id)
    return false
  }

  /// Forgets a finished or cancelled task. Returns the waiting tasks that take the freed slots,
  /// already counted as active.
  public mutating func remove(_ id: String) -> [String] {
    waiting.removeAll { $0 == id }
    active.remove(id)
    var started: [String] = []
    while active.count < limit, !waiting.isEmpty {
      let next = waiting.removeFirst()
      active.insert(next); started.append(next)
    }
    return started
  }
}

/// Drops progress callbacks that would not move the bar. A transfer reports once per network
/// chunk, and each report that passes costs a hop to the main actor.
public final class DownloadProgressGate: @unchecked Sendable {
  private let lock = NSLock()
  private let step: Double
  private var last = -Double.infinity

  public init(step: Double = 0.005) { self.step = step }

  /// True for the first report, for every advance of at least `step`, and once for completion.
  public func admits(_ progress: Double) -> Bool {
    guard progress.isFinite else { return false }
    return lock.withLock {
      guard progress - last >= step || (progress >= 1 && last < 1) else { return false }
      last = progress
      return true
    }
  }
}
