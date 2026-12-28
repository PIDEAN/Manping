import CoreGraphics
import Foundation
import ImageIO
import XCTest

@testable import ManpingApp

@MainActor
final class ImageCacheTests: XCTestCase {
  func testThumbnailSizesTrackBackingScaleAndAdaptiveColumns() {
    XCTAssertEqual(ThumbnailSize.pixels(longEdge: 20, scale: 2), 64)
    XCTAssertEqual(ThumbnailSize.pixels(longEdge: 44, scale: 2), 96)
    XCTAssertEqual(ThumbnailSize.pixels(longEdge: 112, scale: 2), 256)
    XCTAssertEqual(ThumbnailSize.pixels(longEdge: 112, scale: 1), 128)
    XCTAssertEqual(ThumbnailSize.pixels(longEdge: .nan, scale: 2), 960)
    // Four 235 pt columns. Small resizes must not create a distinct variant for each pixel.
    for width in [1000.0, 1010, 1020] {
      XCTAssertEqual(ThumbnailSize.gridPixels(width: width, scale: 2, poster: false), 512)
    }
    // Just before/after a second column fits, and the longer edge of a portrait poster.
    XCTAssertEqual(ThumbnailSize.gridPixels(width: 459, scale: 2, poster: false), 960)
    XCTAssertEqual(ThumbnailSize.gridPixels(width: 460, scale: 2, poster: false), 512)
    XCTAssertEqual(ThumbnailSize.gridPixels(width: 316, scale: 2, poster: true), 512)
    XCTAssertEqual(ThumbnailSize.gridPixels(width: 0, scale: 2, poster: false), 512)
  }

  func testThumbnailFirstFrameUsesTheExactVariantAndSharesTheOriginal() async throws {
    let gate = ImageRequestGate(bytes: try encodedImage())
    let cache = ImageCache(directory: temporaryDirectory(), fetch: gate.fetch)
    let url = URL(string: "http://images.invalid/cover")!
    let icon = Task { try await cache.imageForReader(for: url, maxPixelSize: 64) }
    try await waitUntil { await gate.requests.count == 1 }
    await gate.release(0)
    let small = try await icon.value
    XCTAssertEqual(small.width, 64)
    XCTAssertTrue(cache.cachedImage(for: ImageCache.secured(url), maxPixelSize: 64) === small)
    XCTAssertNil(cache.cachedImage(for: url, maxPixelSize: 512))
    XCTAssertNil(cache.cachedImage(for: url))
    let grid = try await cache.imageForReader(for: url, maxPixelSize: 512)
    XCTAssertEqual(grid.width, 512)
    XCTAssertTrue(cache.cachedImage(for: url, maxPixelSize: 512) === grid)
    XCTAssertTrue(cache.cachedImage(for: url, maxPixelSize: 64) === small)
    let requests = await gate.requests.count
    XCTAssertEqual(requests, 1)
  }

  func testRecencyIsPerVariantAndOneLargeImageCanEvictMultipleOlderEntries() async throws {
    let bytes = try encodedImage()
    let fetch: @Sendable (URLRequest) async throws -> (Data, URLResponse) = { request in
      (
        bytes,
        HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
      )
    }
    let sample = ImageCache(directory: temporaryDirectory(), fetch: fetch)
    let url = URL(string: "https://images.invalid/recency/0")!
    let icon = try await sample.imageForReader(for: url, maxPixelSize: 64)
    let cover = try await sample.imageForReader(for: url, maxPixelSize: 128)
    // Use ImageIO's actual row alignment to size the cache for one cover and one icon.
    let iconBytes = icon.bytesPerRow * icon.height
    let budget = iconBytes + cover.bytesPerRow * cover.height
    let cache = ImageCache(directory: temporaryDirectory(), memoryLimit: budget, fetch: fetch)
    let urls = (0..<(budget / iconBytes)).map {
      URL(string: "https://images.invalid/recency/\($0)")!
    }
    XCTAssertGreaterThanOrEqual(urls.count, 3)
    for item in urls { _ = try await cache.imageForReader(for: item, maxPixelSize: 64) }

    XCTAssertNotNil(cache.cachedImage(for: urls[1], maxPixelSize: 64))
    let kept = try XCTUnwrap(cache.cachedImage(for: url, maxPixelSize: 64))
    let loaded = try await cache.imageForReader(for: url, maxPixelSize: 128)
    for item in urls.dropFirst() { XCTAssertNil(cache.cachedImage(for: item, maxPixelSize: 64)) }
    XCTAssertTrue(cache.cachedImage(for: url, maxPixelSize: 128) === loaded)
    XCTAssertTrue(cache.cachedImage(for: url, maxPixelSize: 64) === kept)

    _ = try await cache.imageForReader(for: urls[1], maxPixelSize: 64)
    XCTAssertNil(cache.cachedImage(for: url, maxPixelSize: 128))
    XCTAssertTrue(cache.cachedImage(for: url, maxPixelSize: 64) === kept)
    try await cache.clear()
    XCTAssertNil(cache.cachedImage(for: url, maxPixelSize: 64))
    _ = try await cache.imageForReader(for: url, maxPixelSize: 128)
    XCTAssertNotNil(cache.cachedImage(for: url, maxPixelSize: 128))
  }

  func testOversizedPreviewIsDeliveredWithoutEvictingSmallThumbnails() async throws {
    let gate = ImageRequestGate(bytes: try encodedImage())
    let cache = ImageCache(
      directory: temporaryDirectory(), memoryLimit: 32 * 1024, fetch: gate.fetch)
    let url = URL(string: "https://images.invalid/large-preview")!
    let icon = Task { try await cache.imageForReader(for: url, maxPixelSize: 64) }
    try await waitUntil { await gate.requests.count == 1 }
    await gate.release(0)
    let thumbnail = try await icon.value
    let full = try await cache.imageForReader(for: url, maxPixelSize: nil)
    XCTAssertEqual(full.width, 2048)
    XCTAssertNil(cache.cachedImage(for: url, maxPixelSize: nil))
    XCTAssertTrue(cache.cachedImage(for: url, maxPixelSize: 64) === thumbnail)
    let requests = await gate.requests.count
    XCTAssertEqual(requests, 1)
  }

  func testSizesShareOneRequestAndDiskFileButCacheSeparateDecodedImages() async throws {
    let directory = temporaryDirectory()
    let bytes = try encodedImage()
    let gate = ImageRequestGate(bytes: bytes)
    let cache = ImageCache(directory: directory, fetch: gate.fetch)
    let url = URL(string: "http://images.invalid/sheet")!
    let cover = Task { try await cache.imageForReader(for: url) }
    let article = Task { try await cache.imageForReader(for: url, maxPixelSize: 1600) }
    let original = Task { try await cache.imageForReader(for: url, maxPixelSize: nil) }
    let discardedCover = Task { try await cache.imageForReader(for: url) }
    try await waitUntil {
      let waiters = await cache.waiterCount(for: url)
      return await gate.requests.count == 1 && waiters == 4
    }
    discardedCover.cancel()
    await expectCancellation(discardedCover)
    let requests = await gate.requests
    let request = try XCTUnwrap(requests.first)
    XCTAssertEqual(request.url?.scheme, "https")
    XCTAssertEqual(request.timeoutInterval, 25)
    XCTAssertEqual(request.value(forHTTPHeaderField: "Referer"), "https://www.bilibili.com")
    XCTAssertNil(request.value(forHTTPHeaderField: "Cookie"))
    XCTAssertFalse(request.httpShouldHandleCookies)
    let configuration = ImageCache.sessionConfiguration()
    XCTAssertNil(configuration.urlCache)
    XCTAssertNil(configuration.httpCookieStorage)
    XCTAssertFalse(configuration.httpShouldSetCookies)

    await gate.release(0)
    let small = try await cover.value
    let medium = try await article.value
    let full = try await original.value
    XCTAssertEqual([small.width, medium.width, full.width], [960, 1600, 2048])
    XCTAssertTrue(cache.cachedImage(for: url) === small)
    let cachedMedium = try await cache.imageForReader(for: url, maxPixelSize: 1600)
    let cachedFull = try await cache.imageForReader(for: url, maxPixelSize: nil)
    XCTAssertTrue(cachedMedium === medium)
    XCTAssertTrue(cachedFull === full)
    let files = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
    XCTAssertEqual(files.count, 1)
    let file = try XCTUnwrap(files.first)
    XCTAssertEqual(try Data(contentsOf: file), bytes)

    for age in [3600.0, 90_000.0] {
      let timestamp = Date(timeIntervalSinceNow: -age)
      try FileManager.default.setAttributes([.modificationDate: timestamp], ofItemAtPath: file.path)
      let cold = ImageCache(directory: directory) { _ in throw URLError(.notConnectedToInternet) }
      let sheet = try await cold.imageForReader(for: url, maxPixelSize: nil)
      XCTAssertEqual(sheet.width, 2048)
      let attributes = try FileManager.default.attributesOfItem(atPath: file.path)
      let modified = try XCTUnwrap(attributes[.modificationDate] as? Date)
      XCTAssertEqual(modified.timeIntervalSince1970, (age < 86_400 ? timestamp : Date()).timeIntervalSince1970, accuracy: 2)
    }
  }

  func testLastWaiterCancelsUnderlyingLoadAndImmediateRetrySurvivesOldCompletion() async throws {
    let gate = ImageRequestGate(bytes: try encodedImage(), holdAfterCancellation: true)
    let url = URL(string: "https://images.invalid/retry")!
    let cache = ImageCache(directory: temporaryDirectory(), fetch: gate.fetch)
    let first = Task { try await cache.imageForReader(for: url) }
    let second = Task { try await cache.imageForReader(for: url) }
    try await waitUntil {
      let count = await cache.waiterCount(for: url)
      return await gate.requests.count == 1 && count == 2
    }
    first.cancel()
    await expectCancellation(first)
    let cancelled = await gate.cancelled
    XCTAssertTrue(cancelled.isEmpty)
    second.cancel()
    await expectCancellation(second)

    let retry = Task { try await cache.imageForReader(for: url) }
    try await waitUntil {
      let cancelled = await gate.cancelled
      return await gate.requests.count == 2 && cancelled == [0]
    }
    // The first transport deliberately returns success after cancellation while the retry is active.
    await gate.release(0)
    await gate.release(1)
    let image = try await retry.value
    XCTAssertTrue(cache.cachedImage(for: url) === image)
  }

  func testSixActiveLoadsAndCancelledQueueEntryNeverStarts() async throws {
    let gate = ImageRequestGate(bytes: try encodedImage())
    let cache = ImageCache(directory: temporaryDirectory(), fetch: gate.fetch)
    let urls = (0..<8).map { URL(string: "https://images.invalid/\($0)")! }
    let active = urls.prefix(6).map { url in Task { try await cache.imageForReader(for: url) } }
    try await waitUntil { await gate.requests.count == 6 }
    let removed = Task { try await cache.imageForReader(for: urls[6]) }
    let next = Task { try await cache.imageForReader(for: urls[7]) }
    try await waitUntil {
      let removedCount = await cache.waiterCount(for: urls[6])
      return await cache.waiterCount(for: urls[7]) == 1 && removedCount == 1
    }
    removed.cancel()
    await expectCancellation(removed)
    active[0].cancel()
    await expectCancellation(active[0])
    try await waitUntil { await gate.requests.count == 7 }
    let requests = await gate.requests
    let peak = await gate.peak
    XCTAssertEqual(peak, 6)
    XCTAssertEqual(requests.last?.url, urls[7])
    XCTAssertFalse(requests.contains { $0.url == urls[6] })
    for index in requests.indices { await gate.release(index) }
    for task in active.dropFirst() { _ = try await task.value }
    _ = try await next.value
  }

  func testClearDrainsRunningAndQueuedLoadsBeforeRemovingBothTiers() async throws {
    let directory = temporaryDirectory()
    let gate = ImageRequestGate(bytes: try encodedImage(), holdAfterCancellation: true)
    let cache = ImageCache(directory: directory, fetch: gate.fetch)
    let seed = URL(string: "https://images.invalid/seed")!
    let first = Task { try await cache.imageForReader(for: seed) }
    try await waitUntil { await gate.requests.count == 1 }
    await gate.release(0)
    _ = try await first.value
    XCTAssertNotNil(cache.cachedImage(for: seed))
    let urls = (0..<7).map { URL(string: "https://images.invalid/clear/\($0)")! }
    let tasks = urls.map { url in Task { try await cache.imageForReader(for: url) } }
    try await waitUntil {
      for url in urls where await cache.waiterCount(for: url) != 1 { return false }
      return await gate.requests.count == 7
    }
    let clear = Task { try await cache.clear() }
    try await waitUntil { await gate.cancelled.count == 6 }
    for task in tasks { await expectCancellation(task) }
    let duringClear = Task { try await cache.imageForReader(for: seed) }
    await expectCancellation(duringClear)
    for index in 1...6 { await gate.release(index) }
    try await clear.value
    XCTAssertNil(cache.cachedImage(for: seed))
    XCTAssertFalse(FileManager.default.fileExists(atPath: directory.path))
    let count = await gate.requests.count
    XCTAssertEqual(count, 7)
  }

  func testDiskTrimCoalescesWritesUntilByteOrTimeThresholdIsExceeded() async throws {
    let directory = temporaryDirectory()
    let now = Date()
    let disk = ImageDiskCache(directory: directory, limit: 0, now: now)
    let file = directory.appendingPathComponent("test")
    let block = Data(repeating: 1, count: 4 * 1024 * 1024)
    await disk.store(block, at: file, now: now)
    await disk.store(block, at: file, now: now.addingTimeInterval(60))
    XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))
    await disk.store(Data([1]), at: file, now: now.addingTimeInterval(60))
    XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
    await disk.store(Data([2]), at: file, now: now.addingTimeInterval(120))
    XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))
    await disk.store(Data([3]), at: file, now: now.addingTimeInterval(121))
    XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
  }

  private func temporaryDirectory() -> URL {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
    return directory
  }

  private func encodedImage() throws -> Data {
    let context = try XCTUnwrap(CGContext(data: nil, width: 2048, height: 64, bitsPerComponent: 8,
      bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
    let data = NSMutableData()
    let destination = try XCTUnwrap(CGImageDestinationCreateWithData(data, "public.png" as CFString, 1, nil))
    CGImageDestinationAddImage(destination, try XCTUnwrap(context.makeImage()), nil)
    XCTAssertTrue(CGImageDestinationFinalize(destination))
    return data as Data
  }

  private func waitUntil(_ ready: () async -> Bool) async throws {
    let timeout = ContinuousClock.now.advanced(by: .seconds(4))
    while !(await ready()) {
      guard ContinuousClock.now < timeout else { throw URLError(.timedOut) }
      try await Task.sleep(for: .milliseconds(2))
    }
  }

  private func expectCancellation(_ task: Task<CGImage, Error>, file: StaticString = #filePath, line: UInt = #line) async {
    do {
      _ = try await task.value
      XCTFail("Expected cancellation", file: file, line: line)
    } catch {
      XCTAssertTrue(error is CancellationError, "\(error)", file: file, line: line)
    }
  }
}

private actor ImageRequestGate {
  let bytes: Data
  let holdAfterCancellation: Bool
  var requests: [URLRequest] = []
  var cancelled: Set<Int> = []
  var peak = 0
  private var pending: [Int: CheckedContinuation<Void, Error>] = [:]

  init(bytes: Data, holdAfterCancellation: Bool = false) {
    self.bytes = bytes
    self.holdAfterCancellation = holdAfterCancellation
  }

  func fetch(_ request: URLRequest) async throws -> (Data, URLResponse) {
    let id = requests.count
    requests.append(request)
    try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation { continuation in
        pending[id] = continuation
        peak = max(peak, pending.count)
      }
    } onCancel: {
      Task { await self.cancel(id) }
    }
    return (bytes, HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
  }

  private func cancel(_ id: Int) {
    cancelled.insert(id)
    if !holdAfterCancellation { pending.removeValue(forKey: id)?.resume(throwing: CancellationError()) }
  }

  func release(_ id: Int) { pending.removeValue(forKey: id)?.resume() }
}
