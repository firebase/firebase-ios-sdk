// Copyright 2026 Google LLC
//
// Licensed under the Apache License, Version 2.0 (the "License");
// you may not use this file except in compliance with the License.
// You may obtain a copy of the License at
//
//      http://www.apache.org/licenses/LICENSE-2.0
//
// Unless required by applicable law or agreed to in writing, software
// distributed under the License is distributed on an "AS IS" BASIS,
// WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
// See the License for the specific language governing permissions and
// limitations under the License.

#if compiler(>=6.4.2) && (FoundationModelsFake || canImport(FoundationModels))
  import Foundation
  #if FoundationModelsFake
    import FoundationModelsFake
  #else
    import FoundationModels
  #endif
  #if canImport(FoundationNetworking)
    import FoundationNetworking
  #endif
  import GeminiAPIClient
  import GeminiTestUtilities
  import Synchronization
  import Testing
  #if canImport(UniformTypeIdentifiers)
    import UniformTypeIdentifiers
  #endif
  @_spi(GeminiWireTypes) import _GeminiGenerateContentWire

  @testable import GeminiLanguageModel

  /// Isolated `URLProtocol` routed strictly by full URL string so tests run safely in parallel
  /// without touching `MockHTTPURLProtocol.reset()`.
  @available(iOS 27.2, macOS 27.2, watchOS 27.2, visionOS 27.2, *)
  @available(tvOS, unavailable)
  private final class GoogleSearchMockURLProtocol: URLProtocol {
    typealias Handler = @Sendable (URLRequest) throws -> (HTTPURLResponse, Data)

    private static let handlers = Mutex<[String: Handler]>([:])

    static func register(for url: URL, handler: @escaping Handler) {
      handlers.withLock { $0[url.absoluteString] = handler }
    }

    static func unregister(for url: URL) {
      _ = handlers.withLock { $0.removeValue(forKey: url.absoluteString) }
    }

    override class func canInit(with request: URLRequest) -> Bool {
      guard let urlString = request.url?.absoluteString else { return false }
      return handlers.withLock { $0[urlString] != nil }
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest {
      request
    }

    override func startLoading() {
      let handler: Handler? = request.url.flatMap { url in
        Self.handlers.withLock { $0[url.absoluteString] }
      }
      guard let handler else {
        client?.urlProtocol(self, didFailWithError: URLError(.badURL))
        return
      }
      do {
        let (response, data) = try handler(request)
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
      } catch {
        client?.urlProtocol(self, didFailWithError: error)
      }
    }

    override func stopLoading() {}
  }

  @available(iOS 27.2, macOS 27.2, watchOS 27.2, visionOS 27.2, *)
  @available(tvOS, unavailable)
  private struct SearchEnabledKey: SessionPropertyKey {
    static let defaultValue = true
  }

  @available(iOS 27.2, macOS 27.2, watchOS 27.2, visionOS 27.2, *)
  @available(tvOS, unavailable)
  private struct IncludeToolKey: SessionPropertyKey {
    static let defaultValue = true
  }

  @available(iOS 27.2, macOS 27.2, watchOS 27.2, visionOS 27.2, *)
  @available(tvOS, unavailable)
  private struct UseFallbackModelKey: SessionPropertyKey {
    static let defaultValue = false
  }

  @available(iOS 27.2, macOS 27.2, watchOS 27.2, visionOS 27.2, *)
  @available(tvOS, unavailable)
  extension SessionPropertyValues {
    fileprivate var isSearchEnabledForTest: Bool {
      get { self[SearchEnabledKey.self] }
      set { self[SearchEnabledKey.self] = newValue }
    }

    fileprivate var includeToolForTest: Bool {
      get { self[IncludeToolKey.self] }
      set { self[IncludeToolKey.self] = newValue }
    }

    fileprivate var useFallbackModelForTest: Bool {
      get { self[UseFallbackModelKey.self] }
      set { self[UseFallbackModelKey.self] = newValue }
    }
  }

  @Suite(.requireFoundationModels, .timeLimit(.minutes(1)))
  struct GoogleSearchSessionTests {
    @Generable(description: "A structured search answer")
    @available(iOS 27.2, macOS 27.2, watchOS 27.2, visionOS 27.2, *)
    @available(tvOS, unavailable)
    struct SearchAnswer {
      var winner: String
    }

    @available(iOS 27.2, macOS 27.2, watchOS 27.2, visionOS 27.2, *)
    @available(tvOS, unavailable)
    struct WeatherTool: FoundationModelsTool {
      let name = "getWeather"
      let description = "Get the current weather for a city."

      @Generable
      @available(iOS 27.2, macOS 27.2, watchOS 27.2, visionOS 27.2, *)
      @available(tvOS, unavailable)
      struct Arguments {
        var city: String
      }

      func call(arguments: Arguments) async throws -> String {
        "Weather in \(arguments.city): -10C"
      }
    }

    @available(iOS 27.2, macOS 27.2, watchOS 27.2, visionOS 27.2, *)
    @available(tvOS, unavailable)
    struct HiddenSchemaWeatherTool: FoundationModelsTool {
      let name = "getWeather"
      let description = "Get the current weather for a city."
      let includesSchemaInInstructions = false

      @Generable
      @available(iOS 27.2, macOS 27.2, watchOS 27.2, visionOS 27.2, *)
      @available(tvOS, unavailable)
      struct Arguments {
        var city: String
      }

      func call(arguments: Arguments) async throws -> String {
        "Weather in \(arguments.city): 5C"
      }
    }

    @available(iOS 27.2, macOS 27.2, watchOS 27.2, visionOS 27.2, *)
    @available(tvOS, unavailable)
    struct ToggleSearchAndDisallowProfile: LanguageModelSession.DynamicProfile {
      let baseModel: GeminiLanguageModel
      @SessionProperty(\.isSearchEnabledForTest)
      var isSearchEnabled
      @SessionProperty(\.history)
      var history

      var body: some LanguageModelSession.DynamicProfile {
        let hasToolOutput = history.contains {
          if case .toolOutput = $0 { return true }
          return false
        }
        Profile {
          Instructions("Be helpful.")
          WeatherTool()
        }
        .model(isSearchEnabled ? baseModel.builtInTools([.googleSearch]) : baseModel)
        .toolCallingMode(hasToolOutput ? .disallowed : .allowed)
      }
    }

    @available(iOS 27.2, macOS 27.2, watchOS 27.2, visionOS 27.2, *)
    @available(tvOS, unavailable)
    struct RemovableToolProfile: LanguageModelSession.DynamicProfile {
      let model: GeminiLanguageModel
      @SessionProperty(\.includeToolForTest)
      var includeTool

      var body: some LanguageModelSession.DynamicProfile {
        Profile {
          Instructions("Be helpful.")
          if includeTool {
            HiddenSchemaWeatherTool()
          }
        }
        .model(model)
      }
    }

    @available(iOS 27.2, macOS 27.2, watchOS 27.2, visionOS 27.2, *)
    @available(tvOS, unavailable)
    struct DropCompletedToolCallsProfile: LanguageModelSession.DynamicProfile {
      let baseModel: GeminiLanguageModel
      @SessionProperty(\.isSearchEnabledForTest)
      var isSearchEnabled

      var body: some LanguageModelSession.DynamicProfile {
        Profile {
          Instructions("Be helpful.")
          WeatherTool()
        }
        .model(isSearchEnabled ? baseModel.builtInTools([.googleSearch]) : baseModel)
        .historyTransform { history in
          let lastOutputIndex =
            history.lastIndex(where: { entry in
              if case .response = entry { return true }
              if case .toolCalls = entry { return true }
              return false
            }) ?? history.startIndex
          let prefix = history.prefix(upTo: lastOutputIndex).filter { entry in
            if case .toolCalls = entry { return false }
            if case .toolOutput = entry { return false }
            return true
          }
          return prefix + history.suffix(from: lastOutputIndex)
        }
      }
    }

    @available(iOS 27.2, macOS 27.2, watchOS 27.2, visionOS 27.2, *)
    @available(tvOS, unavailable)
    final class ReceivedDataEntryCounter: Sendable {
      private let countStorage = Mutex<Int>(0)

      var count: Int {
        countStorage.withLock { $0 }
      }

      func record(_ value: Int) {
        countStorage.withLock { $0 = value }
      }
    }

    @available(iOS 27.2, macOS 27.2, watchOS 27.2, visionOS 27.2, *)
    @available(tvOS, unavailable)
    struct UnsupportedDataModel: LanguageModel {
      struct Configuration: Hashable, Sendable {
        let id: UUID
      }

      struct Executor: LanguageModelExecutor {
        let configuration: Configuration

        func prewarm(model: UnsupportedDataModel, transcript: Transcript) {}

        func respond(
          to request: LanguageModelExecutorGenerationRequest,
          model: UnsupportedDataModel,
          streamingInto channel: LanguageModelExecutorGenerationChannel
        ) async throws {
          let dataCount = request.transcript.filter {
            if case .data = $0 { return true }
            return false
          }.count
          model.counter.record(dataCount)
          await channel.send(
            .response(entryID: UUID().uuidString, action: .appendText("Fallback ok", tokenCount: 1))
          )
        }
      }

      let id = UUID()
      let counter: ReceivedDataEntryCounter

      var capabilities: LanguageModelCapabilities { LanguageModelCapabilities([]) }

      var executorConfiguration: Configuration { Configuration(id: id) }

      nonisolated(nonsending) func supportsDataEntryType(_ type: UTType) async throws -> Bool {
        false
      }
    }

    @available(iOS 27.2, macOS 27.2, watchOS 27.2, visionOS 27.2, *)
    @available(tvOS, unavailable)
    struct MultiModelSwitchProfile: LanguageModelSession.DynamicProfile {
      let geminiModel: GeminiLanguageModel
      let fallbackModel: UnsupportedDataModel
      @SessionProperty(\.useFallbackModelForTest)
      var useFallback

      var body: some LanguageModelSession.DynamicProfile {
        Profile {
          Instructions("Be helpful.")
        }
        .model(useFallback ? (fallbackModel as any LanguageModel) : geminiModel)
        .historyTransform { entries in
          guard useFallback else { return entries }
          return entries.filter { entry in
            if case .data(let dataEntry) = entry {
              return GeminiDataEntryKind(contentType: dataEntry.contentType) == nil
            }
            return true
          }
        }
      }
    }

    struct PersistedReplayCase: Sendable, CustomTestStringConvertible {
      let label: String
      let targetPayloadResourceName: String
      let expectsReplay: Bool

      var testDescription: String { label }
    }

    // MARK: - Basic & Streaming

    @Test
    @available(iOS 27.2, macOS 27.2, watchOS 27.2, visionOS 27.2, *)
    func `basic grounded response populates grounding and emits no ServerToolContext`() async throws
    {
      let groundingMetadata = Shared.GroundingMetadata {
        $0.webSearchQueries = ["UEFA Euro 2024 winner"]
        $0.searchEntryPoint = Shared.SearchEntryPoint { $0.renderedContent = "<div>chips</div>" }
        $0.groundingChunks = [
          Shared.GroundingChunk {
            $0.web = Shared.WebChunk {
              $0.uri = "https://uefa.com"
              $0.title = "UEFA"
            }
          }
        ]
        $0.groundingSupports = [
          Shared.GroundingSupport {
            $0.segment = Shared.Segment {
              $0.endIndex = 5
              $0.text = "Spain"
            }
            $0.groundingChunkIndices = [0]
          }
        ]
      }
      let fixture = try Self.makeFixture(responses: [
        try Self.sse([
          Self.chunk(
            parts: [Shared.Part { $0.data = .text("Spain won Euro 2024.") }],
            groundingMetadata: groundingMetadata,
            usage: (5, 5, 10)
          )
        ])
      ])
      defer { fixture.tearDown() }
      let session = LanguageModelSession(model: fixture.model.builtInTools([.googleSearch]))

      let response = try await session.respond(to: "Who won UEFA Euro 2024?")

      let request = try #require(fixture.requests.first)
      #expect(request.tools == [Shared.Tool { $0.googleSearch = Shared.GoogleSearch() }])
      #expect(request.toolConfig == nil)
      let grounding = try #require(response.gemini.grounding)
      #expect(grounding.webSearchQueries == ["UEFA Euro 2024 winner"])
      #expect(grounding.searchSuggestions.map(\.renderedHTML) == ["<div>chips</div>"])
      #expect(grounding.sources.count == 1)
      let range = try #require(grounding.citations.first?.range(in: response.content))
      #expect(response.content[range] == "Spain")
      #expect(Self.dataEntries(of: .serverToolContext, in: session.transcript).isEmpty)
      #expect(Self.dataEntries(of: .grounding, in: session.transcript).map(\.id) == [grounding.id])
    }

    @Test
    @available(iOS 27.2, macOS 27.2, watchOS 27.2, visionOS 27.2, *)
    func `streaming with metadata-only final chunk delivers grounding via collect`() async throws {
      let metadata = Shared.GroundingMetadata {
        $0.webSearchQueries = ["latest swift"]
        $0.searchEntryPoint = Shared.SearchEntryPoint {
          $0.renderedContent = "<div>swift-chips</div>"
        }
        $0.groundingChunks = [
          Shared.GroundingChunk {
            $0.web = Shared.WebChunk {
              $0.uri = "https://swift.org"
              $0.title = "Swift"
            }
          }
        ]
        $0.groundingSupports = [
          Shared.GroundingSupport {
            $0.segment = Shared.Segment {
              $0.endIndex = 9
              $0.text = "Swift 6.4"
            }
            $0.groundingChunkIndices = [0]
          }
        ]
      }
      let fixture = try Self.makeFixture(responses: [
        try Self.sse([
          Self.chunk(parts: [Shared.Part { $0.data = .text("Swift ") }], finishReason: nil),
          Self.chunk(parts: [Shared.Part { $0.data = .text("6.4") }], finishReason: nil),
          Self.chunk(parts: nil, groundingMetadata: metadata, usage: (4, 3, 7)),
        ])
      ])
      defer { fixture.tearDown() }
      let session = LanguageModelSession(model: fixture.model.builtInTools([.googleSearch]))

      let stream = session.streamResponse(to: "Latest Swift release?")
      var snapshotCount = 0
      var observedSnapshotGroundings: [GeminiLanguageModel.Grounding] = []
      for try await snapshot in stream {
        snapshotCount += 1
        if let snapshotGrounding = snapshot.gemini.grounding {
          observedSnapshotGroundings.append(snapshotGrounding)
        }
      }
      let collected = try await stream.collect()

      #expect(snapshotCount >= 1)
      #expect(collected.content == "Swift 6.4")
      let grounding = try #require(collected.gemini.grounding)
      #expect(grounding.webSearchQueries == ["latest swift"])
      #expect(grounding.searchSuggestions.map(\.renderedHTML) == ["<div>swift-chips</div>"])
      for observed in observedSnapshotGroundings {
        #expect(observed == grounding)
      }
      #expect(session.transcript.gemini.groundings == [grounding])
    }

    // MARK: - Issue 1: Structured Output

    @Test
    @available(iOS 27.2, macOS 27.2, watchOS 27.2, visionOS 27.2, *)
    func `structured output on Developer API omits toolConfig and returns nil grounding`()
      async throws
    {
      let fixture = try Self.makeFixture(responses: [
        try Self.sse([Self.chunk(parts: [Shared.Part { $0.data = .text(#"{"winner":"Spain"}"#) }])])
      ])
      defer { fixture.tearDown() }
      let session = LanguageModelSession(model: fixture.model.builtInTools([.googleSearch]))

      let response = try await session.respond(to: "Winner?", generating: SearchAnswer.self)

      #expect(fixture.requests.first?.toolConfig == nil)
      #expect(fixture.requests.first?.generationConfig?.responseJSONSchema != nil)
      #expect(response.content.winner == "Spain")
      #expect(response.gemini.grounding == nil)
      #expect(Self.dataEntries(of: .serverToolContext, in: session.transcript).isEmpty)
    }

    @Test
    @available(iOS 27.2, macOS 27.2, watchOS 27.2, visionOS 27.2, *)
    func `structured output on Agent Platform returns queries and suggestions without sources`()
      async throws
    {
      let metadata = Shared.GroundingMetadata {
        $0.webSearchQueries = ["euro 2024 winner"]
        $0.searchEntryPoint = Shared.SearchEntryPoint { $0.renderedContent = "<div>ap-chips</div>" }
      }
      let fixture = try Self.makeFixture(
        payloadResourceName: "publishers/google/models/gemini-3.8-flash",
        responses: [
          try Self.sse([
            Self.chunk(
              parts: [Shared.Part { $0.data = .text(#"{"winner":"Spain"}"#) }],
              groundingMetadata: metadata
            )
          ])
        ]
      )
      defer { fixture.tearDown() }
      let session = LanguageModelSession(model: fixture.model.builtInTools([.googleSearch]))

      let response = try await session.respond(to: "Winner?", generating: SearchAnswer.self)

      #expect(fixture.requests.first?.toolConfig == nil)
      let grounding = try #require(response.gemini.grounding)
      #expect(grounding.webSearchQueries == ["euro 2024 winner"])
      #expect(grounding.searchSuggestions.map(\.renderedHTML) == ["<div>ap-chips</div>"])
      #expect(grounding.sources.isEmpty)
      #expect(grounding.citations.isEmpty)
    }

    // MARK: - Issues 2 & 3: Tool Combination

    @Test
    @available(iOS 27.2, macOS 27.2, watchOS 27.2, visionOS 27.2, *)
    func `tool combination merges Turn 1 fallback with Turn 2 groundingMetadata`() async throws {
      let turn2Metadata = Shared.GroundingMetadata {
        $0.webSearchQueries = ["Utqiagvik weather"]
        $0.searchEntryPoint = Shared.SearchEntryPoint { $0.renderedContent = "<div>T2 meta</div>" }
        $0.groundingChunks = [
          Shared.GroundingChunk {
            $0.web = Shared.WebChunk {
              $0.uri = "https://city.example"
              $0.title = "City"
            }
          }
        ]
        $0.groundingSupports = [
          Shared.GroundingSupport {
            $0.segment = Shared.Segment {
              $0.endIndex = 9
              $0.text = "Utqiagvik"
            }
            $0.groundingChunkIndices = [0]
          }
        ]
      }
      let fixture = try Self.makeFixture(responses: [
        try Self.developerAPITurn1SplitSSE(),
        try Self.sse([
          Self.chunk(
            parts: [Shared.Part { $0.data = .text("Utqiagvik is -10C.") }],
            groundingMetadata: turn2Metadata
          )
        ]),
      ])
      defer { fixture.tearDown() }
      let session = LanguageModelSession(
        model: fixture.model.builtInTools([.googleSearch]),
        tools: [WeatherTool()]
      )

      let response = try await session.respond(to: "Weather there?")

      #expect(fixture.requests.first?.toolConfig?.includeServerSideToolInvocations == true)
      let grounding = try #require(response.gemini.grounding)
      let entries = Self.dataEntries(of: .grounding, in: session.transcript)
      #expect(entries.count == 2)
      #expect(grounding.id == entries[1].id)
      #expect(grounding.webSearchQueries == ["northernmost US city", "Utqiagvik weather"])
      #expect(
        grounding.searchSuggestions.map(\.renderedHTML) == [
          "<div>T1 fallback</div>",
          "<div>T2 meta</div>",
        ]
      )
      #expect(grounding.citations.map(\.text) == ["Utqiagvik"])
    }

    @Test
    @available(iOS 27.2, macOS 27.2, watchOS 27.2, visionOS 27.2, *)
    func `tool combination keeps Turn 1 fallback when Turn 2 omits groundingMetadata`() async throws
    {
      let fixture = try Self.makeFixture(responses: [
        try Self.developerAPITurn1SplitSSE(),
        try Self.sse([Self.chunk(parts: [Shared.Part { $0.data = .text("Utqiagvik is -10C.") }])]),
      ])
      defer { fixture.tearDown() }
      let session = LanguageModelSession(
        model: fixture.model.builtInTools([.googleSearch]),
        tools: [WeatherTool()]
      )

      let response = try await session.respond(to: "Weather there?")

      let grounding = try #require(response.gemini.grounding)
      let entries = Self.dataEntries(of: .grounding, in: session.transcript)
      #expect(entries.count == 1)
      #expect(grounding.id == entries[0].id)
      #expect(grounding.webSearchQueries == ["northernmost US city"])
      #expect(grounding.searchSuggestions.map(\.renderedHTML) == ["<div>T1 fallback</div>"])
      #expect(grounding.citations.isEmpty)
    }

    @Test
    @available(iOS 27.2, macOS 27.2, watchOS 27.2, visionOS 27.2, *)
    func `tool combination handles Agent Platform empty toolResponse with Turn 1 metadata`()
      async throws
    {
      let metadata = Shared.GroundingMetadata {
        $0.webSearchQueries = ["q1"]
        $0.searchEntryPoint = Shared.SearchEntryPoint { $0.renderedContent = "<div>ap-t1</div>" }
        $0.groundingChunks = [
          Shared.GroundingChunk {
            $0.web = Shared.WebChunk {
              $0.uri = "https://oslo.example"
              $0.title = "Oslo"
              $0.domain = "oslo.example"
            }
          }
        ]
      }
      let fixture = try Self.makeFixture(
        payloadResourceName: "publishers/google/models/gemini-3.8-flash",
        responses: [
          try Self.sse([
            Self.chunk(parts: Self.searchAndWeatherParts(city: "Oslo"), groundingMetadata: metadata)
          ]),
          try Self.sse([Self.chunk(parts: [Shared.Part { $0.data = .text("Oslo is -10C.") }])]),
        ]
      )
      defer { fixture.tearDown() }
      let session = LanguageModelSession(
        model: fixture.model.builtInTools([.googleSearch]),
        tools: [WeatherTool()]
      )

      let response = try await session.respond(to: "Oslo weather?")

      let grounding = try #require(response.gemini.grounding)
      #expect(grounding.webSearchQueries == ["q1"])
      #expect(grounding.searchSuggestions.map(\.renderedHTML) == ["<div>ap-t1</div>"])
      #expect(grounding.sources.first?.domain == "oslo.example")
    }

    @Test
    @available(iOS 27.2, macOS 27.2, watchOS 27.2, visionOS 27.2, *)
    func `multiple search pairs with non-trailing missing-id functionCall replay verbatim`()
      async throws
    {
      let parts = [
        Shared.Part {
          $0.thought = true
          $0.data = .text("Plan.")
          $0.thoughtSignature = "sig-thought"
        },
        Self.searchCallPart(id: "s1", queries: ["q1", "q2"], signature: "sig-tc1"),
        Self.searchResponsePart(id: "s1", html: "<div>chips-1</div>", signature: "sig-tr1"),
        Shared.Part {
          $0.data = .functionCall(
            Shared.FunctionCall {
              $0.name = "getWeather"
              $0.args = ["city": .string("Oslo")]
            }
          )
        },
        Self.searchCallPart(id: "s2", queries: ["q2", "q3"], signature: "sig-tc2"),
        Self.searchResponsePart(id: "s2", html: "<div>chips-2</div>", signature: "sig-tr2"),
      ]
      let fixture = try Self.makeFixture(responses: [
        try Self.sse([Self.chunk(parts: parts)]),
        try Self.sse([Self.chunk(parts: [Shared.Part { $0.data = .text("Done.") }])]),
      ])
      defer { fixture.tearDown() }
      let session = LanguageModelSession(
        model: fixture.model.builtInTools([.googleSearch]),
        tools: [WeatherTool()]
      )

      let response = try await session.respond(to: "Check Oslo.")

      #expect(response.content == "Done.")
      #expect(GeminiRequestTranslator.toolCallingTurnCount(in: session.transcript) == 1)
      let turn2Request = try #require(fixture.requests.dropFirst().first)
      let modelTurnParts = try #require(turn2Request.contents?[1].parts)
      let functionResponsePart = try #require(turn2Request.contents?[2].parts?.first)
      #expect(modelTurnParts.count == 6)
      #expect(
        modelTurnParts.compactMap(\.thoughtSignature) == [
          "sig-thought", "sig-tc1", "sig-tr1", "sig-tc2", "sig-tr2",
        ]
      )
      if case .functionCall(let call) = modelTurnParts[3].data,
        case .functionResponse(let resp) = functionResponsePart.data
      {
        #expect(call.id != nil)
        #expect(call.id == resp.id)
      } else {
        Issue.record("Expected aligned functionCall and functionResponse.")
      }
      let grounding = try #require(response.gemini.grounding)
      #expect(grounding.webSearchQueries == ["q1", "q2", "q3"])
      #expect(
        grounding.searchSuggestions.map(\.renderedHTML) == [
          "<div>chips-1</div>",
          "<div>chips-2</div>",
        ]
      )
      let reasoningSignatures = session.transcript.compactMap { entry -> String? in
        guard case .reasoning(let reasoning) = entry, let sig = reasoning.signature else {
          return nil
        }
        return String(decoding: sig, as: UTF8.self)
      }
      #expect(reasoningSignatures == ["sig-thought"])
    }

    // MARK: - Issue 6: DynamicProfile, Persistence & Pruning

    @Test
    @available(iOS 27.2, macOS 27.2, watchOS 27.2, visionOS 27.2, *)
    func `DynamicProfile supports Turn 2 disallowed and Turn 3 search-off without flag`()
      async throws
    {
      let fixture = try Self.makeFixture(responses: [
        try Self.sse([Self.chunk(parts: Self.searchAndWeatherParts(city: "Oslo"))]),
        try Self.sse([Self.chunk(parts: [Shared.Part { $0.data = .text("It is -10C.") }])]),
        try Self.sse([Self.chunk(parts: [Shared.Part { $0.data = .text("No search used.") }])]),
      ])
      defer { fixture.tearDown() }
      let session = LanguageModelSession(
        profile: ToggleSearchAndDisallowProfile(baseModel: fixture.model)
      )

      _ = try await session.respond(to: "Oslo weather?")
      session.properties.isSearchEnabledForTest = false
      _ = try await session.respond(to: "Follow up without search.")

      #expect(fixture.requests.count == 3)
      let turn2 = fixture.requests[1]
      #expect(
        turn2.toolConfig?.functionCallingConfig?.mode == Shared.FunctionCallingConfig.Mode.none
      )
      #expect(turn2.toolConfig?.includeServerSideToolInvocations == true)
      #expect(turn2.tools?.contains { $0.googleSearch != nil } == true)
      let turn3 = fixture.requests[2]
      #expect(turn3.tools?.contains { $0.googleSearch != nil } == false)
      #expect(turn3.toolConfig?.includeServerSideToolInvocations == nil)
      #expect(
        Self.containsPart(in: turn3) {
          if case .toolCall = $0.data { true } else { false }
        }
      )
    }

    @Test
    @available(iOS 27.2, macOS 27.2, watchOS 27.2, visionOS 27.2, *)
    func `search-only with replayed context after removing hidden-schema tool omits toolConfig`()
      async throws
    {
      let fixture = try Self.makeFixture(responses: [
        try Self.sse([Self.chunk(parts: Self.searchAndWeatherParts(city: "Oslo"))]),
        try Self.sse([Self.chunk(parts: [Shared.Part { $0.data = .text("5C.") }])]),
        try Self.sse([Self.chunk(parts: [Shared.Part { $0.data = .text("Still searching.") }])]),
      ])
      defer { fixture.tearDown() }
      let session = LanguageModelSession(
        profile: RemovableToolProfile(model: fixture.model.builtInTools([.googleSearch]))
      )

      _ = try await session.respond(to: "Oslo weather?")
      session.properties.includeToolForTest = false
      _ = try await session.respond(to: "Search again.")

      #expect(fixture.requests.count == 3)
      let turn3 = fixture.requests[2]
      #expect(turn3.tools == [Shared.Tool { $0.googleSearch = Shared.GoogleSearch() }])
      #expect(turn3.toolConfig == nil)
      #expect(
        Self.containsPart(in: turn3) {
          if case .toolCall = $0.data { true } else { false }
        }
      )
    }

    @Test(arguments: [
      PersistedReplayCase(
        label: "sameModel",
        targetPayloadResourceName: "models/gemini-3.8-flash",
        expectsReplay: true
      ),
      PersistedReplayCase(
        label: "differentModel",
        targetPayloadResourceName: "models/gemini-3.5-flash",
        expectsReplay: false
      ),
      PersistedReplayCase(
        label: "agentPlatformPrefix",
        targetPayloadResourceName: "publishers/google/models/gemini-3.8-flash",
        expectsReplay: false
      ),
    ])
    @available(iOS 27.2, macOS 27.2, watchOS 27.2, visionOS 27.2, *)
    func `persisted Transcript replays only for matching payloadResourceName`(
      testCase: PersistedReplayCase
    ) async throws {
      let initialFixture = try Self.makeFixture(
        payloadResourceName: "models/gemini-3.8-flash",
        responses: [
          try Self.sse([Self.chunk(parts: Self.searchAndWeatherParts(city: "Oslo"))]),
          try Self.sse([Self.chunk(parts: [Shared.Part { $0.data = .text("-10C.") }])]),
        ]
      )
      defer { initialFixture.tearDown() }
      let initial = LanguageModelSession(
        model: initialFixture.model.builtInTools([.googleSearch]),
        tools: [WeatherTool()]
      )
      _ = try await initial.respond(to: "Oslo weather?")
      let restored = try JSONDecoder().decode(
        Transcript.self,
        from: try JSONEncoder().encode(initial.transcript)
      )
      let targetFixture = try Self.makeFixture(
        payloadResourceName: testCase.targetPayloadResourceName,
        responses: [try Self.sse([Self.chunk(parts: [Shared.Part { $0.data = .text("Ok.") }])])]
      )
      defer { targetFixture.tearDown() }
      let targetSession = LanguageModelSession(model: targetFixture.model, transcript: restored)

      _ = try await targetSession.respond(to: "Continue.")

      let replayed = Self.containsPart(in: targetFixture.requests.last) {
        if case .toolCall = $0.data { true } else { false }
      }
      #expect(replayed == testCase.expectsReplay)
    }

    @Test
    @available(iOS 27.2, macOS 27.2, watchOS 27.2, visionOS 27.2, *)
    func `dropping completed tool calls skips stale ServerToolContext and omits flag`() async throws
    {
      let fixture = try Self.makeFixture(responses: [
        try Self.sse([Self.chunk(parts: Self.searchAndWeatherParts(city: "Oslo"))]),
        try Self.sse([Self.chunk(parts: [Shared.Part { $0.data = .text("-10C.") }])]),
        try Self.sse([Self.chunk(parts: [Shared.Part { $0.data = .text("Clean.") }])]),
      ])
      defer { fixture.tearDown() }
      let session = LanguageModelSession(
        profile: DropCompletedToolCallsProfile(baseModel: fixture.model)
      )

      _ = try await session.respond(to: "Oslo weather?")
      session.properties.isSearchEnabledForTest = false
      _ = try await session.respond(to: "Next prompt.")

      #expect(fixture.requests.count == 3)
      #expect(
        Self.containsPart(in: fixture.requests[1]) {
          if case .toolCall = $0.data { true } else { false }
        }
      )
      let turn3 = fixture.requests[2]
      #expect(turn3.toolConfig?.includeServerSideToolInvocations == nil)
      let hasOrphanPart = Self.containsPart(in: turn3) { part in
        switch part.data {
        case .functionCall, .toolCall, .toolResponse:
          true
        default:
          false
        }
      }
      #expect(!hasOrphanPart)
    }

    // MARK: - Issue 7: Multi-Model Switching

    @Test
    @available(iOS 27.2, macOS 27.2, watchOS 27.2, visionOS 27.2, *)
    func `multi-model switch reflects Issue 7 historyTransform validation divergence`() async throws
    {
      let metadata = Shared.GroundingMetadata {
        $0.webSearchQueries = ["q"]
        $0.searchEntryPoint = Shared.SearchEntryPoint { $0.renderedContent = "<div>chips</div>" }
      }
      let fixture = try Self.makeFixture(responses: [
        try Self.sse([
          Self.chunk(
            parts: [Shared.Part { $0.data = .text("Grounded.") }],
            groundingMetadata: metadata
          )
        ])
      ])
      defer { fixture.tearDown() }
      let counter = ReceivedDataEntryCounter()
      let fallbackModel = UnsupportedDataModel(counter: counter)
      let session = LanguageModelSession(
        profile: MultiModelSwitchProfile(
          geminiModel: fixture.model.builtInTools([.googleSearch]),
          fallbackModel: fallbackModel
        )
      )
      _ = try await session.respond(to: "Search something.")
      session.properties.useFallbackModelForTest = true

      #if FoundationModelsFake
        do {
          _ = try await session.respond(to: "Switch to fallback.")
          Issue.record("Expected LanguageModelError.unsupportedTranscriptContent.")
        } catch LanguageModelError.unsupportedTranscriptContent {
          // Expected under FoundationModelsFake before historyTransform executes.
        } catch {
          Issue.record("Unexpected error thrown: \(error)")
        }
        let filteredEntries = session.transcript.filter { entry in
          if case .data(let dataEntry) = entry {
            return GeminiDataEntryKind(contentType: dataEntry.contentType) == nil
          }
          return true
        }
        let freshSession = LanguageModelSession(
          model: fallbackModel,
          transcript: Transcript(entries: filteredEntries)
        )
        let freshResponse = try await freshSession.respond(to: "Switch cleanly.")
        #expect(freshResponse.content == "Fallback ok")
        #expect(counter.count == 0)
      #else
        let fallbackResponse = try await session.respond(to: "Switch to fallback.")
        #expect(fallbackResponse.content == "Fallback ok")
        #expect(counter.count == 0)
        #expect(session.transcript.gemini.groundings.count == 1)
      #endif
    }

    // MARK: - Helpers

    @available(iOS 27.2, macOS 27.2, watchOS 27.2, visionOS 27.2, *)
    @available(tvOS, unavailable)
    private final class Fixture: Sendable {
      let model: GeminiLanguageModel
      let url: URL
      private let capturedRequests = Mutex<[GenerateContent.Request]>([])
      private let responseQueue: Mutex<[String]>

      var requests: [GenerateContent.Request] {
        capturedRequests.withLock { $0 }
      }

      func appendRequest(_ request: GenerateContent.Request) {
        capturedRequests.withLock { $0.append(request) }
      }

      func nextResponse() -> String? {
        responseQueue.withLock { queue in
          guard !queue.isEmpty else { return nil }
          return queue.removeFirst()
        }
      }

      func tearDown() {
        GoogleSearchMockURLProtocol.unregister(for: url)
      }

      init(model: GeminiLanguageModel, url: URL, responses: [String]) {
        self.model = model
        self.url = url
        self.responseQueue = Mutex(responses)
      }
    }

    @available(iOS 27.2, macOS 27.2, watchOS 27.2, visionOS 27.2, *)
    private static func makeFixture(
      payloadResourceName: String = "models/gemini-3.8-flash",
      responses: [String]
    ) throws -> Fixture {
      let urlResourceName = "models/gemini-search-test-\(UUID().uuidString)"
      let url = try #require(
        URL(
          string:
            "https://\(EndpointConfiguration.geminiDeveloperAPIHost)/"
            + "\(EndpointConfiguration.geminiDeveloperAPIVersion)/"
            + "\(urlResourceName):streamGenerateContent?alt=sse"
        )
      )
      let configuration = URLSessionConfiguration.ephemeral
      configuration.protocolClasses = [GoogleSearchMockURLProtocol.self]
      let model = GeminiLanguageModel(
        modelResource: ModelResource(
          modelID: ModelResource.gemini38FlashID,
          urlResourceName: urlResourceName,
          payloadResourceName: payloadResourceName
        ),
        endpointConfiguration: .geminiDeveloperAPI,
        configuration: configuration
      )
      let fixture = Fixture(model: model, url: url, responses: responses)
      GoogleSearchMockURLProtocol.register(for: url) { request in
        if let body = request.httpBodyData {
          let decoded = try JSONDecoder().decode(GenerateContent.Request.self, from: body)
          fixture.appendRequest(decoded)
        }
        guard let nextPayload = fixture.nextResponse() else {
          throw URLError(.badServerResponse)
        }
        let httpResponse = try HTTPURLResponse.mock(url: url, statusCode: 200)
        return (httpResponse, Data(nextPayload.utf8))
      }
      return fixture
    }

    private static func chunk(
      parts: [Shared.Part]?,
      finishReason: GenerateContent.Candidate.FinishReason? = .stop,
      groundingMetadata: Shared.GroundingMetadata? = nil,
      usage: (prompt: Int, candidates: Int, total: Int)? = nil
    ) -> GenerateContent.Response {
      GenerateContent.Response {
        $0.candidates = [
          GenerateContent.Candidate {
            if let parts {
              $0.content = Shared.Content {
                $0.role = "model"
                $0.parts = parts
              }
            }
            $0.finishReason = finishReason
            $0.groundingMetadata = groundingMetadata
          }
        ]
        if let usage {
          $0.usageMetadata = GenerateContent.UsageMetadata {
            $0.promptTokenCount = usage.prompt
            $0.candidatesTokenCount = usage.candidates
            $0.totalTokenCount = usage.total
          }
        }
      }
    }

    private static func sse(_ chunks: [GenerateContent.Response]) throws -> String {
      let encoder = JSONEncoder()
      return try chunks.map { response in
        let data = try encoder.encode(response)
        return "data: \(String(decoding: data, as: UTF8.self))\n\n"
      }.joined()
    }

    private static func searchCallPart(
      id: String,
      queries: [String],
      signature: String
    ) -> Shared.Part {
      Shared.Part {
        $0.data = .toolCall(
          Shared.ToolCall {
            $0.id = id
            $0.toolType = .googleSearchWeb
            $0.args = ["queries": .array(queries.map(Core.JSONValue.string))]
          }
        )
        $0.thoughtSignature = signature
      }
    }

    private static func searchResponsePart(
      id: String,
      html: String?,
      signature: String
    ) -> Shared.Part {
      Shared.Part {
        $0.data = .toolResponse(
          Shared.ToolResponse {
            $0.id = id
            $0.toolType = .googleSearchWeb
            $0.response = html.map { ["search_suggestions": .string($0)] } ?? [:]
          }
        )
        $0.thoughtSignature = signature
      }
    }

    private static func searchAndWeatherParts(city: String) -> [Shared.Part] {
      [
        searchCallPart(id: "s1", queries: ["q1"], signature: "sig-1"),
        searchResponsePart(id: "s1", html: nil, signature: "sig-2"),
        Shared.Part {
          $0.data = .functionCall(
            Shared.FunctionCall {
              $0.id = "f1"
              $0.name = "getWeather"
              $0.args = ["city": .string(city)]
            }
          )
          $0.thoughtSignature = "sig-3"
        },
      ]
    }

    private static func developerAPITurn1SplitSSE() throws -> String {
      try sse([
        chunk(parts: [
          searchCallPart(id: "s1", queries: ["northernmost US city"], signature: "sig-tc1"),
          searchResponsePart(id: "s1", html: "<div>T1 fallback</div>", signature: "sig-tr1"),
          Shared.Part {
            $0.data = .functionCall(
              Shared.FunctionCall {
                $0.id = "f1"
                $0.name = "getWeather"
                $0.args = ["city": .string("Utqiagvik")]
              }
            )
            $0.thoughtSignature = "sig-fc1"
          },
        ])
      ])
    }

    private static func containsPart(
      in request: GenerateContent.Request?,
      matching predicate: (Shared.Part) -> Bool
    ) -> Bool {
      request?.contents?.contains { content in
        content.parts?.contains(where: predicate) ?? false
      } ?? false
    }

    @available(iOS 27.2, macOS 27.2, watchOS 27.2, visionOS 27.2, *)
    private static func dataEntries(
      of kind: GeminiDataEntryKind,
      in transcript: Transcript
    ) -> [Transcript.DataEntry] {
      transcript.compactMap { entry in
        guard case .data(let dataEntry) = entry,
          GeminiDataEntryKind(contentType: dataEntry.contentType) == kind
        else {
          return nil
        }
        return dataEntry
      }
    }
  }
#endif  // compiler(>=6.4.2) && (FoundationModelsFake || canImport(FoundationModels))
