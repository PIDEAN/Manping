import AppKit
import CryptoKit
import Foundation
import ImageIO
import SwiftUI

/// CGImage is immutable; decoding and all disk work stay off the main actor.
private struct DecodedImage: @unchecked Sendable {
  let image: CGImage
  var cost: Int { image.bytesPerRow * image.height }
}

private struct ImageVariant: Hashable, Sendable {
  let url: URL
  let maxPixelSize: Int?

  init(url: URL, maxPixelSize: Int?) {
    self.url = ImageCache.secured(url)
    self.maxPixelSize = maxPixelSize.map { max(1, $0) }
  }
}

/// The decoded-image memory tier. It is lock-protected rather than actor-isolated so a view can
/// read it synchronously: a cover that is already decoded draws in a cell's first frame instead of
/// a placeholder frame followed by an asynchronous swap and a second render.
private final class DecodedImageMemory: @unchecked Sendable {
  // The dictionary owns each entry. Weak links keep recency updates constant-time without
  // retaining evicted bitmaps or recursively destroying a long chain on clear.
  private final class Entry {
    let key: ImageVariant
    let image: DecodedImage
    weak var older: Entry?
    weak var newer: Entry?

    init(_ key: ImageVariant, _ image: DecodedImage) {
      self.key = key
      self.image = image
    }
  }
  private let lock = NSLock()
  private var entries: [ImageVariant: Entry] = [:]
  private var oldest: Entry?
  private var newest: Entry?
  private var cost = 0
  private let limit: Int
  init(limit: Int) { self.limit = limit }

  func image(for key: ImageVariant) -> DecodedImage? {
    lock.lock(); defer { lock.unlock() }
    guard let entry = entries[key] else { return nil }
    if entry !== newest {
      unlink(entry)
      append(entry)
    }
    return entry.image
  }
  func insert(_ image: DecodedImage, for key: ImageVariant) {
    // A full-resolution preview can still be delivered without evicting the entire cache.
    guard image.cost <= limit else { return }
    lock.lock(); defer { lock.unlock() }
    if let old = entries[key] {
      unlink(old)
      cost -= old.image.cost
    }
    let entry = Entry(key, image)
    entries[key] = entry
    append(entry)
    cost += image.cost
    // One large preview can displace thousands of small avatars. Do not rescan all
    // remaining entries for each eviction while the UI is waiting to read this tier.
    while cost > limit, let victim = oldest {
      unlink(victim)
      cost -= victim.image.cost
      entries[victim.key] = nil
    }
  }
  func removeAll() {
    lock.lock(); defer { lock.unlock() }
    oldest = nil; newest = nil
    entries.removeAll(); cost = 0
  }

  // Both helpers are called only with the lock held.
  private func unlink(_ entry: Entry) {
    let older = entry.older, newer = entry.newer
    if let older { older.newer = newer } else { oldest = newer }
    if let newer { newer.older = older } else { newest = older }
    entry.newer = nil
  }
  private func append(_ entry: Entry) {
    entry.older = newest
    newest?.newer = entry
    newest = entry
    if oldest == nil { oldest = entry }
  }
}

actor ImageDiskCache {
  nonisolated let directory: URL
  private let limit: Int
  private var lastTrim: Date
  private var writtenBytes = 0

  init(directory: URL, limit: Int = 200 * 1024 * 1024, now: Date = .now) {
    self.directory = directory
    self.limit = limit
    lastTrim = now
  }

  func store(_ data: Data, at file: URL, now: Date = .now) {
    guard !Task.isCancelled else { return }
    do {
      try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
      try data.write(to: file, options: .atomic)
    } catch { return }
    writtenBytes += data.count
    if writtenBytes > 8 * 1024 * 1024 || now.timeIntervalSince(lastTrim) > 60 {
      trimDisk()
      lastTrim = now
      writtenBytes = 0
    }
  }

  func touchIfStale(_ file: URL, now: Date = .now) {
    guard !Task.isCancelled,
      let values = try? file.resourceValues(forKeys: [.contentModificationDateKey]),
      let modified = values.contentModificationDate, now.timeIntervalSince(modified) > 86_400
    else { return }
    try? FileManager.default.setAttributes([.modificationDate: now], ofItemAtPath: file.path)
  }

  func clear() throws {
    if FileManager.default.fileExists(atPath: directory.path) {
      try FileManager.default.removeItem(at: directory)
    }
    writtenBytes = 0
    lastTrim = .now
  }

  private func trimDisk() {
    let keys: Set<URLResourceKey> = [.fileSizeKey, .contentModificationDateKey]
    guard
      let files = try? FileManager.default.contentsOfDirectory(
        at: directory, includingPropertiesForKeys: Array(keys), options: .skipsHiddenFiles)
    else { return }
    let entries = files.compactMap { url -> (URL, Int, Date)? in
      guard let values = try? url.resourceValues(forKeys: keys) else { return nil }
      return (url, values.fileSize ?? 0, values.contentModificationDate ?? .distantPast)
    }.sorted { $0.2 < $1.2 }
    var total = entries.reduce(0) { $0 + $1.1 }
    for entry in entries where total > limit {
      if (try? FileManager.default.removeItem(at: entry.0)) != nil { total -= entry.1 }
    }
  }
}

actor ImageCache {
  static let shared = ImageCache()
  /// Network and disk reads can overlap. Stagger the medium-sized bitmaps that a grid row
  /// would otherwise decode and hand back to SwiftUI all at once. Small icons and large
  /// reader images do not have to wait for this queue.
  private actor CoverDecoder {
    func decode(_ data: Data, variant: ImageVariant) throws -> DecodedImage {
      try Task.checkCancellation()
      return try ImageCache.decode(data, variant: variant)
    }
  }
  private nonisolated let coverDecoder = CoverDecoder()
  private struct Waiter {
    let variant: ImageVariant
    let continuation: CheckedContinuation<DecodedImage, Error>
  }

  private struct Flight {
    let id = UUID()
    var waiters: [UUID: Waiter] = [:]
  }

  private var pending: [URL: Flight] = [:]
  private var queue: [URL] = []
  // A cancelled worker keeps its slot until its I/O or synchronous decode actually returns.
  private var running: [UUID: Task<Void, Never>] = [:]
  private var clearing = false
  private var generation: UInt64 = 0
  private nonisolated let memory: DecodedImageMemory
  private let disk: ImageDiskCache
  private let fetch: @Sendable (URLRequest) async throws -> (Data, URLResponse)

  static func sessionConfiguration() -> URLSessionConfiguration {
    let configuration = URLSessionConfiguration.ephemeral
    configuration.urlCache = nil
    configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
    configuration.httpCookieStorage = nil
    configuration.httpShouldSetCookies = false
    configuration.urlCredentialStorage = nil
    return configuration
  }

  private static let session = URLSession(configuration: sessionConfiguration())

  init(directory: URL = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
    .appendingPathComponent("Manping/Images", isDirectory: true),
    memoryLimit: Int = 64 * 1024 * 1024,
    fetch: @escaping @Sendable (URLRequest) async throws -> (Data, URLResponse) = {
      try await ImageCache.session.data(for: $0)
    }
  ) {
    memory = DecodedImageMemory(limit: memoryLimit)
    disk = ImageDiskCache(directory: directory)
    self.fetch = fetch
  }

  /// Bilibili APIs return many covers as plain `http://` (e.g. `http://i1.hdslb.com/...`), which ATS
  /// blocks. The image CDN serves the same paths over HTTPS, so upgrade instead of relaxing ATS.
  nonisolated static func secured(_ url: URL) -> URL {
    guard url.scheme?.lowercased() == "http",
      var components = URLComponents(url: url, resolvingAgainstBaseURL: false)
    else { return url }
    components.scheme = "https"
    return components.url ?? url
  }

  func imageForReader(for url: URL, maxPixelSize: Int? = 960) async throws -> CGImage {
    try await image(for: url, maxPixelSize: maxPixelSize).image
  }

  nonisolated func cachedImage(for url: URL, maxPixelSize: Int? = 960) -> CGImage? {
    memory.image(for: ImageVariant(url: url, maxPixelSize: maxPixelSize))?.image
  }

  func clear() async throws {
    guard !clearing else { return }
    clearing = true; generation &+= 1
    defer { clearing = false }
    let workers = Array(running.values)
    for worker in workers { worker.cancel() }
    for flight in pending.values {
      for waiter in flight.waiters.values { waiter.continuation.resume(throwing: CancellationError()) }
    }
    pending.removeAll()
    queue.removeAll()
    for worker in workers { await worker.value }
    memory.removeAll()
    try await disk.clear()
  }

  fileprivate func image(for original: URL, maxPixelSize: Int? = 960) async throws -> DecodedImage {
    try Task.checkCancellation()
    guard !clearing else { throw CancellationError() }
    let revision = generation
    let variant = ImageVariant(url: original, maxPixelSize: maxPixelSize)
    let url = variant.url
    if let image = memory.image(for: variant) { return image }
    let id = UUID()
    let image = try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<DecodedImage, Error>) in
        guard !Task.isCancelled, !clearing, revision == generation else {
          continuation.resume(throwing: CancellationError())
          return
        }
        if pending[url] == nil {
          pending[url] = Flight()
          queue.append(url)
        }
        pending[url]?.waiters[id] = Waiter(variant: variant, continuation: continuation)
        startQueued()
      }
    } onCancel: {
      Task { await self.cancel(id, for: url) }
    }
    try Task.checkCancellation()
    guard revision == generation, !clearing else { throw CancellationError() }
    return image
  }

  func waiterCount(for url: URL) -> Int { pending[Self.secured(url)]?.waiters.count ?? 0 }

  private func cancel(_ waiterID: UUID, for url: URL) {
    guard let waiter = pending[url]?.waiters.removeValue(forKey: waiterID) else { return }
    waiter.continuation.resume(throwing: CancellationError())
    if waiterCount(for: url) == 0, let flight = pending.removeValue(forKey: url) {
      if let task = running[flight.id] { task.cancel() }
      else { queue.removeAll { $0 == url } }
    }
  }

  private func startQueued() {
    while running.count < 6, !queue.isEmpty {
      let url = queue.removeFirst()
      guard let id = pending[url]?.id else { continue }
      running[id] = Task.detached(priority: .utility) {
        do {
          try await self.load(url, id: id)
          await self.finish(url, id: id, error: nil)
        } catch {
          await self.finish(url, id: id, error: error)
        }
      }
    }
  }

  private func finish(_ url: URL, id: UUID, error: Error?) {
    running[id] = nil
    if let error, pending[url]?.id == id, let flight = pending.removeValue(forKey: url) {
      for waiter in flight.waiters.values { waiter.continuation.resume(throwing: error) }
    }
    startQueued()
  }

  private func nextVariant(for url: URL, id: UUID) -> ImageVariant? {
    guard let flight = pending[url], flight.id == id else { return nil }
    return flight.waiters.values.first?.variant
  }

  private func publish(_ image: DecodedImage, for variant: ImageVariant, id: UUID) {
    let url = variant.url
    guard let flight = pending[url], flight.id == id else { return }
    let matching = flight.waiters.filter { $0.value.variant == variant }
    if !matching.isEmpty { memory.insert(image, for: variant) }
    for (waiterID, waiter) in matching {
      pending[url]?.waiters.removeValue(forKey: waiterID)
      waiter.continuation.resume(returning: image)
    }
    if waiterCount(for: url) == 0 { pending[url] = nil }
  }

  private nonisolated func load(_ url: URL, id: UUID) async throws {
    try Task.checkCancellation()
    guard let variant = await nextVariant(for: url, id: id) else { return }
    let (first, bytes) = try await source(for: variant)
    await publish(first, for: variant, id: id)
    while let next = await nextVariant(for: url, id: id) {
      try Task.checkCancellation()
      let image: DecodedImage
      if let bytes { image = try await decodeForDisplay(bytes, variant: next) }
      else { image = first }
      await publish(image, for: next, id: id)
    }
  }

  private nonisolated func source(for variant: ImageVariant) async throws -> (DecodedImage, Data?) {
    let url = variant.url
    if DebugUIFixtures.enabled, url.host == "fixture.invalid", url.pathComponents.contains("emote") {
      guard let image = Self.fixtureEmote(heart: url.lastPathComponent == "heart") else {
        throw URLError(.cannotDecodeContentData)
      }
      return (image, nil)
    }
    if let fixture = PerformanceCoverData.data(for: url) {
      return (try await decodeForDisplay(fixture, variant: variant), fixture)
    }

    let key = SHA256.hash(data: Data(url.absoluteString.utf8)).map { String(format: "%02x", $0) }.joined()
    let file = disk.directory.appendingPathComponent(key)
    if let bytes = try? Data(contentsOf: file), let image = try? await decodeForDisplay(bytes, variant: variant) {
      await disk.touchIfStale(file)
      return (image, bytes)
    }

    try Task.checkCancellation()
    var request = URLRequest(url: url)
    request.timeoutInterval = 25
    request.httpShouldHandleCookies = false
    request.setValue("https://www.bilibili.com", forHTTPHeaderField: "Referer")
    let (bytes, response) = try await fetch(request)
    try Task.checkCancellation()
    guard let response = response as? HTTPURLResponse, (200..<300).contains(response.statusCode),
      bytes.count <= 10 * 1024 * 1024 else { throw URLError(.cannotDecodeContentData) }
    let image = try await decodeForDisplay(bytes, variant: variant)
    await disk.store(bytes, at: file)
    return (image, bytes)
  }

  private nonisolated func decodeForDisplay(_ data: Data, variant: ImageVariant) async throws -> DecodedImage {
    if let pixels = variant.maxPixelSize, ThumbnailSize.isGridThumbnail(pixels) {
      return try await coverDecoder.decode(data, variant: variant)
    }
    try Task.checkCancellation()
    return try Self.decode(data, variant: variant)
  }

  private nonisolated static func decode(_ data: Data, variant: ImageVariant) throws -> DecodedImage {
    guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { throw URLError(.cannotDecodeContentData) }
    var options: [CFString: Any] = [
      kCGImageSourceCreateThumbnailFromImageAlways: true,
      kCGImageSourceCreateThumbnailWithTransform: true,
      kCGImageSourceShouldCacheImmediately: true,
    ]
    if let limit = variant.maxPixelSize { options[kCGImageSourceThumbnailMaxPixelSize] = limit }
    guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
    else { throw URLError(.cannotDecodeContentData) }
    return DecodedImage(image: image)
  }
  private nonisolated static func fixtureEmote(heart: Bool) -> DecodedImage? {
    guard let context = CGContext(data: nil, width: 40, height: 40, bitsPerComponent: 8, bytesPerRow: 160,
      space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
    if heart {
      context.setFillColor(red: 1, green: 0.25, blue: 0.4, alpha: 1)
      context.move(to: CGPoint(x: 20, y: 4))
      context.addCurve(to: CGPoint(x: 4, y: 28), control1: CGPoint(x: 1, y: 19), control2: CGPoint(x: 1, y: 22))
      context.addCurve(to: CGPoint(x: 20, y: 30), control1: CGPoint(x: 8, y: 39), control2: CGPoint(x: 18, y: 38))
      context.addCurve(to: CGPoint(x: 36, y: 28), control1: CGPoint(x: 22, y: 38), control2: CGPoint(x: 32, y: 39))
      context.addCurve(to: CGPoint(x: 20, y: 4), control1: CGPoint(x: 39, y: 22), control2: CGPoint(x: 39, y: 19))
      context.fillPath()
    } else {
      context.setFillColor(red: 1, green: 0.8, blue: 0.2, alpha: 1)
      context.fillEllipse(in: CGRect(x: 2, y: 2, width: 36, height: 36))
      context.setFillColor(red: 0.15, green: 0.12, blue: 0.1, alpha: 1)
      for x in [12, 25] { context.fillEllipse(in: CGRect(x: x, y: 23, width: 4, height: 5)) }
      context.setStrokeColor(red: 0.15, green: 0.12, blue: 0.1, alpha: 1); context.setLineWidth(2.5)
      context.move(to: CGPoint(x: 11, y: 16))
      context.addCurve(to: CGPoint(x: 29, y: 16), control1: CGPoint(x: 15, y: 7), control2: CGPoint(x: 25, y: 7))
      context.strokePath()
    }
    return context.makeImage().map { DecodedImage(image: $0) }
  }
}

/// Round up to a few shared decode sizes, so dragging a window does not make a new variant per pixel.
enum ThumbnailSize {
  static func isGridThumbnail(_ pixels: Int) -> Bool { (384...640).contains(pixels) }

  static func pixels(longEdge: CGFloat, scale: CGFloat) -> Int {
    let required = longEdge * scale
    guard required.isFinite, required > 0 else { return 960 }
    return [64, 96, 128, 192, 256, 320, 384, 512, 640, 768, 960].first { CGFloat($0) >= required } ?? 960
  }

  /// Mirror LazyVGrid's adaptive columns once per grid, never measure individual scrolling cells.
  static func gridPixels(width: CGFloat, scale: CGFloat, poster: Bool) -> Int {
    guard width.isFinite, width > 0 else { return 512 }
    let minimum = poster ? 148 : Theme.gridMinimum
    let spacing = Theme.gridSpacing
    let columns = max(1, floor((width + spacing) / (minimum + spacing)))
    let cell = (width + spacing) / columns - spacing
    return pixels(longEdge: poster ? cell * 4 / 3 : cell, scale: scale)
  }
}

extension EnvironmentValues {
  @Entry var gridCoverPixels = 960
}

struct GridCover: View {
  let url: URL?
  @Environment(\.gridCoverPixels) private var pixels
  var body: some View { CachedImage(url: url, maxPixelSize: pixels) }
}

/// A fixed-size thumbnail. The frame and decode request always use the same dimensions.
struct Thumbnail: View {
  let url: URL?
  let width: CGFloat
  let height: CGFloat
  @Environment(\.displayScale) private var scale
  var body: some View {
    CachedImage(url: url, maxPixelSize: ThumbnailSize.pixels(longEdge: max(width, height), scale: scale))
      .frame(width: width, height: height)
  }
}

struct CachedImage: View {
  let url: URL?
  private let maxPixelSize: Int
  private struct Request: Equatable {
    let url: URL?
    let pixels: Int
  }
  private enum Phase {
    case ready(URL, CGImage), waiting(URL), failed(URL)
  }
  @State private var phase: Phase?

  init(url: URL?, maxPixelSize: Int = 960) {
    self.url = url
    self.maxPixelSize = maxPixelSize
    // Used only when the view's identity is created: an already decoded image draws at once.
    _phase = State(initialValue: url.flatMap { url in
      ImageCache.shared.cachedImage(for: url, maxPixelSize: maxPixelSize).map { .ready(url, $0) }
    })
  }

  /// Keep the current cover while a higher-resolution variant loads, but never show another URL's image.
  private var image: CGImage? {
    if case .ready(let source, let bitmap) = phase, source == url { return bitmap }
    return nil
  }

  var body: some View {
    ZStack {
      // An opaque photo covers the tint completely; skipping it saves a layer per grid cell.
      if !(image.map(Self.isOpaque) ?? false) { Rectangle().fill(.gray.opacity(0.12)) }
      if DebugUIFixtures.enabled, url?.host == "fixture.invalid", !Self.pipelineFixture(url) {
        if PerformanceOptions.requested, url?.pathComponents.contains("cover") == true,
          let cover = PerformanceArtwork.cover(Int(url?.lastPathComponent ?? "0") ?? 0) {
          Image(nsImage: cover).resizable().scaledToFill()
        } else {
          DebugFixtureImage(index: Int(url?.lastPathComponent ?? "0") ?? 0, avatar: url?.pathComponents.contains("avatar") == true)
        }
      } else if let image {
        Image(decorative: image, scale: 1).resizable().scaledToFill()
      } else if case .failed(let source) = phase, source == url {
        Image(systemName: "photo.badge.exclamationmark").foregroundStyle(.tertiary)
      } else if case .waiting(let source) = phase, source == url {
        Image(systemName: "photo").foregroundStyle(.tertiary)
      }

    }.clipped().task(id: Request(url: url, pixels: maxPixelSize)) {
      guard let url else { if phase != nil { phase = nil }; return }
      if DebugUIFixtures.enabled && url.host == "fixture.invalid" && !Self.pipelineFixture(url) { return }
      guard !Task.isCancelled else { return }
      if let cached = ImageCache.shared.cachedImage(for: url, maxPixelSize: maxPixelSize) {
        // Write only on change: an unchanged state write would still re-render the view.
        if image !== cached { phase = .ready(url, cached) }
        return
      }
      if image == nil && phase != nil { phase = nil }
      // Fast disk hits need no placeholder glyph or second layout.
      let reveal = image == nil ? Task { @MainActor in
        try? await Task.sleep(for: .milliseconds(250))
        if !Task.isCancelled { phase = .waiting(url) }
      } : nil
      defer { reveal?.cancel() }
      do {
        let result = try await ImageCache.shared.image(for: url, maxPixelSize: maxPixelSize)
        if ThumbnailSize.isGridThumbnail(maxPixelSize) { await Task.yield() }
        try Task.checkCancellation()
        phase = .ready(url, result.image)
      } catch is CancellationError {} catch {
        if !Task.isCancelled, image == nil { phase = .failed(url) }
      }
    }
  }
  private static func isOpaque(_ image: CGImage) -> Bool {
    [.none, .noneSkipFirst, .noneSkipLast].contains(image.alphaInfo)
  }
  /// `--perf-covers pipeline` sends fixture covers through the production loading path.
  private static func pipelineFixture(_ url: URL?) -> Bool {
    PerformanceOptions.coverPipeline && url?.pathComponents.contains("cover") == true
  }
}
