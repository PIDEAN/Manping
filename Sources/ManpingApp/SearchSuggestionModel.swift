import ManpingCore
import SwiftUI

enum M3SearchScope: Equatable { case global, current }
struct M3SearchChoice: Identifiable, Equatable {
  var id: String { "\(scope):\(keyword)" }
  let title: String
  let keyword: String
  let scope: M3SearchScope
}

@MainActor final class SearchSuggestionModel: ObservableObject {
  @Published private(set) var choices: [M3SearchChoice] = []
  @Published private(set) var trending: [SearchDiscoveryItem] = []
  /// True while a trending request is running; an empty result then shows a message, not a spinner.
  @Published private(set) var trendingLoading = false
  @Published private(set) var trendingLoaded = false
  @Published private(set) var trendingError: String?
  @Published private(set) var identityRevision = 0
  @Published private(set) var isLoading = false
  /// The last request finished with a list; an empty one then shows a message.
  @Published private(set) var loaded = false
  @Published private(set) var error: String?
  @Published var selectedIndex = -1
  private let service: BiliService
  private let rpc: LibraryRPCService?
  private var request: Task<Void, Never>?
  private var trendingRequest: Task<Void, Never>?
  private var identityTask: Task<Void, Never>?
  private var generation = UUID()
  private var hotGeneration = UUID()
  private var context: AuthSnapshot?
  private var hotContext: AuthSnapshot?
  /// The keyword a submission is writing into the text field; that change is not typing.
  private var submittedText: String?
  init(model: AppModel) {
    service = model.service
    let installation = InstallationIdentity.library
    if let transport = model.libraryRPCTransport {
      rpc = LibraryRPCService(auth: model.service, transport: transport, installationID: installation)
    } else { rpc = try? LibraryRPCService(auth: model.service, installationID: installation) }
    identityTask = Task { [weak self, service] in
      for await event in await service.identityEvents() {
        guard let self, !Task.isCancelled else { return }
        self.identityChanged(to: event)
      }
    }
  }
  deinit { request?.cancel(); trendingRequest?.cancel(); identityTask?.cancel() }
  /// The two lists are checked separately: one may already have been reloaded for the new identity.
  private func identityChanged(to event: AuthIdentityEvent) {
    func outdated(_ snapshot: AuthSnapshot?) -> Bool {
      guard let snapshot else { return false }
      return snapshot.epoch != event.epoch || snapshot.identityRevision != event.identityRevision
    }
    let clearChoices = outdated(context), clearHot = outdated(hotContext)
    if clearChoices { cancel(); choices = []; loaded = false; context = nil }
    if clearHot {
      cancelTrending()
      trending = []; trendingLoaded = false; trendingError = nil; hotContext = nil
    }
    if clearChoices || clearHot { identityRevision &+= 1 }
  }
  /// Stops the suggestion request. Loaded rows stay until the next `update`, so a list that is
  /// closing keeps its content.
  func cancel() {
    generation = UUID(); request?.cancel(); request = nil
    isLoading = false; error = nil; selectedIndex = -1
  }
  func cancelTrending() {
    guard trendingRequest != nil else { return }
    hotGeneration = UUID(); trendingRequest?.cancel(); trendingRequest = nil
    trendingLoading = false
  }
  /// Call before writing `keyword` over `text` in the field, so the change does not ask for suggestions.
  func willSubmit(_ keyword: String, replacing text: String) {
    cancel(); submittedText = keyword == text ? nil : keyword
  }
  /// Handles a change of the field's text. Returns whether the suggestion list should be open.
  func textChanged(_ text: String, editing: Bool, currentScopeName: String? = nil) -> Bool {
    let submitted = submittedText == text
    submittedText = nil
    guard editing, !submitted else { cancel(); return false }
    update(text, currentScopeName: currentScopeName)
    return true
  }
  /// Reloads both parts of the empty search page.
  func loadDiscovery() { update(""); loadTrending() }
  func update(_ keyword: String, currentScopeName: String? = nil) {
    cancel(); choices = []; loaded = false; context = nil
    let term = keyword.trimmingCharacters(in: .whitespacesAndNewlines)
    if let currentScopeName {
      choices = [M3SearchChoice(title: "全站", keyword: term, scope: .global),
        M3SearchChoice(title: currentScopeName, keyword: term, scope: .current)]
      return
    }
    let revision = generation; isLoading = true
    request = Task { [weak self] in
      guard let self else { return }
      // A replaced request may still return late; only the current one touches the state.
      defer { if generation == revision { request = nil; isLoading = false } }
      do {
        if !term.isEmpty { try await Task.sleep(for: .milliseconds(180)) }
        try Task.checkCancellation()
        let expected = await service.authSnapshot()
        guard generation == revision else { return }
        context = expected
        let results: [M3SearchChoice]
        if term.isEmpty {
          results = try await service.searchRecommendations().map { M3SearchChoice(title: $0.title, keyword: $0.keyword, scope: .global) }
        } else {
          guard let rpc else { throw BiliError.dependency("无法初始化搜索建议") }
          results = try await rpc.suggestions(keyword: term).map { M3SearchChoice(title: $0.title, keyword: $0.keyword, scope: .global) }
        }
        let current = await service.authSnapshot()
        guard generation == revision, current.sameIdentity(as: expected) else { return }
        choices = results; loaded = true
      } catch is CancellationError {} catch {
        guard generation == revision else { return }
        // RPC errors carry no text for people.
        self.error = error is BiliRPCError ? "搜索建议加载失败，请稍后重试。" : error.localizedDescription
      }
    }
  }
  func loadTrending() {
    guard trendingRequest == nil else { return }
    let revision = hotGeneration
    trendingError = nil; trendingLoading = true
    trendingRequest = Task { [weak self] in
      guard let self else { return }
      defer { if hotGeneration == revision { trendingRequest = nil; trendingLoading = false } }
      do {
        let expected = await service.authSnapshot()
        guard hotGeneration == revision else { return }
        hotContext = expected
        let list = try await service.searchTrending()
        let current = await service.authSnapshot()
        guard hotGeneration == revision, current.sameIdentity(as: expected) else { return }
        trending = list; trendingLoaded = true
      } catch is CancellationError {} catch {
        if hotGeneration == revision { trendingError = error.localizedDescription }
      }
    }
  }
  func moveSelection(_ direction: Int) {
    guard !choices.isEmpty else { return }
    selectedIndex = max(0, min(choices.count - 1, selectedIndex + direction))
  }
  var selected: M3SearchChoice? { choices.indices.contains(selectedIndex) ? choices[selectedIndex] : nil }
}

/// Parent shell owns the text and dispatches global/current searches to its active route.
struct M3SearchBox: View {
  @ObservedObject var suggestions: SearchSuggestionModel
  @Binding var text: String
  var suggestionsEnabled = true
  var currentScopeName: String? = nil
  var focusRequest: Int = 0
  /// 热搜 (⌘K from the 编辑 menu) opens the trending list.
  var hotRequest: Int = 0
  var submit: (String, M3SearchScope) -> Void
  @State private var showingSuggestions = false
  @State private var showingHot = false
  /// The full prompt does not fit; set from the field's width so the field itself is never replaced.
  @State private var narrow = false
  @FocusState private var focused: Bool
  @Environment(\.colorScheme) private var scheme
  var body: some View {
    HStack(spacing: 8) {
      Button { invoke(text, .global) } label: {
        Image(systemName: "magnifyingglass").font(.system(size: 13, weight: .medium))
          .foregroundStyle(Theme.secondaryText(scheme)).frame(width: 20, height: 28)
      }.buttonStyle(.plain).help("全站搜索")
      TextField("搜索视频、番剧或 UP 主", text: $text, prompt: Text(narrow ? "搜索" : "搜索视频、番剧或 UP 主")).labelsHidden().textFieldStyle(.plain).focused($focused)
        .accessibilityLabel("搜索视频、番剧或 UP 主")
        .onGeometryChange(for: Bool.self) { $0.size.width < 150 } action: { narrow = $0 }
        .onChange(of: text) { _, value in
          showingSuggestions = suggestions.textChanged(value, editing: focused && suggestionsEnabled, currentScopeName: currentScopeName)
        }
        .onChange(of: focused) { _, value in
          let open = value && suggestionsEnabled
          showingSuggestions = open
          if open { suggestions.update(text, currentScopeName: currentScopeName) } else { suggestions.cancel() }
        }
        .onSubmit {
          if showingSuggestions, let selected = suggestions.selected { invoke(selected.keyword, selected.scope) }
          else { invoke(text, .global) }
        }
        .onMoveCommand { direction in
          guard showingSuggestions else { return }
          if direction == .down { suggestions.moveSelection(1) }
          if direction == .up { suggestions.moveSelection(-1) }
        }
        .onExitCommand { showingSuggestions = false; suggestions.cancel() }
        .popover(isPresented: $showingSuggestions, arrowEdge: .bottom) { suggestionList }
      Button { if showingHot { showingHot = false } else { openHot() } } label: {
        Image(systemName: "flame").font(.system(size: 13))
          .foregroundStyle(showingHot ? Theme.accentText(scheme) : Theme.secondaryText(scheme))
          .frame(width: 26, height: 26).contentShape(Circle())
      }.buttonStyle(ChromeButtonStyle(capsule: true)).help("热搜（⌘K）")
        .popover(isPresented: $showingHot, arrowEdge: .bottom) { hotList }
    }.font(Theme.Font.body).padding(.leading, 10).padding(.trailing, 4).frame(height: 36)
      .foregroundStyle(Theme.text(scheme))
      .glassEffect(.regular.interactive(), in: Capsule())
      .overlay(Capsule().strokeBorder(focused ? Theme.accent.opacity(0.8) : .clear, lineWidth: 1))
      .animation(Theme.hoverAnimation, value: focused)
      .onChange(of: focusRequest) { _, _ in focused = true }
      .onChange(of: hotRequest) { _, _ in openHot() }
      .onChange(of: suggestionsEnabled) { _, enabled in
        if !enabled { showingSuggestions = false; suggestions.cancel() }
      }
      .onChange(of: currentScopeName) { _, name in
        if showingSuggestions { suggestions.update(text, currentScopeName: name) }
      }
      .onChange(of: suggestions.identityRevision) { _, _ in
        if showingSuggestions { suggestions.update(text, currentScopeName: currentScopeName) }
        if showingHot { suggestions.loadTrending() }
      }
      .onChange(of: showingHot) { _, showing in if !showing { suggestions.cancelTrending() } }
      .onDisappear { suggestions.cancel(); suggestions.cancelTrending() }
  }
  private func openHot() {
    showingSuggestions = false; suggestions.cancel()
    showingHot = true; suggestions.loadTrending()
  }
  private var suggestionList: some View {
    ScrollViewReader { proxy in
      suggestionRows.onChange(of: suggestions.selected?.id) { _, id in
        if let id { proxy.scrollTo(id) }
      }
    }.frame(width: 360).frame(maxHeight: 320)
  }
  private var suggestionRows: some View {
    ScrollView {
      VStack(alignment: .leading, spacing: 4) {
        if suggestions.isLoading { ProgressView().frame(maxWidth: .infinity).padding(12) }
        if let error = suggestions.error {
          VStack(spacing: 8) {
            Text(error).font(Theme.Font.caption)
            Button("重试") { suggestions.update(text, currentScopeName: currentScopeName) }.buttonStyle(AppButtonStyle(size: .small))
          }.frame(maxWidth: .infinity).padding(12)
        } else if suggestions.loaded && suggestions.choices.isEmpty {
          Text("没有相关建议").font(Theme.Font.caption).foregroundStyle(Theme.tertiaryText(scheme))
            .frame(maxWidth: .infinity).padding(12)
        }
        ForEach(Array(suggestions.choices.enumerated()), id: \.element.id) { index, choice in
          Button { invoke(choice.keyword, choice.scope) } label: {
            HStack {
              Text(currentScopeName == nil ? choice.title : (choice.keyword.isEmpty ? "输入搜索内容" : choice.keyword)).lineLimit(1)
              Spacer()
              if currentScopeName != nil {
                Text("在\(choice.title)搜索").font(Theme.Font.caption).foregroundStyle(Theme.secondaryText(scheme)).lineLimit(1)
              }
            }.padding(.horizontal, 10).frame(height: Theme.rowHeight)
          }.buttonStyle(SidebarRowStyle(selected: index == suggestions.selectedIndex))
        }
      }.padding(6)
    }
  }
  private var hotList: some View {
    ScrollView {
      VStack(spacing: 0) {
        if suggestions.trendingLoading && suggestions.trending.isEmpty { ProgressView().padding(20) }
        else if suggestions.trending.isEmpty && suggestions.trendingError == nil {
          Text("暂时没有热搜").font(Theme.Font.caption).foregroundStyle(Theme.tertiaryText(scheme)).padding(20)
        }
        if let error = suggestions.trendingError {
          Text(error).font(Theme.Font.caption).padding(12)
          Button("重试") { suggestions.loadTrending() }.buttonStyle(AppButtonStyle(size: .small))
        }
        ForEach(suggestions.trending) { item in
          Button { invoke(item.keyword, .global) } label: {
            HStack(spacing: 12) {
              Text("\(item.position)").font(Theme.Font.caption.monospacedDigit()).fontWeight(item.position <= 3 ? .semibold : .regular)
                .foregroundStyle(item.position <= 3 ? Theme.accentText(scheme) : Theme.tertiaryText(scheme)).frame(width: 22)
              if let icon = item.icon { Thumbnail(url: icon, width: 16, height: 16) }
              Text(item.title).font(Theme.Font.body).lineLimit(1)
              Spacer()
            }.padding(.horizontal, 10).frame(height: 36)
          }.buttonStyle(SidebarRowStyle())
        }
      }.padding(6).foregroundStyle(Theme.text(scheme))
    }.frame(width: 300).frame(maxHeight: 480)
  }
  private func invoke(_ keyword: String, _ scope: M3SearchScope) {
    guard !keyword.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
    suggestions.willSubmit(keyword, replacing: text)
    text = keyword; showingSuggestions = false; showingHot = false; focused = false
    submit(keyword, scope)
  }
}
