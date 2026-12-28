import ManpingCore
import SwiftUI

struct BrowseFeedState {
  var items: [Video] = []
  var nextCursor: String?
  var isLoading = false
  var hasMore = true
  var error: String?
  var consecutiveEmptyPages = 0
  private var seenCursors = Set<String>()

  mutating func append(_ page: BrowseVideoPage, known: inout Set<String>) {
    let additions = page.items.filter { known.insert($0.id).inserted }
    items.append(contentsOf: additions)
    consecutiveEmptyPages = additions.isEmpty ? consecutiveEmptyPages + 1 : 0
    let next = page.nextCursor?.trimmingCharacters(in: .whitespacesAndNewlines)
    if let next, !next.isEmpty, seenCursors.insert(next).inserted {
      nextCursor = next
      if consecutiveEmptyPages >= 3 {
        error = "连续分页没有返回新视频，可重试继续加载。"
        consecutiveEmptyPages = 0
      }
    } else {
      nextCursor = nil
      hasMore = false
    }
  }
}

/// Keeps each section's cursor while rejecting responses from a previous selection.
@MainActor final class BrowseFeedModel: ObservableObject {
  typealias Loader = (String?) async throws -> BrowseVideoPage

  @Published private(set) var state = BrowseFeedState()
  private var states: [String: BrowseFeedState] = [:]
  private var known = Set<String>()
  private var refreshTokens: [String: Int] = [:]
  private var key: String?
  private var loader: Loader?
  private var request: Task<Void, Never>?
  private var identityTask: Task<Void, Never>?
  private var identity: AuthIdentityEvent?
  private var generation = UUID()
  private final class WeakFeed {
    weak var value: BrowseFeedModel?
    init(_ value: BrowseFeedModel) { self.value = value }
  }
  private static var diagnosticFeeds: [WeakFeed] = []
  init(service: BiliService) {
    if PerformanceOptions.requested { Self.diagnosticFeeds.append(WeakFeed(self)) }
    identityTask = Task { [weak self, service] in
      for await event in await service.identityEvents() {
        guard let self, !Task.isCancelled else { return }
        let previous = self.identity; self.identity = event
        if let previous {
          guard previous.epoch != event.epoch || previous.identityRevision != event.identityRevision else { continue }
          self.states.removeAll()
          self.refreshTokens = self.refreshTokens.filter { $0.key == self.key }
          self.reset()
        } else if self.state.isLoading {
          // The stream yields the current identity immediately. Start a pending first page once.
          self.beginPage()
        }
      }
    }
  }
  deinit { identityTask?.cancel(); request?.cancel() }
  static var diagnosticLiveCount: Int {
    diagnosticFeeds.removeAll { $0.value == nil }
    return diagnosticFeeds.count
  }

  func activate(key newKey: String, refreshToken: Int, loader newLoader: @escaping Loader) {
    if key != newKey {
      cancel()
      if let key { states[key] = state }
      key = newKey
      state = states.removeValue(forKey: newKey) ?? BrowseFeedState()
      known = Set(state.items.map(\.id))
    }
    loader = newLoader
    if refreshTokens[newKey] != refreshToken {
      refreshTokens[newKey] = refreshToken
      reset()
    } else if state.items.isEmpty && state.error == nil && state.hasMore {
      loadNext()
    }
  }

  func refresh() {
    reset()
  }

  func cancel() {
    generation = UUID()
    request?.cancel()
    request = nil
    state.isLoading = false
  }
  /// A disappearing view must release its saved request closure as well as its task.
  /// reset() still uses cancel() so refreshing keeps the active loader.
  func deactivate() {
    cancel()
    loader = nil
  }

  func loadNext() {
    guard !state.isLoading, state.hasMore, key != nil, loader != nil else { return }
    state.isLoading = true
    if state.error != nil { state.error = nil }
    if identity != nil { beginPage() }
  }

  private func beginPage() {
    guard let key, let loader else { return }
    let revision = generation
    let cursor = state.nextCursor
    request = Task { @MainActor [weak self] in
      do {
        let page = try await loader(cursor)
        try Task.checkCancellation()
        guard let self, self.generation == revision, self.key == key else { return }
        self.state.append(page, known: &self.known)
      } catch {
        guard let self, self.generation == revision, self.key == key else { return }
        // Navigation and identity changes have already invalidated their revision. A cancellation
        // from the service itself must stop prefetch, not spin on an empty first page.
        self.state.error = error is CancellationError ? "加载已中断，请重试。" : error.localizedDescription
      }
      guard let self, self.generation == revision, self.key == key else { return }
      self.state.isLoading = false
      self.request = nil
      if self.state.items.isEmpty && self.state.hasMore && self.state.error == nil {
        self.loadNext()
      }
    }
  }

  private func reset() {
    cancel()
    state = BrowseFeedState()
    known.removeAll()
    loadNext()
  }
}

@MainActor final class BrowsePartitionDirectory: ObservableObject {
  typealias Loader = () async throws -> [VideoPartition]
  @Published private(set) var partitions: [VideoPartition] = []
  @Published private(set) var isLoading = false
  @Published private(set) var error: String?
  private var loaded = false
  private var refreshToken: Int?
  private var request: Task<Void, Never>?
  private var generation = UUID()

  func activate(refreshToken: Int, service: BiliService) {
    activate(refreshToken: refreshToken) { try await service.videoPartitions() }
  }

  func activate(refreshToken: Int, loader: @escaping Loader) {
    let needsRefresh = self.refreshToken != nil && self.refreshToken != refreshToken
    self.refreshToken = refreshToken
    // One activation handles appearance and refresh, without racing another onChange load.
    if needsRefresh || (!loaded && !isLoading) { load(loader: loader) }
  }

  func load(service: BiliService) {
    load { try await service.videoPartitions() }
  }

  private func load(loader: @escaping Loader) {
    cancel()
    let revision = generation
    // An interrupted refresh must be eligible to restart on a same-token remount.
    loaded = false
    isLoading = true
    error = nil
    request = Task { @MainActor [weak self] in
      do {
        let result = try await loader()
        try Task.checkCancellation()
        guard let self, self.generation == revision else { return }
        self.partitions = result
        self.loaded = true
      } catch is CancellationError {
      } catch {
        guard let self, self.generation == revision else { return }
        self.error = error.localizedDescription
      }
      guard let self, self.generation == revision else { return }
      self.isLoading = false
      self.request = nil
    }
  }

  func cancel() {
    generation = UUID()
    request?.cancel()
    request = nil
    isLoading = false
  }
}
