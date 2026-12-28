import Darwin
import Foundation
import ManpingCore
import XCTest

@testable import ManpingApp

private struct DownloadNoCredentials: AuthCredentialStore {
  func load() -> [HTTPCookie] { [] }
  func save(_ cookies: [HTTPCookie]) {}
  func loadToken() -> AppToken? { nil }
  func saveToken(_ value: AppToken?) {}
  func clear() {}
}

private actor DownloadMetadataTransport: AuthTransport {
  private(set) var requests = 0
  func send(_ request: URLRequest) async throws -> AuthHTTPResponse {
    requests += 1
    let url = try XCTUnwrap(request.url)
    let data: [String: Any]
    switch url.path {
    case "/x/web-interface/nav":
      data = [
        "wbi_img": [
          "img_url": "https://fixture.invalid/00000000000000000000000000000000.png",
          "sub_url": "https://fixture.invalid/11111111111111111111111111111111.png",
        ]
      ]
    case "/x/web-interface/wbi/view":
      data = ["bvid": "BVfixture", "aid": 1, "cid": 1, "title": "Fixture"]
    case "/x/player/wbi/playurl":
      data = [
        "dash": [
          "video": [["id": 80, "codecid": 7, "baseUrl": "https://fixture.invalid/video"]],
          "audio": [["id": 30280, "baseUrl": "https://fixture.invalid/audio"]],
        ]
      ]
    default: throw URLError(.notConnectedToInternet)
    }
    return AuthHTTPResponse(
      body: try JSONSerialization.data(withJSONObject: ["code": 0, "data": data]),
      response: HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!)
  }
}

/// Each transfer waits for cancellation or an explicit failure. Keep callbacks to simulate late packets.
@MainActor private final class HeldTransfers {
  private(set) var starts: [String] = []
  private(set) var callbacks: [String: @Sendable (Double) -> Void] = [:]
  private var releases: [String: AsyncStream<Void>.Continuation] = [:]
  private(set) var peak = 0

  func hold(_ destination: URL, progress: @escaping @Sendable (Double) -> Void) async throws -> URL
  {
    let id = destination.deletingLastPathComponent().lastPathComponent
    let (stream, release) = AsyncStream<Void>.makeStream()
    starts.append(id)
    callbacks[id] = progress
    releases[id] = release
    peak = max(peak, releases.count)
    defer { releases[id] = nil }
    for await _ in stream {}
    try Task.checkCancellation()
    throw DownloadFailure.invalidRange
  }
  func fail(_ id: String) { releases[id]?.finish() }
}

@MainActor private final class DownloadFixture {
  let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  let store: DownloadStore
  let transport = DownloadMetadataTransport()
  let transfers = HeldTransfers()
  let service: BiliService
  let queue: DownloadCoordinator

  init(bind: Bool = true) async throws {
    store = try DownloadStore(url: root.appendingPathComponent("tasks.sqlite"))
    service = BiliService(transport: transport, credentials: DownloadNoCredentials())
    queue = DownloadCoordinator(
      service: service, store: store, fixtures: false, support: root,
      transfer: { [transfers, root] request, destination, _, progress in
        XCTAssertEqual(request.url?.host, "fixture.invalid")
        XCTAssertEqual(
          destination.deletingLastPathComponent().deletingLastPathComponent().path,
          root.appendingPathComponent("Transfers").path)
        return try await transfers.hold(destination, progress: progress)
      }, report: { XCTFail($0) })
    if bind { queue.cancel(notMatching: await service.authSnapshot()) }
  }

  func cleanUp() {
    queue.cancelAll()
    try? FileManager.default.removeItem(at: root)
  }
  func launch(_ numbers: [Int]) throws -> [String] {
    queue.launch(
      numbers.map { ("BV\($0)", "Item \($0)", DownloadOptions(cid: Int64($0), content: .audio)) },
      directory: root.appendingPathComponent("outputs"))
    return try numbers.map { number in
      try XCTUnwrap(queue.records.first { $0.bvid == "BV\(number)" }).id
    }
  }
  func row(_ id: String) -> DownloadRecord? { queue.records.first { $0.id == id } }
}

@MainActor final class DownloadCoordinatorTests: XCTestCase {
  private func eventually(file: StaticString = #filePath, line: UInt = #line, _ ready: () -> Bool)
    async throws
  {
    for _ in 0..<500 {
      if ready() { return }
      try await Task.sleep(for: .milliseconds(5))
    }
    XCTFail("Timed out waiting for download state", file: file, line: line)
    throw URLError(.timedOut)
  }

  func testBatchRespectsLimitAndFIFOAcrossCancellationAndFailure() async throws {
    let f = try await DownloadFixture()
    defer { f.cleanUp() }
    let ids = try f.launch([1, 2, 3, 4, 5, 6])
    XCTAssertEqual(f.queue.records.map(\.id), Array(ids.reversed()))
    XCTAssertEqual(try f.store.records().map(\.id), Array(ids.reversed()))
    try await eventually { f.transfers.starts.count == 3 }
    XCTAssertEqual(Set(f.transfers.starts), Set(ids.prefix(3)))
    XCTAssertEqual(f.row(ids[3])?.state, "queued")
    f.queue.cancel(ids[4])
    XCTAssertEqual(f.row(ids[4])?.state, "cancelled")
    f.queue.cancel(ids[0])
    try await eventually { f.transfers.starts.count == 4 }
    XCTAssertEqual(f.transfers.starts.last, ids[3])
    f.transfers.fail(ids[1])
    try await eventually { f.transfers.starts.count == 5 }
    XCTAssertEqual(f.transfers.starts.last, ids[5])
    XCTAssertEqual(f.row(ids[1])?.error, DownloadFailure.invalidRange.localizedDescription)
    f.queue.cancelAll()
    try await eventually {
      f.queue.records.allSatisfy { ["cancelled", "failed"].contains($0.state) }
    }
    XCTAssertEqual(f.transfers.peak, 3)
    XCTAssertEqual(try f.store.records().filter { $0.state == "cancelled" }.count, 5)
    XCTAssertEqual(
      try f.store.records().map(\.id), f.queue.records.map(\.id),
      "status changes must not reorder tasks after reopening the page")
  }

  func testFreeSlotDoesNotAdoptNewLoginWhileObserverLags() async throws {
    let f = try await DownloadFixture()
    defer { f.cleanUp() }
    _ = await f.service.beginLogin()
    let ids = try f.launch([1, 2])
    f.queue.cancel(ids[1])
    try await eventually { f.queue.records.allSatisfy { $0.state == "cancelled" } }
    let requests = await f.transport.requests
    XCTAssertEqual(requests, 0)
    XCTAssertTrue(f.transfers.starts.isEmpty)
  }

  func testIdentityReportAndCancelAllBeforeFirstSuspensionPreventRequests() async throws {
    let f = try await DownloadFixture(bind: false)
    defer { f.cleanUp() }
    let snapshot = await f.service.authSnapshot()
    _ = try f.launch([1, 2, 3, 4])
    // The first report arrives while even the immediately admitted tasks are still unbound.
    f.queue.cancel(notMatching: snapshot)
    try await eventually { f.queue.records.allSatisfy { $0.state == "cancelled" } }

    _ = try f.launch([5, 6, 7, 8])
    f.queue.cancelAll()
    try await eventually { f.queue.records.allSatisfy { $0.state == "cancelled" } }
    XCTAssertEqual(try f.store.records().filter { $0.state == "cancelled" }.count, 8)
    let requests = await f.transport.requests
    XCTAssertEqual(requests, 0)
    XCTAssertTrue(f.transfers.starts.isEmpty)
  }

  func testIdentityChangeCancelsActiveAndWaitingAndAllowsFreshRetry() async throws {
    let f = try await DownloadFixture()
    defer { f.cleanUp() }
    let ids = try f.launch([1, 2, 3, 4])
    try await eventually { f.transfers.starts.count == 3 }
    _ = await f.service.beginLogin()
    f.queue.cancel(notMatching: await f.service.authSnapshot())
    XCTAssertEqual(f.row(ids[3])?.state, "cancelled")
    try await eventually { f.queue.records.allSatisfy { $0.state == "cancelled" } }
    XCTAssertEqual(f.transfers.starts.count, 3)
    let retry = try XCTUnwrap(f.row(ids[3]))
    f.queue.retry(retry)
    f.queue.retry(retry)
    try await eventually { f.transfers.starts.count == 4 }
    XCTAssertEqual(f.transfers.starts.last, retry.id)
    f.queue.cancelAll()
    try await eventually { f.row(retry.id)?.state == "cancelled" }
    XCTAssertEqual(f.queue.records.count, 4)
  }

  func testWaitingWithoutIdentityIsSkippedWhenSlotOpens() async throws {
    let f = try await DownloadFixture(bind: false)
    defer { f.cleanUp() }
    let ids = try f.launch([1, 2, 3, 4])
    try await eventually { f.transfers.starts.count == 3 }
    f.queue.cancel(ids[0])
    try await eventually { f.row(ids[3])?.state == "cancelled" }
    XCTAssertEqual(Set(f.transfers.starts), Set(ids.prefix(3)))
    f.queue.cancelAll()
    try await eventually { f.queue.records.allSatisfy { $0.state == "cancelled" } }
  }

  func testConcurrentProgressSurvivesLaunchAndFailureAndRejectsOldAttempt() async throws {
    let f = try await DownloadFixture()
    defer { f.cleanUp() }
    let ids = try f.launch([1, 2])
    try await eventually { f.transfers.starts.count == 2 }
    let id = ids[0]
    let old = try XCTUnwrap(f.transfers.callbacks[id])
    old(0.45)
    try await eventually { f.row(id)?.progress == 0.45 }
    _ = try f.launch([3])
    XCTAssertEqual(f.row(id)?.progress, 0.45)
    f.transfers.fail(ids[1])
    try await eventually { f.row(ids[1])?.state == "failed" && f.transfers.starts.count == 3 }
    XCTAssertEqual(f.row(id)?.progress, 0.45)
    let partial = f.root.appendingPathComponent("Transfers/\(id)/audio.m4a")
    let sidecar = partial.appendingPathExtension("resume.json")
    let bytes = Data("partial".utf8)
    try bytes.write(to: partial)
    try bytes.write(to: sidecar)
    f.queue.cancel(id)
    old(0.7)
    try await eventually { f.row(id)?.state == "cancelled" }
    XCTAssertEqual(try Data(contentsOf: partial), bytes)
    XCTAssertEqual(try Data(contentsOf: sidecar), bytes)
    XCTAssertEqual(
      f.row(id)?.error, "", "Cancellation is a resumable state, not a transfer failure")
    XCTAssertEqual(try f.store.records().first { $0.id == id }?.progress, 0.45)

    f.queue.retry(try XCTUnwrap(f.row(id)))
    try await eventually { f.transfers.starts.count == 4 }
    let fresh = try XCTUnwrap(f.transfers.callbacks[id])
    old(0.99)
    fresh(0.2)
    try await eventually { f.row(id)?.progress == 0.2 }
    f.queue.cancelAll()
    try await eventually {
      f.row(id)?.state == "cancelled" && f.queue.records.allSatisfy { $0.state != "downloading" }
    }
    XCTAssertEqual(try f.store.records().first { $0.id == id }?.progress, 0.2)
  }

  func testCheckpointRecoversBeforeAuthWithoutTransferOrOverwrite() async throws {
    let f = try await DownloadFixture()
    defer { f.cleanUp() }
    let record = DownloadRecord(
      bvid: "BV1", title: "Saved", state: "interrupted",
      options: DownloadOptions(cid: 1, content: .audio, directory: f.root.path))
    try f.store.save(record)
    f.queue.records = try f.store.records()
    let completion = f.root.appendingPathComponent("Completion")
    try FileManager.default.createDirectory(at: completion, withIntermediateDirectories: true)
    let staged = f.root.appendingPathComponent("staged")
    let bytes = Data("local fixture".utf8)
    try bytes.write(to: staged)
    let output = try await DownloadCompletion.publish(
      staged: staged, to: f.root.appendingPathComponent("saved"),
      checkpoint: completion.appendingPathComponent(record.id + ".json"))
    let folder = f.root.appendingPathComponent("Transfers/\(record.id)")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    try bytes.write(to: folder.appendingPathComponent("audio.m4a.resume.json"))
    _ = await f.service.beginLogin()
    f.queue.retry(record)
    try await eventually { f.row(record.id)?.state == "complete" }
    let saved = try XCTUnwrap(f.store.records().first)
    XCTAssertEqual(saved.output, output.path)
    XCTAssertEqual(saved.progress, 1)
    XCTAssertTrue(saved.error.contains("恢复"))
    XCTAssertFalse(FileManager.default.fileExists(atPath: folder.path))
    XCTAssertEqual(try Data(contentsOf: output), bytes)
    let requests = await f.transport.requests
    XCTAssertEqual(requests, 0)
    XCTAssertTrue(f.transfers.starts.isEmpty)
  }

  func testExistingOutputsFailBeforeMetadataOrTransferAndRetryAfterMovingThem() async throws {
    let f = try await DownloadFixture()
    defer { f.cleanUp() }
    let choices: [(DownloadContent, String)] = [
      (.video, "mp4"), (.audio, "m4a"), (.danmaku, "xml"),
    ]
    let original = Data("original".utf8)
    for (kind, ext) in choices {
      try original.write(to: f.root.appendingPathComponent("BV1-1.\(ext)"))
      f.queue.launch([("BV1", "Item", DownloadOptions(cid: 1, content: kind))], directory: f.root)
    }
    try await eventually { f.queue.records.allSatisfy { $0.state == "failed" } }
    XCTAssertEqual(f.queue.records.count, 3)
    XCTAssertTrue(
      f.queue.records.allSatisfy { $0.error == DownloadFailure.outputExists.localizedDescription })
    let requests = await f.transport.requests
    XCTAssertEqual(requests, 0)
    XCTAssertTrue(f.transfers.starts.isEmpty)
    for (_, ext) in choices {
      let file = f.root.appendingPathComponent("BV1-1.\(ext)")
      XCTAssertEqual(try Data(contentsOf: file), original)
      try FileManager.default.moveItem(at: file, to: file.appendingPathExtension("kept"))
    }
    let record = try XCTUnwrap(f.queue.records.first { $0.options?.content == .video })
    f.queue.retry(record)
    try await eventually { f.transfers.starts == [record.id] }
    f.queue.cancel(record.id)
    try await eventually { f.row(record.id)?.state == "cancelled" }
  }

  func testDuplicateDestinationsCannotRunConcurrentTransfers() async throws {
    let f = try await DownloadFixture()
    defer { f.cleanUp() }
    _ = try f.launch([1, 1])
    try await eventually {
      f.transfers.starts.count == 1 && f.queue.records.contains { $0.state == "failed" }
    }
    let failed = try XCTUnwrap(f.queue.records.first { $0.state == "failed" })
    XCTAssertNotEqual(failed.id, f.transfers.starts.first)
    XCTAssertTrue(failed.error.contains("已有任务"))
    f.queue.cancelAll()
    try await eventually { f.queue.records.contains { $0.state == "cancelled" } }
    f.queue.retry(failed)
    try await eventually { f.transfers.starts.count == 2 }
    XCTAssertEqual(f.transfers.starts.last, failed.id)
    f.queue.cancelAll()
    try await eventually { f.row(failed.id)?.state == "cancelled" }
  }

  func testReservationFollowsDirectoryAliasesAndVolumeCaseRules() async throws {
    let f = try await DownloadFixture()
    defer { f.cleanUp() }
    let folder = f.root.appendingPathComponent("items", isDirectory: true)
    let alias = f.root.appendingPathComponent("alias", isDirectory: true)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: folder)
    let first = try await DownloadCompletion.checkDestination(
      folder.appendingPathComponent("BV1-1.mp4"))
    let linked = try await DownloadCompletion.checkDestination(
      alias.appendingPathComponent("BV1-1.mp4"))
    let lowercase = try await DownloadCompletion.checkDestination(
      folder.appendingPathComponent("bv1-1.mp4"))
    let next = try await DownloadCompletion.checkDestination(
      folder.appendingPathComponent("BV1-2.mp4"))
    XCTAssertEqual(first, linked)
    XCTAssertNotEqual(first, next)
    let rules = try folder.resourceValues(forKeys: [.volumeSupportsCaseSensitiveNamesKey])
    XCTAssertEqual(first == lowercase, rules.volumeSupportsCaseSensitiveNames == false)
  }

  func testConflictRetainsStreamsAndRetryCleansUpBeforeDanmakuFailure() async throws {
    let f = try await DownloadFixture()
    defer { f.cleanUp() }
    let bytes = Data("stream".utf8)
    let output = f.root.appendingPathComponent("BV1-1.mp4")
    let existing = Data("existing".utf8)
    var firstMerge = true
    let queue = DownloadCoordinator(
      service: f.service, store: f.store, fixtures: false, support: f.root,
      transfer: { _, destination, _, _ in
        try bytes.write(to: destination)
        try bytes.write(to: destination.appendingPathExtension("resume.json"))
        return destination
      },
      merge: { video, audio, staged in
        // The destination appeared after the successful preflight.
        if firstMerge {
          firstMerge = false
          try existing.write(to: output, options: .withoutOverwriting)
        }
        try (Data(contentsOf: video) + Data(contentsOf: audio)).write(to: staged)
      }, report: { XCTFail($0) })
    defer { queue.cancelAll() }
    queue.launch(
      [("BV1", "Item", DownloadOptions(cid: 1, content: .video, includeDanmaku: true))],
      directory: f.root)
    try await eventually { queue.records.first?.state == "failed" }
    let failed = try XCTUnwrap(queue.records.first)
    XCTAssertEqual(failed.error, DownloadFailure.outputExists.localizedDescription)
    XCTAssertEqual(try Data(contentsOf: output), existing)
    let folder = f.root.appendingPathComponent("Transfers/\(failed.id)")
    for name in ["video.m4s", "audio.m4s", "video.m4s.resume.json", "audio.m4s.resume.json"] {
      XCTAssertEqual(try Data(contentsOf: folder.appendingPathComponent(name)), bytes)
    }
    try FileManager.default.moveItem(at: output, to: f.root.appendingPathComponent("kept"))
    queue.retry(failed)
    try await eventually { queue.records.first?.state == "complete" }
    let saved = try XCTUnwrap(f.store.records().first)
    XCTAssertTrue(saved.error.contains("媒体已保存"))
    XCTAssertEqual(saved.progress, 1)
    XCTAssertFalse(FileManager.default.fileExists(atPath: folder.path))
    XCTAssertEqual(try Data(contentsOf: output), bytes + bytes)
    let recovered = try await DownloadCompletion.recover(
      checkpoint: f.root.appendingPathComponent("Completion/\(saved.id).json"))
    XCTAssertEqual(recovered?.path, saved.output)
  }

  func testConfirmedRemovalOnlyDiscardsTheStoppedTasksPrivateFiles() async throws {
    let f = try await DownloadFixture()
    defer { f.cleanUp() }
    let saved = f.root.appendingPathComponent("saved.mp4")
    let bytes = Data("keep".utf8)
    try bytes.write(to: saved)
    let stopped = DownloadRecord(
      bvid: "BV1", title: "Item", state: "failed", output: saved.path,
      options: DownloadOptions(cid: 1, content: .video, directory: f.root.path))
    let other = DownloadRecord(bvid: "BV2", title: "Other", state: "complete")
    try f.store.saveBatch([stopped, other])
    f.queue.records = try f.store.records()
    let folder = f.root.appendingPathComponent("Transfers/\(stopped.id)")
    let checkpoint = f.root.appendingPathComponent("Completion/\(stopped.id).json")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(
      at: checkpoint.deletingLastPathComponent(), withIntermediateDirectories: true)
    let files = ["audio.m4s", "video.m4s.resume.json", "output.mp4"].map {
      folder.appendingPathComponent($0)
    }
    let unknown = folder.appendingPathComponent("keep.txt")
    let link = folder.appendingPathComponent("video.m4s")
    try FileManager.default.createSymbolicLink(at: link, withDestinationURL: saved)
    for file in files + [checkpoint, unknown] { try bytes.write(to: file) }
    await f.queue.removeStopped(other.id)
    await f.queue.removeStopped(stopped.id)
    XCTAssertEqual(f.queue.records.map(\.id), [other.id])
    XCTAssertEqual(try f.store.records().map(\.id), [other.id])
    for file in files + [checkpoint] {
      XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
    }
    for file in [saved, unknown, link] { XCTAssertEqual(try Data(contentsOf: file), bytes) }
    XCTAssertTrue(try link.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink == true)
  }

  func testRemovalRefusesLiveAndCompletedAttemptsEvenAfterAStaleConfirmation() async throws {
    let f = try await DownloadFixture()
    defer { f.cleanUp() }
    let id = try XCTUnwrap(f.launch([8]).first)
    try await eventually { f.transfers.starts == [id] }
    await f.queue.removeStopped(id)
    XCTAssertEqual(f.row(id)?.state, "downloading")
    f.queue.cancel(id)
    try await eventually { f.row(id)?.state == "cancelled" }
    var attempted = try XCTUnwrap(f.row(id))
    for state in ["queued", "downloading", "merging", "complete"] {
      attempted.state = state
      try f.store.save(attempted)
      XCTAssertThrowsError(try f.store.removeStopped(id: id))
      XCTAssertEqual(try f.store.records().first?.state, state)
    }
  }

  func testDisconnectedDestinationKeepsRemovalRetryableUntilItReturns() async throws {
    let f = try await DownloadFixture()
    defer { f.cleanUp() }
    let missing = f.root.appendingPathComponent("disconnected")
    let plan = DownloadOptions(cid: 1, content: .audio, directory: missing.path)
    let transfer = DownloadRecord(bvid: "BV1", title: "Clip", state: "cancelled", options: plan)
    let empty = DownloadRecord(bvid: "BV2", title: "Other", state: "failed", options: plan)
    try f.store.saveBatch([transfer, empty])
    var messages: [String] = []
    let queue = DownloadCoordinator(
      service: f.service, store: f.store, records: try f.store.records(), fixtures: false,
      support: f.root, report: { messages.append($0) })
    let folder = f.root.appendingPathComponent("Transfers/\(transfer.id)")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let track = folder.appendingPathComponent("audio.m4a")
    let bytes = Data("pending".utf8)
    try bytes.write(to: track)
    await queue.removeStopped(empty.id)
    XCTAssertTrue(messages.isEmpty)
    await queue.removeStopped(transfer.id)
    XCTAssertEqual(messages.count, 1)
    XCTAssertEqual(try Data(contentsOf: track), bytes)
    XCTAssertEqual(queue.records.map(\.id), [transfer.id])
    XCTAssertEqual(try f.store.records().map(\.id), [transfer.id])
    try FileManager.default.createDirectory(at: missing, withIntermediateDirectories: true)
    await queue.removeStopped(transfer.id)
    XCTAssertEqual(messages.count, 1)
    XCTAssertTrue(queue.records.isEmpty)
    XCTAssertTrue(try f.store.records().isEmpty)
    XCTAssertFalse(FileManager.default.fileExists(atPath: track.path))
  }

  func testMergeArtifactNameRequiresACompleteTerminatedDirectoryRecord() throws {
    let name = ".merge-\(UUID().uuidString).mp4"
    let offset = try XCTUnwrap(MemoryLayout<dirent>.offset(of: \.d_name))
    var entry = dirent()
    entry.d_namlen = UInt16(name.utf8.count)
    withUnsafeMutableBytes(of: &entry.d_name) { $0.copyBytes(from: name.utf8) }
    entry.d_reclen = UInt16(offset + name.utf8.count + 1)
    XCTAssertEqual(DownloadCoordinator.mergeArtifactName(&entry), name)
    entry.d_reclen -= 1
    XCTAssertNil(DownloadCoordinator.mergeArtifactName(&entry))
    entry.d_reclen += 1
    withUnsafeMutableBytes(of: &entry.d_name) { $0[name.utf8.count] = 0x41 }
    XCTAssertNil(DownloadCoordinator.mergeArtifactName(&entry))
  }

  func testInterruptedFFmpegFilesAreCleanedOnlyInThisVideosPrivateFolder() async throws {
    let f = try await DownloadFixture()
    defer { f.cleanUp() }
    let fm = FileManager.default
    let keep = Data("untouched".utf8)
    for recovery in [false, true] {
      let id = UUID().uuidString
      let folder = f.root.appendingPathComponent("Transfers/\(id)")
      let neighbor = f.root.appendingPathComponent("Transfers/\(UUID().uuidString)")
      let nested = folder.appendingPathComponent(".merge-\(UUID().uuidString).mp4")
      try fm.createDirectory(at: neighbor, withIntermediateDirectories: true)
      try fm.createDirectory(at: nested, withIntermediateDirectories: true)
      let filename = ".merge-\(UUID().uuidString).mp4"
      let leftover = folder.appendingPathComponent(filename)
      let another = neighbor.appendingPathComponent(filename)
      let link = folder.appendingPathComponent(".merge-\(UUID().uuidString).mp4")
      let kept = [
        another, nested.appendingPathComponent(filename),
        folder.appendingPathComponent(".merge-custom.mp4"),
        folder.appendingPathComponent("\(filename).backup"),
        folder.appendingPathComponent(".merge-00000000-0000-0000-0000-00000000000Z.mp4"),
      ]
      for file in kept + [leftover] { try keep.write(to: file) }
      try fm.createSymbolicLink(at: link, withDestinationURL: another)
      if recovery {
        try await recoverVideo(f, id: id, output: f.root.appendingPathComponent("recovered.mp4"))
      } else {
        let stopped = DownloadRecord(
          id: id, bvid: "BV1", title: "Item", state: "interrupted",
          options: DownloadOptions(cid: 1, content: .video, directory: f.root.path))
        try f.store.save(stopped)
        f.queue.records = try f.store.records()
        await f.queue.removeStopped(id)
      }
      XCTAssertFalse(fm.fileExists(atPath: leftover.path))
      for file in kept { XCTAssertEqual(try Data(contentsOf: file), keep) }
      XCTAssertEqual(try fm.destinationOfSymbolicLink(atPath: link.path), another.path)
    }
  }

  func testRemovalNeverTraversesLinksOrClearsTheChosenDestination() async throws {
    let f = try await DownloadFixture()
    defer { f.cleanUp() }
    for linked in [true, false] {
      let id = UUID().uuidString
      let task = f.root.appendingPathComponent("Transfers/\(id)")
      let chosen = linked ? f.root.appendingPathComponent("outside") : task
      try FileManager.default.createDirectory(at: chosen, withIntermediateDirectories: true)
      if linked {
        try FileManager.default.createDirectory(
          at: task.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: task, withDestinationURL: chosen)
      }
      let output = chosen.appendingPathComponent("output.mp4")
      let bytes = Data("untouched".utf8)
      try bytes.write(to: output)
      let record = DownloadRecord(
        id: id, bvid: "BV2", title: "Test", state: "interrupted",
        options: DownloadOptions(cid: 2, content: .video, directory: chosen.path))
      try f.store.save(record)
      f.queue.records = try f.store.records()
      await f.queue.removeStopped(id)
      XCTAssertTrue(try f.store.records().isEmpty)
      XCTAssertEqual(try Data(contentsOf: output), bytes)
    }
  }

  func testCorruptCheckpointWithOldOutputDoesNotCompleteOrDiscardPartials() async throws {
    let f = try await DownloadFixture()
    defer { f.cleanUp() }
    let output = f.root.appendingPathComponent("old.mp4")
    let record = DownloadRecord(
      bvid: "BV1", title: "Interrupted", state: "interrupted", output: output.path,
      options: DownloadOptions(cid: 1, content: .video, directory: f.root.path))
    let folder = f.root.appendingPathComponent("Transfers/\(record.id)")
    let completion = f.root.appendingPathComponent("Completion")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: completion, withIntermediateDirectories: true)
    let bytes = Data("partial".utf8)
    let files = [
      output, completion.appendingPathComponent(record.id + ".json"),
      folder.appendingPathComponent("video.m4s"),
      folder.appendingPathComponent("video.m4s.resume.json"),
    ]
    for file in files { try bytes.write(to: file) }
    f.queue.retry(record)
    try await eventually { f.row(record.id)?.state == "failed" }
    XCTAssertEqual(
      f.row(record.id)?.error, DownloadCompletionFailure.invalidCheckpoint.localizedDescription)
    for file in files { XCTAssertEqual(try Data(contentsOf: file), bytes) }
    let requests = await f.transport.requests
    XCTAssertEqual(requests, 0)
  }

  private func recoverVideo(_ f: DownloadFixture, id: String, output: URL) async throws {
    let completion = f.root.appendingPathComponent("Completion")
    try FileManager.default.createDirectory(at: completion, withIntermediateDirectories: true)
    let staged = f.root.appendingPathComponent("staged")
    let bytes = Data("artifact".utf8)
    try bytes.write(to: staged)
    let checkpoint = completion.appendingPathComponent(id + ".json")
    _ = try await DownloadCompletion.publish(staged: staged, to: output, checkpoint: checkpoint)
    let record = DownloadRecord(
      id: id, bvid: "BV1", title: "Saved", state: "interrupted",
      options: DownloadOptions(cid: 1, content: .video, directory: f.root.path))
    f.queue.retry(record)
    try await eventually { f.row(id)?.state == "complete" }
    XCTAssertEqual(try Data(contentsOf: output), bytes)
    let recovered = try await DownloadCompletion.recover(checkpoint: checkpoint)
    XCTAssertEqual(recovered?.path, output.standardizedFileURL.path)
  }

  func testRecoveryOnlyUnlinksKnownRegularFilesInItsOwnTask() async throws {
    let f = try await DownloadFixture()
    defer { f.cleanUp() }
    let fm = FileManager.default
    let id = UUID().uuidString
    let folder = f.root.appendingPathComponent("Transfers/\(id)")
    let neighbor = f.root.appendingPathComponent("Transfers/\(UUID().uuidString)")
    let nested = folder.appendingPathComponent("audio.m4s.resume.json")
    try fm.createDirectory(at: nested, withIntermediateDirectories: true)
    try fm.createDirectory(at: neighbor, withIntermediateDirectories: true)
    let target = neighbor.appendingPathComponent("video.m4s")
    let link = folder.appendingPathComponent("audio.m4s")
    try fm.createSymbolicLink(at: link, withDestinationURL: target)
    let kept = [
      target, nested.appendingPathComponent("private"), folder.appendingPathComponent("notes"),
    ]
    let stream = folder.appendingPathComponent("video.m4s")
    let sidecar = stream.appendingPathExtension("resume.json")
    let bytes = Data("fixture".utf8)
    for file in kept + [stream, sidecar] { try bytes.write(to: file) }
    try await recoverVideo(f, id: id, output: f.root.appendingPathComponent("saved.mp4"))
    XCTAssertFalse(fm.fileExists(atPath: stream.path))
    XCTAssertFalse(fm.fileExists(atPath: sidecar.path))
    for file in kept { XCTAssertEqual(try Data(contentsOf: file), bytes) }
    XCTAssertEqual(try fm.destinationOfSymbolicLink(atPath: link.path), target.path)
  }

  func testRecoverySkipsLinkedDirectoriesLegacyIDsAndArtifactFolder() async throws {
    let f = try await DownloadFixture()
    defer { f.cleanUp() }
    let fm = FileManager.default
    let transfers = f.root.appendingPathComponent("Transfers")
    let real = f.root.appendingPathComponent("other")
    try fm.createDirectory(at: real, withIntermediateDirectories: true)
    try fm.createDirectory(at: transfers, withIntermediateDirectories: true)
    let linked = UUID().uuidString
    try fm.createSymbolicLink(
      at: transfers.appendingPathComponent(linked), withDestinationURL: real)
    let bytes = Data("keep".utf8)
    let target = real.appendingPathComponent("video.m4s")
    try bytes.write(to: target)
    try await recoverVideo(f, id: linked, output: f.root.appendingPathComponent("linked.mp4"))
    XCTAssertEqual(try Data(contentsOf: target), bytes)
    for id in ["legacy", UUID().uuidString] {
      let folder = transfers.appendingPathComponent(id)
      try fm.createDirectory(at: folder, withIntermediateDirectories: true)
      let file = folder.appendingPathComponent("audio.m4s")
      try bytes.write(to: file)
      let output =
        id == "legacy"
        ? f.root.appendingPathComponent("old.mp4") : folder.appendingPathComponent("video.m4s")
      try await recoverVideo(f, id: id, output: output)
      XCTAssertEqual(try Data(contentsOf: file), bytes)
    }
    try fm.moveItem(at: transfers, to: f.root.appendingPathComponent("saved-transfers"))
    try fm.createSymbolicLink(at: transfers, withDestinationURL: real)
    let id = UUID().uuidString
    let folder = real.appendingPathComponent(id)
    try fm.createDirectory(at: folder, withIntermediateDirectories: true)
    let stream = folder.appendingPathComponent("video.m4s")
    try bytes.write(to: stream)
    try await recoverVideo(f, id: id, output: f.root.appendingPathComponent("redirected.mp4"))
    XCTAssertEqual(try Data(contentsOf: stream), bytes)
  }
}
