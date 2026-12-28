import ManpingCore
import SwiftUI

struct M3SearchPage: View {
  @ObservedObject var model: AppModel
  let term: String
  @StateObject private var library: LibraryModel
  @StateObject private var suggestions: SearchSuggestionModel
  @State private var type: LibrarySearchType = .video
  @State private var order: LibrarySearchOrder = .relevance
  @Environment(\.colorScheme) private var scheme
  private let types: [LibrarySearchType] = [.video, .anime, .cinema, .live, .user, .article]
  init(model: AppModel, term: String) {
    self.model = model; self.term = term
    _library = StateObject(wrappedValue: LibraryModel(model: model))
    _suggestions = StateObject(wrappedValue: SearchSuggestionModel(model: model))
  }
  private var queryID: String {
    term.isEmpty ? "discovery:\(suggestions.identityRevision):\(model.refreshToken)" : "\(term):\(type.rawValue):\(order.rawValue):\(model.refreshToken)"
  }
  var body: some View {
    HStack(spacing: 0) {
      VStack(spacing: 0) {
        VStack(alignment: .leading, spacing: 2) {
          SidebarSectionTitle(title: "搜索范围")
          ForEach(types, id: \.self) { item in
            Button { type = item } label: {
              Text(item.title).font(Theme.Font.body).frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 10).frame(height: Theme.rowHeight)
            }.buttonStyle(SidebarRowStyle(selected: type == item))
          }
          Spacer()
        }.padding(.horizontal, 10).padding(.bottom, 12)
      }.frame(width: Theme.secondarySidebarWidth)
      Hairline(axis: .vertical)
      VStack(spacing: 0) {
        if term.isEmpty { discovery }
        else { LibraryResults(library: library, model: model) { type = .user } }
      }
    }
      .pageToolbar(title: term.isEmpty ? "搜索" : "「\(term)」", subtitle: library.total > 0 ? "\(library.total) 个结果" : nil,
        refresh: { if term.isEmpty { suggestions.loadDiscovery() } else { Task { await library.refresh() } } }) {
        if type == .video && !term.isEmpty {
          Menu {
            Picker("排序", selection: $order) {
              ForEach(LibrarySearchOrder.allCases, id: \.self) { Text($0.title).tag($0) }
            }.pickerStyle(.inline).labelsHidden()
          } label: { MenuLabel(title: order.title) }.appMenuStyle(toolbar: true)
        }
      }
      .task(id: queryID) {
        if term.isEmpty { suggestions.loadDiscovery() }
        else { suggestions.cancel(); suggestions.cancelTrending(); await library.load(.search(term, type, order)) }
      }.onDisappear { library.cancel(); suggestions.cancel(); suggestions.cancelTrending() }
  }
  private var discovery: some View {
    ScrollView {
      VStack(alignment: .leading, spacing: 20) {
        Text("搜索推荐").font(Theme.Font.headline).foregroundStyle(Theme.secondaryText(scheme))
        if suggestions.isLoading { ProgressView().controlSize(.small) }
        else if let error = suggestions.error { failure(error) { suggestions.update("") } }
        else if suggestions.loaded && suggestions.choices.isEmpty { emptyText("暂时没有推荐") }
        FlowChips(items: suggestions.choices.map { ($0.id, $0.title, $0.keyword) }) { submit($0) }
        Label("热搜榜单", systemImage: "flame").font(Theme.Font.headline).foregroundStyle(Theme.secondaryText(scheme)).padding(.top, 8)
        if let error = suggestions.trendingError { failure(error) { suggestions.loadTrending() } }
        if suggestions.trending.isEmpty {
          if suggestions.trendingLoading { ProgressView().controlSize(.small) }
          else if suggestions.trendingLoaded && suggestions.trendingError == nil { emptyText("暂时没有热搜") }
        } else { VStack(spacing: 0) {
          ForEach(suggestions.trending) { item in
            Button { submit(item.keyword) } label: {
              HStack(spacing: 12) {
                Text("\(item.position)").font(Theme.Font.body.monospacedDigit()).fontWeight(item.position <= 3 ? .bold : .regular)
                  .foregroundStyle(item.position <= 3 ? Theme.accentText(scheme) : Theme.tertiaryText(scheme)).frame(width: 24)
                Text(item.title).font(Theme.Font.body).lineLimit(1)
                if let icon = item.icon { Thumbnail(url: icon, width: 16, height: 16) }
                Spacer()
              }.padding(.horizontal, 12).frame(height: 40)
            }.buttonStyle(SidebarRowStyle())
          }
        }.padding(6).frame(maxWidth: 640).cardSurface(scheme) }
      }.padding(Theme.gridPadding).foregroundStyle(Theme.text(scheme))
    }.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
  }
  private func failure(_ message: String, retry: @escaping () -> Void) -> some View {
    HStack(spacing: 12) {
      InlineErrorText(message: message)
      Button("重试", action: retry).buttonStyle(AppButtonStyle(size: .small))
    }
  }
  private func emptyText(_ text: String) -> some View {
    Text(text).font(Theme.Font.caption).foregroundStyle(Theme.tertiaryText(scheme))
  }
  private func submit(_ keyword: String) { model.search = keyword; model.submitSearch() }
}
