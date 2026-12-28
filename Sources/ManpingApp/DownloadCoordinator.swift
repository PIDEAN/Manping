import AppKit
import Darwin
import ManpingCore
import SwiftUI

/// The download queue: saved records, running transfers and their identities. Moved out of
/// AppModel, which still decides what to download from the playing video or episode.
@MainActor final class DownloadCoordinator: ObservableObject {
  @Published var records: [DownloadRecord] = []
  private let service: BiliService
  private let store: DownloadStore?
  private let fixtures: Bool
  private let support: URL
  typealias Transfer = @Sendable (URLRequest, URL, String?, @escaping @Sendable (Double) -> Void) async throws -> URL
  private let transfer: Transfer
  typealias Merge = @MainActor (URL, URL, URL) async throws -> Void
  private let merge: Merge
  /// Shows a failure the way the app shows its other errors.
  private let report: (String) -> Void
  private struct Attempt {
    let task: Task<Void, Never>
    var identity: AuthSnapshot?
    let gate: DownloadProgressGate
  }
  private var active: [String: Attempt] = [:]
  /// Never fetch two large tracks concurrently for the same final file.
  private var destinations: [String: DownloadCompletion.Destination] = [:]
  private var admission = DownloadAdmission()
  /// Records waiting for a slot, by id.
  private var waiting: [String: DownloadRecord] = [:]
  /// The login last reported by the identity observer, readable in the same step that queues a
  /// record. nil until the first report.
  private var identity: AuthSnapshot?
  /// The login each waiting record was queued under. A record released from the queue never runs
  /// for another account, and one without a binding is not started at all.
  private var bindings: [String: AuthSnapshot] = [:]

  init(service: BiliService, store: DownloadStore?, records: [DownloadRecord] = [], fixtures: Bool,
    support: URL = AppModel.support,
    transfer: @escaping Transfer = { request, destination, identity, progress in
      try await DownloadWorker.resumeTransfer(request: request, to: destination, identity: identity, progress: progress)
    },
    merge: @escaping Merge = { video, audio, output in
      try await DownloadWorker.merge(
        video: video, audio: audio, output: output, ffmpeg: AppModel.ffmpeg)
    },
    report: @escaping (String) -> Void) {
    self.merge = merge
    self.support = support; self.transfer = transfer
    self.service = service; self.store = store; self.records = records; self.fixtures = fixtures; self.report = report
  }

  /// Saves and starts one task per choice, all into `directory`.
  func launch(_ choices: [(source: String, title: String, options: DownloadOptions)], directory: URL) {
    guard let store else { report("没有可下载的分集。"); return }
    var saved = choices.map { source, title, options in
      var choice = options
      choice.directory = directory.path
      return DownloadRecord(bvid: source, title: title, options: choice)
    }
    do { try store.saveBatch(saved) } catch {
      guard saved.count > 1 else { report(error.localizedDescription); return }
      // Preserve the previous best-effort behaviour for individually unsavable entries.
      saved = saved.filter { record in
        do { try store.save(record); return true }
        catch { report(error.localizedDescription); return false }
      }
    }
    guard !saved.isEmpty else { return }
    records.insert(contentsOf: saved.reversed(), at: 0)
    for record in saved { run(record) }
  }
  var canSave: Bool { store != nil }
  /// Logout and quitting stop every transfer.
  func cancelAll() {
    for attempt in active.values { attempt.task.cancel() }
    for id in Array(waiting.keys) { cancelWaiting(id) }
  }
  /// Transfers queued or started under another login stop when the identity changes.
  func cancel(notMatching snapshot: AuthSnapshot) {
    identity = snapshot
    // An unbound task still reading its checkpoint cannot prove it belongs to this login.
    for attempt in active.values where attempt.identity?.sameIdentity(as: snapshot) != true {
      attempt.task.cancel()
    }
    for id in Array(waiting.keys) where !(bindings[id]?.sameIdentity(as: snapshot) ?? false) { cancelWaiting(id) }
  }
  func retry(_ record: DownloadRecord) {
    guard !fixtures, !admission.contains(record.id), record.state != "complete" else { return }
    guard record.options != nil else { report("旧任务缺少分集与画质信息，请从播放页重新建立任务。"); return }
    run(record)
  }
  /// Only an explicit confirmation discards resume data. A normal cancellation is resumable.
  func removeStopped(_ id: String) async {
    guard !fixtures, !admission.contains(id), let store,
      let record = records.first(where: { $0.id == id }),
      ["cancelled", "failed", "interrupted"].contains(record.state)
    else { return }
    // Keep the row available for another removal attempt if the destination is offline.
    // Without its identity the cleanup below cannot rule out an alias of Transfers.
    let ready = await canCheckRemovalFolders(for: record)
    guard !Task.isCancelled, !admission.contains(id),
      let current = records.first(where: { $0.id == id }),
      current.state == record.state, current.options == record.options, current.output == record.output
    else { return }
    guard ready else {
      report("无法核对保存位置，任务和临时文件已保留。请连接存储设备或恢复原目录后再移除。")
      return
    }
    do { try store.removeStopped(id: id) }
    catch { report(error.localizedDescription); return }
    records.removeAll { $0.id == id }
    await discardTransfers(for: record, output: nil)
  }
  private func checkIdentity(_ snapshot: AuthSnapshot) async throws {
    try Task.checkCancellation()
    let current = await service.authSnapshot()
    try Task.checkCancellation()
    guard current.epoch == snapshot.epoch, current.identityRevision == snapshot.identityRevision else { throw CancellationError() }
  }
  /// Starts the record, or queues it while `DownloadAdmission.defaultLimit` others are running.
  private func run(_ record: DownloadRecord) {
    guard record.options != nil, store != nil, !admission.contains(record.id) else { return }
    if admission.enqueue(record.id) { start(record, queuedUnder: identity); return }
    var queued = record
    if queued.state != "queued" || !queued.error.isEmpty {
      // A retried task that has to wait reads as waiting, not as its earlier failure.
      queued.state = "queued"; queued.error = ""
      publish(queued)
    }
    waiting[record.id] = queued
    bindings[record.id] = identity
  }
  private func cancelWaiting(_ id: String) {
    guard var record = waiting.removeValue(forKey: id) else { return }
    bindings[id] = nil
    startWaiting(admission.remove(id))
    record.state = "cancelled"
    publish(record)
  }
  private func startWaiting(_ ids: [String]) {
    for id in ids {
      // A missing record cannot start; give its slot to the next one.
      let record = waiting.removeValue(forKey: id), binding = bindings.removeValue(forKey: id)
      if let record, let binding {
        start(record, queuedUnder: binding)
      } else {
        // Nothing to start, or nothing that says whose download it is: give the slot away.
        if var record { record.state = "cancelled"; publish(record) }
        startWaiting(admission.remove(id))
      }
    }
  }
  /// Saves the record; when the store fails, the list still shows the new state.
  private func publish(_ record: DownloadRecord) {
    do { try update(record) } catch { display(record) }
  }
  private func reserve(_ output: URL, for id: String, under snapshot: AuthSnapshot) async throws {
    try Task.checkCancellation()
    let destination = try await DownloadCompletion.checkDestination(output)
    guard !destinations.values.contains(destination) else {
      throw BiliError.invalidResponse("已有任务正在下载到同一文件。")
    }
    destinations[id] = destination
    try await checkIdentity(snapshot)
  }

  private func start(_ record: DownloadRecord, queuedUnder binding: AuthSnapshot?) {
    guard let options = record.options, store != nil else { startWaiting(admission.remove(record.id)); return }
    let gate = DownloadProgressGate()
    let task = Task {
      var current = record
      // A retried record can carry an old output path even when verification fails.
      var completed = false
      let temporary = support.appendingPathComponent("Transfers").appendingPathComponent(record.id)
      let checkpoint = support.appendingPathComponent("Completion").appendingPathComponent(record.id + ".json")
      defer {
        destinations[record.id] = nil
        active[record.id] = nil
        startWaiting(admission.remove(record.id))
      }
      do {
        if let recovered = try await DownloadCompletion.recover(checkpoint: checkpoint) {
          completed = true
          await discardTransfers(for: record, output: recovered)
          current.state = "complete"; current.progress = 1; current.output = recovered.path
          current.error = "已从完成记录恢复媒体；如需要附加弹幕，请单独导出。"
          try update(current); return
        }
        let snapshot = await service.authSnapshot()
        // The service can change before its identity observer runs, even with a free slot.
        if let binding, !binding.sameIdentity(as: snapshot) { throw CancellationError() }
        try Task.checkCancellation()
        active[record.id]?.identity = snapshot
        let directory = try await DownloadCompletion.prepareDirectory(
          URL(fileURLWithPath: options.directory, isDirectory: true))
        let stem = record.bvid + "-" + String(options.cid ?? 0)
        let knownExtension: String? =
          switch options.content {
          case .video: "mp4"
          case .audio: "m4a"
          case .danmaku: "xml"
          case .cover, .subtitle: nil
          }
        var output = directory.appendingPathComponent(stem)
        if let knownExtension {
          output.appendPathExtension(knownExtension)
          try await reserve(output, for: record.id, under: snapshot)
        }
        try Task.checkCancellation()
        try FileManager.default.createDirectory(at: temporary, withIntermediateDirectories: true)
        do { try FileManager.default.createDirectory(at: checkpoint.deletingLastPathComponent(), withIntermediateDirectories: true) }
        catch { throw DownloadFailure.disk(operation: "创建完成记录目录", code: (error as NSError).code) }
        // Only this attempt's validated transfer knows how many bytes can be resumed.
        current.state = "downloading"; current.progress = 0; current.error = ""; try update(current)
        let video: Video
        let manifest: PlaybackManifest?
        if let episodeID = options.episodeID {
          let details = try await service.pgcDetails(PGCSelection(episodeID: episodeID), expectedIdentity: snapshot)
          guard let episode = details.episodes.first(where: { $0.id == episodeID }), episode.cid == options.cid else { throw BiliError.invalidResponse("剧集信息已改变，请重新创建任务。") }
          video = Video(bvid: episode.bvid, title: episode.title, cover: episode.cover, cid: episode.cid, aid: episode.aid)
          manifest = [.video, .audio].contains(options.content) ? try await service.pgcPlayback(episode, quality: options.quality, expectedIdentity: snapshot) : nil
        } else {
          let detail = try await service.detail(record.bvid, expectedIdentity: snapshot)
          video = Video(bvid: detail.bvid, title: detail.title, cover: detail.cover, cid: options.cid ?? detail.cid, aid: detail.aid)
          manifest = [.video, .audio].contains(options.content) ? try await service.playback(video, quality: options.quality, expectedIdentity: snapshot) : nil
        }
        try await checkIdentity(snapshot)
        switch options.content {
        case .video:
          guard let manifest else { throw BiliError.invalidResponse("没有播放地址") }
          let codec: PlaybackCodec = options.codec == .avc ? .h264 : options.codec == .hevc ? .hevc : .av1
          let preferences = PlaybackPreferences(codec: codec, quality: options.quality)
          let choice = try PlaybackSelector.select(manifest, preferences: preferences, supportsHardware: { _ in true })
          let audio = choice.audioURL
          let vFile = try await transfer(service.request(choice.videoURL), temporary.appendingPathComponent("video.m4s"),
            "aid:\(video.aid ?? 0):cid:\(video.cid ?? 0):video:\(choice.video.quality):codec:\(choice.video.codecID):bw:\(choice.video.bandwidth)",
            progressHandler(record.id, gate: gate, weight: 0.8))
          try await checkIdentity(snapshot)
          let aFile = try await transfer(service.request(audio), temporary.appendingPathComponent("audio.m4s"),
            "aid:\(video.aid ?? 0):cid:\(video.cid ?? 0):audio:\(choice.audio.quality):codec:\(choice.audio.codecID):bw:\(choice.audio.bandwidth)",
            progressHandler(record.id, gate: gate, offset: 0.8, weight: 0.15))
          try await checkIdentity(snapshot); current.state = "merging"; current.progress = 0.95; try update(current)
          let staged = temporary.appendingPathComponent("output.mp4")
          if FileManager.default.fileExists(atPath: staged.path) { try FileManager.default.removeItem(at: staged) }
          try await merge(vFile, aFile, staged)
          try await checkIdentity(snapshot)
          output = try await DownloadCompletion.publish(staged: staged, to: output, checkpoint: checkpoint)
        case .audio:
          guard let audio = manifest?.audio.first else { throw BiliError.invalidResponse("没有可下载的音频。") }
          let file = try await transfer(service.request(audio.url), temporary.appendingPathComponent("audio.m4a"),
            "aid:\(video.aid ?? 0):cid:\(video.cid ?? 0):audio:\(audio.quality):codec:\(audio.codecID):bw:\(audio.bandwidth)",
            progressHandler(record.id, gate: gate))
          try await checkIdentity(snapshot)
          output = try await DownloadCompletion.publish(staged: file, to: output, checkpoint: checkpoint)
        case .cover:
          guard let cover = video.cover else { throw BiliError.invalidResponse("没有可下载的封面。") }
          output = directory.appendingPathComponent(stem + "." + (["png", "jpeg", "jpg", "webp", "avif"].contains(cover.pathExtension.lowercased()) ? cover.pathExtension.lowercased() : "jpg"))
          try await reserve(output, for: record.id, under: snapshot)
          let file = try await transfer(service.request(ImageCache.secured(cover)), temporary.appendingPathComponent("cover"), nil, { _ in })
          try await checkIdentity(snapshot)
          output = try await DownloadCompletion.publish(staged: file, to: output, checkpoint: checkpoint)
        case .danmaku:
          guard let cid = video.cid else { throw BiliError.invalidResponse("没有弹幕标识") }
          let xml = try await service.exportDanmakuXML(cid: cid, expectedIdentity: snapshot)
          let staged = temporary.appendingPathComponent("danmaku.xml")
          try xml.write(to: staged, options: .atomic)
          try await checkIdentity(snapshot)
          output = try await DownloadCompletion.publish(staged: staged, to: output, checkpoint: checkpoint)
        case .subtitle:
          guard let aid = video.aid, let cid = video.cid else { throw BiliError.invalidResponse("没有字幕媒体标识") }
          let tracks = DownloadSubtitleTrack.filtered(try await service.downloadSubtitleTracks(aid: aid, cid: cid, expectedIdentity: snapshot), filterAI: options.filterAISubtitle)
          guard let track = tracks.first(where: { $0.id == options.subtitleID }) ?? tracks.first(where: { $0.language == options.subtitleLanguage }) else {
            throw BiliError.invalidResponse("所选字幕已不可用，请重新选择字幕。")
          }
          let language = track.language.range(of: "^[A-Za-z0-9-]{1,32}$", options: .regularExpression) != nil ? track.language : "subtitle"
          output = directory.appendingPathComponent(stem + "-" + language + ".srt")
          try await reserve(output, for: record.id, under: snapshot)
          let cues = try await service.downloadSubtitleCues(track: track, expectedIdentity: snapshot)
          let staged = temporary.appendingPathComponent("subtitle.srt")
          try DownloadExport.subtitleSRT(cues).write(to: staged, options: .atomic)
          try await checkIdentity(snapshot)
          output = try await DownloadCompletion.publish(staged: staged, to: output, checkpoint: checkpoint)
        }
        completed = true
        current.output = output.path
        await discardTransfers(for: record, output: output)
        if options.content == .video, options.includeDanmaku, let cid = video.cid {
          let xml = try await service.exportDanmakuXML(cid: cid, expectedIdentity: snapshot)
          try await checkIdentity(snapshot)
          try DownloadExport.write(xml, to: directory.appendingPathComponent(stem + ".xml"))
        }
        current.state = "complete"; current.progress = 1; current.output = output.path; try update(current)
        if MacSettings.load(from: PerformanceEnvironment.defaults).bool(.openDownloadFolder) { NSWorkspace.shared.activateFileViewerSelecting([output]) }
      } catch {
        if completed {
          current.state = "complete"
          current.progress = 1
          current.error = "媒体已保存；附加导出或任务记录失败：" + error.localizedDescription
        } else {
          current.state = Task.isCancelled || error is CancellationError ? "cancelled" : "failed"
          if let displayed = records.first(where: { $0.id == current.id }) {
            current.progress = displayed.progress
          }
          current.error = current.state == "cancelled" ? "" : error.localizedDescription
        }
        do { try update(current) } catch {
          display(current)
          report("任务记录写入失败；恢复下载时会校验持久完成记录。")
        }
      }
    }
    // Install the binding before the task can suspend for checkpoint recovery or auth.
    active[record.id] = Attempt(task: task, identity: binding, gate: gate)
  }
  private func canCheckRemovalFolders(for record: DownloadRecord) async -> Bool {
    guard UUID(uuidString: record.id)?.uuidString == record.id, let options = record.options else {
      return true  // Legacy records have no managed paths to discard.
    }
    return await Task.detached(priority: .utility) { [support] in
      let task = support.appendingPathComponent("Transfers/\(record.id)")
      let checkpoint = support.appendingPathComponent("Completion/\(record.id).json")
      // An early conflict can leave just a database row. Removing it needs no external volume.
      func absent(_ file: URL) -> Bool {
        var info = stat()
        return lstat(file.path, &info) != 0 && errno == ENOENT
      }
      if absent(task) && absent(checkpoint) { return true }
      var paths = [options.directory]
      if !record.output.isEmpty {
        paths.append(URL(fileURLWithPath: record.output).deletingLastPathComponent().path)
      }
      return Set(paths).allSatisfy { path in
        var info = stat()
        return path.hasPrefix("/") && fstatat(AT_FDCWD, path, &info, 0) == 0
          && info.st_mode & S_IFMT == S_IFDIR
      }
    }.value
  }
  /// readdir returns variable-length records. Read only the name and its terminator,
  /// not the full d_name tuple declared in Darwin's maximum-size dirent.
  nonisolated static func mergeArtifactName(_ item: UnsafePointer<dirent>) -> String? {
    let count = Int(item.pointee.d_namlen)
    guard count == 47, let offset = MemoryLayout<dirent>.offset(of: \.d_name),
      offset + count < Int(item.pointee.d_reclen)
    else { return nil }
    let bytes = UnsafeRawPointer(item).advanced(by: offset)
    guard bytes.load(fromByteOffset: count, as: UInt8.self) == 0 else { return nil }
    let name = String(decoding: UnsafeRawBufferPointer(start: bytes, count: count), as: UTF8.self)
    guard name.hasPrefix(".merge-"), name.hasSuffix(".mp4"),
      let uuid = UUID(uuidString: String(name.dropFirst(7).dropLast(4))),
      name == ".merge-\(uuid.uuidString).mp4"
    else { return nil }
    return name
  }

  /// Finish cleanup even after cancellation, before this attempt gives up its queue slot.
  private func discardTransfers(for record: DownloadRecord, output: URL?) async {
    guard UUID(uuidString: record.id)?.uuidString == record.id, let options = record.options else {
      return
    }
    await Task.detached(priority: .utility) { [support] in
      let flags = O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC
      let root = open(support.path, flags)
      guard root >= 0 else { return }
      defer { close(root) }
      var protected = [options.directory]
      if let output { protected.append(output.deletingLastPathComponent().path) }
      if !record.output.isEmpty {
        protected.append(URL(fileURLWithPath: record.output).deletingLastPathComponent().path)
      }
      // The chosen destination may be inside the support directory, even via a symlink.
      func privateFolder(_ fd: Int32) -> stat? {
        var folder = stat()
        guard fstat(fd, &folder) == 0 else { return nil }
        for path in Set(protected) {
          var info = stat()
          guard path.hasPrefix("/"), fstatat(AT_FDCWD, path, &info, 0) == 0,
            info.st_dev != folder.st_dev || info.st_ino != folder.st_ino
          else { return nil }
        }
        return folder
      }
      func unlinkRegular(_ folder: Int32, _ name: String) {
        var file = stat()
        guard fstatat(folder, name, &file, AT_SYMLINK_NOFOLLOW) == 0,
          file.st_mode & S_IFMT == S_IFREG
        else { return }
        _ = unlinkat(folder, name, 0)
      }
      if output == nil {
        let completion = openat(root, "Completion", flags)
        if completion >= 0 {
          defer { close(completion) }
          if privateFolder(completion) != nil { unlinkRegular(completion, record.id + ".json") }
        }
      }

      let transfers = openat(root, "Transfers", flags)
      guard transfers >= 0 else { return }
      defer { close(transfers) }
      let task = openat(transfers, record.id, flags)
      guard task >= 0 else { return }
      defer { close(task) }
      guard let folder = privateFolder(task) else { return }
      // Publication consumes the staged file. A stopped task may still have it.
      // Never descend into a subdirectory or unlink the published output.
      var names: [String]
      let staged: String
      switch options.content {
      case .video:
        names = ["video.m4s", "audio.m4s", "video.m4s.resume.json", "audio.m4s.resume.json"]
        staged = "output.mp4"
        // A crash can bypass MergeProcess.run's defer. Inspect only the opened private
        // task directory and match its exact temporary format, never a general *.mp4.
        let scan = openat(task, ".", flags)
        if scan >= 0 {
          if let directory = fdopendir(scan) {
            defer { closedir(directory) }
            while let item = readdir(directory) {
              if let name = Self.mergeArtifactName(UnsafePointer(item)) { names.append(name) }
            }
          } else {
            close(scan)
          }
        }
      case .audio:
        names = ["audio.m4a.resume.json"]
        staged = "audio.m4a"
      case .cover:
        names = ["cover.resume.json"]
        staged = "cover"
      case .danmaku:
        names = []
        staged = "danmaku.xml"
      case .subtitle:
        names = []
        staged = "subtitle.srt"
      }
      if output == nil { names.append(staged) }
      for name in names { unlinkRegular(task, name) }
      var entry = stat()
      guard fstatat(transfers, record.id, &entry, AT_SYMLINK_NOFOLLOW) == 0,
        entry.st_dev == folder.st_dev, entry.st_ino == folder.st_ino
      else { return }
      _ = unlinkat(transfers, record.id, AT_REMOVEDIR)
    }.value
  }
  private func update(_ record: DownloadRecord) throws {
    try store?.save(record)
    display(record)
  }
  /// Other rows can have newer in-memory progress than their last persisted state.
  private func display(_ record: DownloadRecord) {
    if let index = records.firstIndex(where: { $0.id == record.id }) { records[index] = record }
    else { records.insert(record, at: 0) }
  }
  private func progressHandler(_ id: String, gate: DownloadProgressGate, offset: Double = 0,
    weight: Double = 1) -> @Sendable (Double) -> Void {
    { [weak self] fraction in
      let progress = offset + weight * fraction
      guard gate.admits(progress) else { return }
      Task { @MainActor in self?.updateProgress(id, progress, gate: gate) }
    }
  }
  /// Progress callbacks arrive per network packet and are thinned before they hop here; publish at
  /// most every half percent so a running download does not re-render the whole app (and close
  /// menus) hundreds of times a second.
  private func updateProgress(_ id: String, _ progress: Double, gate: DownloadProgressGate) {
    // A delayed callback can outlive cancellation and even a retry of the same record.
    guard let attempt = active[id], attempt.gate === gate, !attempt.task.isCancelled else { return }
    if let index = records.firstIndex(where: { $0.id == id && $0.state == "downloading" }),
      progress - records[index].progress >= 0.005 || progress >= 1 {
      records[index].progress = progress
    }
  }
  func cancel(_ id: String) { if let attempt = active[id] { attempt.task.cancel() } else { cancelWaiting(id) } }
}
