import AppKit
import ManpingCore
import SwiftUI

/// The upstream DownloadPage is empty; Mac task rows expose the native queue and recovery actions.
struct M7DownloadsPage: View {
  @ObservedObject var model: AppModel
  @ObservedObject var queue: DownloadCoordinator
  init(model: AppModel) { self.model = model; queue = model.downloadQueue }
  @Environment(\.colorScheme) private var scheme
  @Environment(\.browsingPageActive) private var active
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @State private var filter = "全部"
  @State private var removing: DownloadRecord?
  private let filters = ["全部", "进行中", "已完成", "待恢复"]
  /// Outputs found on disk. Checked off the main thread when the finished set changes: progress
  /// re-renders this page often, and a stat per row stalls it when the folder is on a slow volume.
  private struct OutputCheck: Equatable {
    let paths: [String]
    let refresh: Int
    let activation: Int
    let active: Bool
  }
  @State private var activation = 0
  @State private var existingOutputs = Set<String>()
  @State private var missingOutputs = Set<String>()
  private var outputCheck: OutputCheck {
    OutputCheck(paths: queue.records.compactMap { $0.state == "complete" ? $0.output : nil },
      refresh: model.refreshToken, activation: activation, active: active)
  }
  private var records: [DownloadRecord] {
    queue.records.filter { record in
      switch filter {
      case "进行中": return ["queued", "downloading", "merging"].contains(record.state)
      case "已完成": return record.state == "complete"
      case "待恢复": return ["cancelled", "failed", "interrupted"].contains(record.state)
      default: return true
      }
    }
  }
  var body: some View {
    let check = outputCheck
    let filtered = records
    VStack(spacing: 0) {
      if filtered.isEmpty {
        PageStateView(title: filter == "全部" ? "下载是空的" : "没有\(filter)的下载",
          message: "在视频页点按「下载」，选择画质或要导出的内容。", icon: "arrow.down.circle")
          .frame(maxWidth: .infinity, maxHeight: .infinity)
      } else {
        ScrollView {
          LazyVStack(spacing: 10) {
            ForEach(filtered) { record in taskRow(record) }
          }.padding(Theme.gridPadding).frame(maxWidth: 920).frame(maxWidth: .infinity)
        }
      }
    }.foregroundStyle(Theme.text(scheme))
      .pageToolbar(title: "下载", subtitle: "取消后已下载的部分会保留",
        segments: AnyView(SegmentedTabs(options: filters.map { ($0, $0) }, selection: $filter)))
      .alert("移除下载任务？", isPresented: Binding(
        get: { removing != nil }, set: { if !$0 { removing = nil } }
      ), presenting: removing) { record in
        Button("取消", role: .cancel) {}
        Button("移除", role: .destructive) { Task { await queue.removeStopped(record.id) } }
      } message: { record in
        Text("将清除「\(record.title)」的下载记录和临时分轨，已保存的文件会保留。")
      }
      .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
        if active { activation &+= 1 }
      }
      .task(id: check) {
        guard check.active else { return }
        let scan = Task.detached(priority: .utility) {
          var found = Set<String>()
          for path in check.paths where !path.isEmpty {
            if Task.isCancelled { break }
            if FileManager.default.fileExists(atPath: path) { found.insert(path) }
          }
          return found
        }
        let found = await withTaskCancellationHandler { await scan.value } onCancel: { scan.cancel() }
        guard !Task.isCancelled else { return }
        if found != existingOutputs { existingOutputs = found }
        let missing = Set(check.paths).subtracting(found)
        if missing != missingOutputs { missingOutputs = missing }
      }
  }
  private func taskRow(_ record: DownloadRecord) -> some View {
    VStack(alignment: .leading, spacing: 12) {
      HStack(alignment: .top, spacing: 14) {
        Image(systemName: record.state == "complete" ? "checkmark.circle" : "arrow.down.to.line")
          .font(.system(size: 16, weight: .medium)).foregroundStyle(record.state == "complete" ? Theme.success(scheme) : Theme.accentText(scheme))
          .frame(width: 36, height: 36)
          .background((record.state == "complete" ? Theme.success(scheme) : Theme.accent).opacity(0.14), in: Circle())
        VStack(alignment: .leading, spacing: 5) {
          Text(record.title).font(Theme.Font.headline).lineLimit(2)
          HStack(spacing: 8) {
            Text(stateName(record.state))
            if let options = record.options {
              Text("·"); Text(options.content.title)
              if options.content == .video { Text("· \(qualityName(options.quality)) · \(options.codec.title)") }
            }
          }.font(Theme.Font.caption).foregroundStyle(Theme.tertiaryText(scheme))
        }.frame(maxWidth: .infinity, alignment: .leading)
        Text(String(format: "%.0f%%", fraction(record) * 100)).font(Theme.Font.caption.monospacedDigit())
          .foregroundStyle(Theme.secondaryText(scheme))
        if ["queued", "downloading", "merging"].contains(record.state) {
          action("取消", icon: "xmark") { model.cancelDownload(record.id) }
        } else if ["cancelled", "failed", "interrupted"].contains(record.state) {
          action("恢复", icon: "arrow.clockwise") {
            if let current = queue.records.first(where: { $0.id == record.id }) {
              model.retryDownload(current)
            }
          }
            .disabled(record.options == nil)
            .help(record.options == nil ? "此旧任务没有保存下载选项，请回到播放页重新下载。" : "重新获取下载地址并继续已有数据。")
          Button { removing = record } label: { Image(systemName: "trash").frame(width: 18, height: 18) }
            .buttonStyle(AppButtonStyle(role: .secondary, size: .small))
            .help("移除任务与临时文件").accessibilityLabel("移除下载任务")
        } else if record.state == "complete" {
          if missingOutputs.contains(record.output) {
            Label("文件不可用", systemImage: "questionmark.folder").font(Theme.Font.caption)
              .foregroundStyle(Theme.warning(scheme)).help("请检查文件位置或连接存储设备，再按 ⌘R 刷新。")
          } else {
            action("在 Finder 中显示", icon: "folder") {
              NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: record.output)])
            }.disabled(!existingOutputs.contains(record.output))
          }
        }
      }
      GeometryReader { geometry in
        ZStack(alignment: .leading) {
          Capsule().fill(Theme.fill(scheme))
          Capsule().fill(record.state == "complete" ? Theme.success(scheme) : Theme.accent)
            .frame(width: geometry.size.width * fraction(record))
        }
      }.frame(height: 4).animation(reduceMotion ? nil : .easeOut(duration: 0.2), value: fraction(record))
      if !record.error.isEmpty, !["cancelled", "interrupted"].contains(record.state) {
        InlineErrorText(message: record.error)
      }
      if record.state == "complete", !record.output.isEmpty {
        Text(record.output).font(Theme.Font.caption).foregroundStyle(Theme.tertiaryText(scheme))
          .lineLimit(1).truncationMode(.middle).textSelection(.enabled)
      } else if ["cancelled", "failed", "interrupted"].contains(record.state), record.options == nil {
        Text("此旧任务无法自动恢复，请从播放页重新选择下载。").font(Theme.Font.caption)
          .foregroundStyle(Theme.secondaryText(scheme))
      }
    }.padding(16).cardSurface(scheme)
  }
  private func action(_ title: String, icon: String, perform: @escaping () -> Void) -> some View {
    Button(action: perform) { Label(title, systemImage: icon) }
      .buttonStyle(AppButtonStyle(role: title == "取消" ? .destructive : .secondary, size: .small))
  }
  private func fraction(_ record: DownloadRecord) -> Double {
    record.state == "complete" ? 1 : record.progress.isFinite ? min(1, max(0, record.progress)) : 0
  }
  private func stateName(_ state: String) -> String {
    switch state {
    case "queued": "等待下载"
    case "downloading": "正在下载"
    case "merging": "正在合并"
    case "cancelled": "已取消"
    case "failed": "下载失败"
    case "interrupted": "上次运行中断"
    case "complete": "已完成"
    default: "状态未知"
    }
  }
  private func qualityName(_ quality: Int) -> String {
    [127: "8K", 126: "杜比视界", 125: "HDR", 120: "4K", 116: "1080P 60 帧", 112: "1080P 高码率", 80: "1080P", 74: "720P 60 帧", 64: "720P", 32: "480P", 16: "360P"][quality] ?? "画质 \(quality)"
  }
}

extension DownloadCodec {
  var title: String {
    switch self { case .avc: "H.264"; case .hevc: "HEVC"; case .av1: "AV1" }
  }
}
