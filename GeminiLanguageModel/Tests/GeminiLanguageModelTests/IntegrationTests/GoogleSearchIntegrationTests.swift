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
  import GeminiAPIClient
  import GeminiTestUtilities
  import Testing
  @_spi(GeminiWireTypes) import _GeminiGenerateContentWire

  @testable import GeminiLanguageModel

  @available(iOS 27.2, macOS 27.2, watchOS 27.2, visionOS 27.2, *)
  @available(tvOS, unavailable)
  private struct IntegrationSearchEnabledKey: SessionPropertyKey {
    static let defaultValue = true
  }

  @available(iOS 27.2, macOS 27.2, watchOS 27.2, visionOS 27.2, *)
  @available(tvOS, unavailable)
  private struct IntegrationIncludeToolKey: SessionPropertyKey {
    static let defaultValue = true
  }

  @available(iOS 27.2, macOS 27.2, watchOS 27.2, visionOS 27.2, *)
  @available(tvOS, unavailable)
  extension SessionPropertyValues {
    fileprivate var integrationSearchEnabled: Bool {
      get { self[IntegrationSearchEnabledKey.self] }
      set { self[IntegrationSearchEnabledKey.self] = newValue }
    }

    fileprivate var integrationIncludeTool: Bool {
      get { self[IntegrationIncludeToolKey.self] }
      set { self[IntegrationIncludeToolKey.self] = newValue }
    }
  }

  @Suite(.requireFoundationModels, .tags(.integration), .serialized, .timeLimit(.minutes(3)))
  struct GoogleSearchIntegrationTests {
    @Generable(description: "A brief report of current weather conditions")
    @available(iOS 27.2, macOS 27.2, watchOS 27.2, visionOS 27.2, *)
    @available(tvOS, unavailable)
    struct CurrentWeatherReport {
      var location: String
      var summary: String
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
        @Guide(description: "The city name to look up weather for")
        var city: String
      }

      func call(arguments: Arguments) async throws -> String {
        "The current weather in \(arguments.city) is -12°C and clear."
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
        @Guide(description: "The city name to look up weather for")
        var city: String
      }

      func call(arguments: Arguments) async throws -> String {
        "The current weather in \(arguments.city) is 4°C and overcast."
      }
    }

    @available(iOS 27.2, macOS 27.2, watchOS 27.2, visionOS 27.2, *)
    @available(tvOS, unavailable)
    struct ToggleSearchProfile: LanguageModelSession.DynamicProfile {
      let baseModel: GeminiLanguageModel
      @SessionProperty(\.integrationSearchEnabled)
      var isSearchEnabled
      @SessionProperty(\.history)
      var history

      var body: some LanguageModelSession.DynamicProfile {
        let hasToolOutput = history.contains {
          if case .toolOutput = $0 { return true }
          return false
        }
        Profile {
          Instructions(
            """
            Always use Google Search for live news or current facts, and always call the \
            getWeather tool when asked for a city's weather.
            """
          )
          WeatherTool()
        }
        .model(isSearchEnabled ? baseModel.builtInTools([.googleSearch]) : baseModel)
        .toolCallingMode(hasToolOutput ? .disallowed : .allowed)
      }
    }

    @available(iOS 27.2, macOS 27.2, watchOS 27.2, visionOS 27.2, *)
    @available(tvOS, unavailable)
    struct RemovableHiddenToolProfile: LanguageModelSession.DynamicProfile {
      let model: GeminiLanguageModel
      @SessionProperty(\.integrationIncludeTool)
      var includeTool

      var body: some LanguageModelSession.DynamicProfile {
        Profile {
          Instructions(
            """
            Always use Google Search for live news or current facts, and always call the \
            getWeather tool when asked for a city's weather.
            """
          )
          if includeTool {
            HiddenSchemaWeatherTool()
          }
        }
        .model(model)
      }
    }

    @Test(
      .requireIntegrationTestingBackend,
      arguments: IntegrationTestingBackend.availableBackends
    )
    @available(iOS 27.2, macOS 27.2, watchOS 27.2, visionOS 27.2, *)
    func `streaming Google Search delivers grounding via collect`(
      backend: IntegrationTestingBackend
    ) async throws {
      let model = try await backend.makeModel(modelID: ModelResource.gemini38FlashID)
        .builtInTools([.googleSearch])
      let session = LanguageModelSession(model: model)

      let stream = session.streamResponse(
        to: """
          Search the web for today's current weather in Tokyo and summarize it in one short \
          sentence.
          """
      )
      for try await _ in stream {}
      let response = try await stream.collect()

      #expect(!response.content.isEmpty)
      let grounding = try #require(response.gemini.grounding)
      #expect(!grounding.webSearchQueries.isEmpty)
      #expect(!grounding.searchSuggestions.isEmpty)
      #expect(!session.transcript.gemini.groundings.isEmpty)
    }

    @Test(
      .requireIntegrationTestingBackend,
      arguments: IntegrationTestingBackend.availableBackends
    )
    @available(iOS 27.2, macOS 27.2, watchOS 27.2, visionOS 27.2, *)
    func `structured output with Google Search demonstrates Issue 1`(
      backend: IntegrationTestingBackend
    ) async throws {
      let model = try await backend.makeModel(modelID: ModelResource.gemini38FlashID)
        .builtInTools([.googleSearch])
      let session = LanguageModelSession(model: model)

      let response = try await session.respond(
        to: "Search the web for today's current weather conditions in Reykjavik, Iceland.",
        generating: CurrentWeatherReport.self
      )

      #expect(!response.content.location.isEmpty)
      #expect(!response.content.summary.isEmpty)
      if Self.isDeveloperAPI(backend) {
        withKnownIssue(
          "Gemini Developer API omits groundingMetadata for structured output (Issue 1)."
        ) {
          #expect(response.gemini.grounding != nil)
        }
      } else {
        let grounding = try #require(response.gemini.grounding)
        #expect(!grounding.webSearchQueries.isEmpty)
        #expect(!grounding.searchSuggestions.isEmpty)
        withKnownIssue(
          "Agent Platform sometimes returns 0 grounding chunks for structured output (Issue 1).",
          isIntermittent: true
        ) {
          #expect(!grounding.sources.isEmpty)
        }
      }
    }

    @Test(
      .requireIntegrationTestingBackend,
      arguments: IntegrationTestingBackend.availableBackends
    )
    @available(iOS 27.2, macOS 27.2, watchOS 27.2, visionOS 27.2, *)
    func `Google Search combined with client tool demonstrates Issue 2`(
      backend: IntegrationTestingBackend
    ) async throws {
      let model = try await backend.makeModel(modelID: ModelResource.gemini38FlashID)
        .builtInTools([.googleSearch])
      let session = LanguageModelSession(model: model, tools: [WeatherTool()])

      let response = try await session.respond(
        to: """
          Search the web for today's latest NASA spaceflight news headline, and also call the \
          getWeather tool for city "Zurich". Summarize both in two short sentences.
          """
      )

      #expect(!response.content.isEmpty)
      Self.assertToolCombinationRecorded(in: response.transcriptEntries)
      let grounding = try #require(response.gemini.grounding)
      #expect(!grounding.webSearchQueries.isEmpty)
      #expect(!grounding.searchSuggestions.isEmpty)
      #expect(!response.transcriptEntries.gemini.groundings.isEmpty)
    }

    @Test(
      .requireIntegrationTestingBackend,
      arguments: IntegrationTestingBackend.availableBackends
    )
    @available(iOS 27.2, macOS 27.2, watchOS 27.2, visionOS 27.2, *)
    func `multi-byte citations resolve and demonstrate Issue 4 and Issue 5 domain`(
      backend: IntegrationTestingBackend
    ) async throws {
      let model = try await backend.makeModel(modelID: ModelResource.gemini38FlashID)
        .builtInTools([.googleSearch])
      let session = LanguageModelSession(model: model)

      let response = try await session.respond(
        to: """
          Search the web for today's current weather forecast and temperature in Utqiaġvik, \
          Alaska. Write two factual sentences reporting the temperature and conditions, including \
          the exact spelling Utqiaġvik, the US flag emoji 🇺🇸, and an en-dash –.
          """
      )

      #expect(!response.content.isEmpty)
      let grounding = try #require(response.gemini.grounding)
      #expect(!grounding.citations.isEmpty)
      for citation in grounding.citations {
        let range = try #require(citation.range(in: response.content))
        if let citedText = citation.text, !citedText.isEmpty {
          #expect(response.content[range] == citedText[...])
        }
      }
      if Self.isDeveloperAPI(backend), !grounding.sources.isEmpty {
        withKnownIssue(
          "Gemini Developer API can leave web.domain nil (Issue 5).",
          isIntermittent: true
        ) {
          #expect(!grounding.sources.allSatisfy { $0.domain == nil })
        }
      }
    }

    @Test(
      .requireIntegrationTestingBackend,
      arguments: IntegrationTestingBackend.availableBackends
    )
    @available(iOS 27.2, macOS 27.2, watchOS 27.2, visionOS 27.2, *)
    func `imageSearch returns 400 invalidArgument demonstrating Issue 5`(
      backend: IntegrationTestingBackend
    ) async throws {
      let client = GeminiAPIClient(
        modelResource: try backend.modelResource(modelID: ModelResource.gemini38FlashID),
        endpointConfiguration: backend.endpointConfiguration,
        headerProvider: try backend.makeHeaderProvider().map { HeaderProvider($0) }
      )
      let request = GenerateContent.Request {
        $0.contents = [
          Shared.Content {
            $0.role = "user"
            $0.parts = [Shared.Part { $0.data = .text("Find a photo of a red fox.") }]
          }
        ]
        $0.tools = [
          Shared.Tool {
            $0.googleSearch = Shared.GoogleSearch {
              $0.searchTypes = Shared.SearchTypes {
                $0.imageSearch = Shared.ImageSearch()
              }
            }
          }
        ]
      }

      do {
        let stream = try await client.generateContentStream(for: request)
        for try await _ in stream {}
        Issue.record("Expected GeminiAPIError.apiError (400 INVALID_ARGUMENT) for imageSearch.")
      } catch GeminiAPIError.apiError(let apiError) {
        #expect(apiError.code == 400)
        #expect(apiError.status == .invalidArgument)
      }
    }

    @Test(
      .requireIntegrationTestingBackend,
      arguments: IntegrationTestingBackend.availableBackends
    )
    @available(iOS 27.2, macOS 27.2, watchOS 27.2, visionOS 27.2, *)
    func `Turn 2 disallowed and Turn 3 search-off succeed demonstrating Issue 6`(
      backend: IntegrationTestingBackend
    ) async throws {
      let baseModel = try await backend.makeModel(modelID: ModelResource.gemini38FlashID)
      let payloadResourceName = try backend.modelResource(modelID: ModelResource.gemini38FlashID)
        .payloadResourceName
      let session = LanguageModelSession(profile: ToggleSearchProfile(baseModel: baseModel))

      let first = try await session.respond(
        to: """
          Search the web for today's latest NASA spaceflight news headline, and also call the \
          getWeather tool for city "Zurich". Summarize both briefly.
          """
      )
      Self.assertToolCombinationRecorded(in: first.transcriptEntries)
      try Self.assertServerToolContextReplays(
        in: session.transcript,
        modelResourceName: payloadResourceName
      )

      session.properties.integrationSearchEnabled = false
      let second = try await session.respond(
        to: """
          Without searching, reply in one short sentence saying whether Zurich's reported weather \
          is cold.
          """
      )

      #expect(!first.content.isEmpty)
      #expect(!second.content.isEmpty)
    }

    @Test(
      .requireIntegrationTestingBackend,
      arguments: IntegrationTestingBackend.availableBackends
    )
    @available(iOS 27.2, macOS 27.2, watchOS 27.2, visionOS 27.2, *)
    func `search-only with replayed context after removing tool demonstrates Issue 6`(
      backend: IntegrationTestingBackend
    ) async throws {
      let model = try await backend.makeModel(modelID: ModelResource.gemini38FlashID)
        .builtInTools([.googleSearch])
      let payloadResourceName = try backend.modelResource(modelID: ModelResource.gemini38FlashID)
        .payloadResourceName
      let session = LanguageModelSession(profile: RemovableHiddenToolProfile(model: model))

      let first = try await session.respond(
        to: """
          Search the web for today's latest NASA spaceflight news headline, and also call the \
          getWeather tool for city "Zurich". Summarize both briefly.
          """
      )
      Self.assertToolCombinationRecorded(in: first.transcriptEntries)
      try Self.assertServerToolContextReplays(
        in: session.transcript,
        modelResourceName: payloadResourceName
      )

      session.properties.integrationIncludeTool = false
      let second = try await session.respond(
        to: """
          Now search the web for the latest stable Swift release version as of today and state it \
          in one short sentence.
          """
      )

      #expect(!first.content.isEmpty)
      #expect(!second.content.isEmpty)
    }

    private static func isDeveloperAPI(_ backend: IntegrationTestingBackend) -> Bool {
      switch backend {
      case .developerAPI, .firebaseAILogicDeveloperAPI:
        true
      case .firebaseAILogicAgentPlatform:
        false
      }
    }

    @available(iOS 27.2, macOS 27.2, watchOS 27.2, visionOS 27.2, *)
    private static func assertToolCombinationRecorded(in entries: some Sequence<Transcript.Entry>) {
      var hasToolOutput = false
      var hasServerToolContext = false
      for entry in entries {
        switch entry {
        case .toolOutput:
          hasToolOutput = true
        case .data(let dataEntry)
        where GeminiDataEntryKind(contentType: dataEntry.contentType) == .serverToolContext:
          hasServerToolContext = true
        default:
          break
        }
      }
      #expect(hasToolOutput, "Expected client tool getWeather to execute.")
      #expect(hasServerToolContext, "Expected ServerToolContext data entry to be recorded.")
    }

    @available(iOS 27.2, macOS 27.2, watchOS 27.2, visionOS 27.2, *)
    private static func assertServerToolContextReplays(
      in transcript: Transcript,
      modelResourceName: String
    ) throws {
      let translated = try GeminiTranscriptTranslator.translate(
        transcript,
        modelResourceName: modelResourceName
      )
      let replaysToolCall = translated.contents.contains { content in
        content.parts?.contains {
          if case .toolCall = $0.data { return true }
          return false
        } ?? false
      }
      #expect(replaysToolCall, "Expected translated transcript to replay a .toolCall part.")
    }
  }
#endif  // compiler(>=6.4.2) && (FoundationModelsFake || canImport(FoundationModels))
