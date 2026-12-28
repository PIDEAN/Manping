#if DEBUG
  import BiliProtocol
  import GRPCCore
  import ManpingCore
  import SwiftProtobuf
  import XCTest

  @testable import ManpingApp

  private struct SearchNoCredentials: AuthCredentialStore {
    func load() -> [HTTPCookie] { [] }
    func save(_ cookies: [HTTPCookie]) {}
    func loadToken() -> AppToken? { nil }
    func saveToken(_ value: AppToken?) {}
    func clear() {}
  }

  /// Every request waits here for the test's answer and, on purpose, ignores cancellation.
  private actor SearchGate {
    private var arrivals: [String] = []
    private var waiters: [String: [CheckedContinuation<Bool, Never>]] = [:]
    func count(_ key: String) -> Int { arrivals.filter { $0 == key }.count }
    var total: Int { arrivals.count }
    func wait(_ key: String) async -> Bool {
      arrivals.append(key)
      return await withCheckedContinuation { waiters[key, default: []].append($0) }
    }
    /// Answers the oldest waiting request for `key`.
    func answer(_ key: String, success: Bool = true) {
      guard waiters[key]?.isEmpty == false else {
        XCTFail("no waiting request for \(key)")
        return
      }
      waiters[key]!.removeFirst().resume(returning: success)
    }
    func finish() {
      let pending = waiters.values.flatMap { $0 }
      waiters = [:]
      for waiter in pending { waiter.resume(returning: false) }
    }
  }

  private struct SearchHTTP: AuthTransport {
    static let recommend = "/x/v2/search/recommend", trending = "/x/v2/search/trending/ranking"
    let gate: SearchGate
    func send(_ request: URLRequest) async throws -> AuthHTTPResponse {
      let url = request.url!
      guard await gate.wait(url.path) else { throw BiliError.http(503) }
      let version = await gate.count(url.path)
      let item: [String: Any] = [
        "position": 1, "keyword": "item \(version)", "title": "item \(version)",
        "show_name": "item \(version)",
      ]
      return AuthHTTPResponse(
        body: try JSONSerialization.data(
          withJSONObject: ["code": 0, "data": ["list": [item]]] as [String: Any]),
        response: HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!)
    }
  }

  private struct SearchRPC: BiliRPCTransport {
    let gate: SearchGate
    func unary<Request: SwiftProtobuf.Message, Response: SwiftProtobuf.Message>(
      _ request: Request, response: Response.Type, descriptor: MethodDescriptor, metadata: Metadata
    ) async throws -> Response {
      guard let keyword = (request as? Bilibili_App_Interfaces_V1_SuggestionResult3Req)?.keyword
      else { throw BiliRPCError.invalidArgument }
      guard await gate.wait(keyword) else { throw BiliRPCError.unavailable }
      var reply = Bilibili_App_Interfaces_V1_SuggestionResult3Reply()
      if keyword != "none" {
        reply.list = ["1", "2"].map { suffix in
          var item = Bilibili_App_Interfaces_V1_ResultItem()
          item.keyword = "\(keyword) \(suffix)"
          item.title = item.keyword
          return item
        }
      }
      return reply as! Response
    }
    func shutdown(grace: Duration) async {}
  }

  @MainActor final class SearchSuggestionModelTests: XCTestCase {
    private let recommend = SearchHTTP.recommend, trending = SearchHTTP.trending
    private struct Fixture {
      let gate: SearchGate, service: BiliService, app: AppModel, model: SearchSuggestionModel
    }

    private func fixture() -> Fixture {
      let gate = SearchGate()
      let service = BiliService(
        transport: SearchHTTP(gate: gate), credentials: SearchNoCredentials())
      let app = AppModel(probeService: service, observeIdentity: false)
      app.libraryRPCTransport = SearchRPC(gate: gate)
      addTeardownBlock {
        await gate.finish()
        await app.shutdown()
      }
      return Fixture(
        gate: gate, service: service, app: app, model: SearchSuggestionModel(model: app))
    }
    private func eventually(
      _ message: String = "condition", file: StaticString = #filePath, line: UInt = #line,
      _ condition: () async -> Bool
    ) async throws {
      for _ in 0..<600 {
        if await condition() { return }
        try await Task.sleep(for: .milliseconds(5))
      }
      XCTFail("timed out: \(message)", file: file, line: line)
    }
    /// Longer than the typing delay, so a request that should not exist would have arrived.
    private func settle() async throws { try await Task.sleep(for: .milliseconds(300)) }

    func testSuggestionAndTrendingErrorsStaySeparate() async throws {
      let f = fixture()
      let model = f.model
      model.update("a")
      model.loadTrending()
      try await eventually { await f.gate.count("a") == 1 }
      try await eventually { await f.gate.count(self.trending) == 1 }
      await f.gate.answer(trending, success: false)
      try await eventually { model.trendingError != nil }
      XCTAssertNil(model.error)
      XCTAssertTrue(model.isLoading)
      XCTAssertFalse(model.trendingLoading)

      await f.gate.answer("a", success: false)
      try await eventually { model.error != nil }
      XCTAssertEqual(model.error, "搜索建议加载失败，请稍后重试。")
      XCTAssertFalse(model.isLoading)
      XCTAssertFalse(model.loaded)

      model.loadTrending()
      XCTAssertNil(model.trendingError)
      XCTAssertNotNil(model.error, "retrying trending keeps the suggestion error")
      try await eventually { await f.gate.count(self.trending) == 2 }
      await f.gate.answer(trending)
      try await eventually { model.trendingLoaded }
      XCTAssertEqual(model.trending.map(\.keyword), ["item 2"])
      XCTAssertNotNil(model.error)
    }

    func testClosingTrendingIgnoresLateResponseWithoutCancellingTyping() async throws {
      let f = fixture()
      let model = f.model
      model.update("typing")
      model.loadTrending()
      try await eventually { await f.gate.count(self.trending) == 1 }
      model.cancelTrending()
      XCTAssertFalse(model.trendingLoading)
      XCTAssertTrue(model.isLoading)
      model.loadTrending()
      try await eventually { await f.gate.count(self.trending) == 2 }
      await f.gate.answer(trending, success: false)
      try await eventually { await f.gate.count("typing") == 1 }
      await f.gate.answer("typing")
      try await eventually { model.loaded }
      XCTAssertNil(model.trendingError)
      XCTAssertTrue(model.trendingLoading)
      await f.gate.answer(trending)
      try await eventually { model.trendingLoaded }
      XCTAssertFalse(model.trendingLoading)
      XCTAssertEqual(model.choices.count, 2)
    }

    func testLateResultOrFailureOfAReplacedRequestChangesNothing() async throws {
      for success in [true, false] {
        let f = fixture()
        let model = f.model
        model.update("a")
        try await eventually { await f.gate.count("a") == 1 }
        model.update("b")
        try await eventually { await f.gate.count("b") == 1 }
        model.loadTrending()
        try await eventually { await f.gate.count(self.trending) == 1 }

        await f.gate.answer("a", success: success)
        try await settle()
        XCTAssertTrue(model.choices.isEmpty)
        XCTAssertNil(model.error)
        XCTAssertNil(model.trendingError)
        XCTAssertTrue(model.isLoading, "the late answer must not end the current request's loading")
        XCTAssertTrue(model.trendingLoading)

        await f.gate.answer("b")
        await f.gate.answer(trending)
        try await eventually { model.loaded && model.trendingLoaded }
        XCTAssertEqual(model.choices.map(\.keyword), ["b 1", "b 2"])
        XCTAssertEqual(model.trending.map(\.keyword), ["item 1"])
        XCTAssertFalse(model.isLoading)
        XCTAssertNil(model.error)
      }
    }

    func testTypingSendsOnlyTheLastTermAndClearsTheSelection() async throws {
      let f = fixture()
      let model = f.model
      model.update("a")
      try await eventually { await f.gate.count("a") == 1 }
      await f.gate.answer("a")
      try await eventually { model.loaded }
      model.moveSelection(1)
      model.moveSelection(1)
      model.moveSelection(1)
      XCTAssertEqual(model.selected?.keyword, "a 2")
      model.moveSelection(-1)
      XCTAssertEqual(model.selected?.keyword, "a 1")

      XCTAssertTrue(model.textChanged("ab", editing: true))
      XCTAssertTrue(model.textChanged("abc", editing: true))
      XCTAssertNil(model.selected)
      XCTAssertTrue(model.choices.isEmpty)
      XCTAssertTrue(model.isLoading)
      try await eventually { await f.gate.count("abc") == 1 }
      let skipped = await f.gate.count("ab")
      XCTAssertEqual(skipped, 0)
    }

    func testCancelStopsTheRequestAndLeavesNoSelectionLoadingOrLateResult() async throws {
      let f = fixture()
      let model = f.model
      model.update("typing")
      model.cancel()
      XCTAssertFalse(model.isLoading)
      model.update("a")
      try await eventually { await f.gate.count("a") == 1 }
      model.cancel()
      XCTAssertFalse(model.isLoading)
      XCTAssertNil(model.selected)
      await f.gate.answer("a")
      try await settle()
      XCTAssertTrue(model.choices.isEmpty)
      XCTAssertFalse(model.loaded)
      XCTAssertFalse(model.isLoading)
      let unsent = await f.gate.count("typing")
      XCTAssertEqual(unsent, 0, "a request cancelled during the typing delay is never sent")
    }

    func testSubmittingOrChangingTextWithoutFocusSendsNothing() async throws {
      let f = fixture()
      let model = f.model
      model.willSubmit("picked", replacing: "pi")
      XCTAssertFalse(
        model.textChanged("picked", editing: true), "focus may not have left the field yet")
      XCTAssertFalse(model.textChanged("from elsewhere", editing: false))
      model.willSubmit("same", replacing: "same")
      try await settle()
      let total = await f.gate.total
      XCTAssertEqual(total, 0)
      XCTAssertFalse(model.isLoading)

      XCTAssertTrue(
        model.textChanged("same", editing: true),
        "an unchanged submission must not swallow later typing")
      try await eventually { await f.gate.count("same") == 1 }
    }

    func testIdentityChangeResetsBothListsAndBothCanBeRetried() async throws {
      let f = fixture()
      let model = f.model
      model.update("a")
      model.loadTrending()
      try await eventually { await f.gate.count("a") == 1 }
      try await eventually { await f.gate.count(self.trending) == 1 }
      _ = await f.service.beginLogin()
      try await eventually("both loading states end") { !model.isLoading && !model.trendingLoading }
      XCTAssertNil(model.error)
      XCTAssertNil(model.trendingError)

      model.update("a")
      model.loadTrending()
      try await eventually { await f.gate.count("a") == 2 }
      try await eventually { await f.gate.count(self.trending) == 2 }
      // The old account's answers arrive while the new requests are waiting.
      await f.gate.answer("a")
      await f.gate.answer(trending, success: false)
      try await settle()
      XCTAssertTrue(model.isLoading)
      XCTAssertTrue(model.trendingLoading)
      XCTAssertTrue(model.choices.isEmpty)
      XCTAssertNil(model.trendingError)
      await f.gate.answer("a")
      await f.gate.answer(trending)
      try await eventually { model.loaded && model.trendingLoaded }
      XCTAssertEqual(model.choices.count, 2)
      XCTAssertEqual(model.trending.count, 1)

      // Loaded rows and errors belong to the old account as well.
      model.moveSelection(1)
      model.loadTrending()
      try await eventually { await f.gate.count(self.trending) == 3 }
      await f.gate.answer(trending, success: false)
      try await eventually { model.trendingError != nil }
      _ = await f.service.beginLogin()
      try await eventually { model.choices.isEmpty && model.trending.isEmpty }
      XCTAssertNil(model.selected)
      XCTAssertNil(model.trendingError)
      XCTAssertFalse(model.loaded)
      XCTAssertFalse(model.trendingLoaded)
    }

    func testDiscoveryReloadsRecommendationsAndTrending() async throws {
      let f = fixture()
      let model = f.model
      for round in 1...2 {
        model.loadDiscovery()
        try await eventually { await f.gate.count(self.recommend) == round }
        try await eventually { await f.gate.count(self.trending) == round }
        await f.gate.answer(recommend)
        await f.gate.answer(trending)
        try await eventually { !model.isLoading && !model.trendingLoading }
        XCTAssertEqual(model.choices.map(\.keyword), ["item \(round)"])
        XCTAssertEqual(model.trending.map(\.keyword), ["item \(round)"])
      }
    }

    func testEmptyResultIsMarkedLoadedWithoutAnError() async throws {
      let f = fixture()
      let model = f.model
      model.update("none")
      XCTAssertFalse(model.loaded)
      try await eventually { await f.gate.count("none") == 1 }
      await f.gate.answer("none")
      try await eventually { model.loaded }
      XCTAssertTrue(model.choices.isEmpty)
      XCTAssertNil(model.error)
      XCTAssertFalse(model.isLoading)
    }

    func testRegionalChoicesAreLocalAndKeyboardSelectable() async throws {
      let f = fixture()
      let model = f.model
      XCTAssertTrue(model.textChanged(" 关键词 ", editing: true, currentScopeName: "历史记录"))
      XCTAssertEqual(model.choices.map(\.scope), [.global, .current])
      XCTAssertEqual(model.choices.map(\.keyword), ["关键词", "关键词"])
      model.moveSelection(1)
      model.moveSelection(1)
      XCTAssertEqual(model.selected?.scope, .current)
      try await settle()
      let total = await f.gate.total
      XCTAssertEqual(total, 0)
      XCTAssertFalse(model.isLoading)
    }
  }
#endif
