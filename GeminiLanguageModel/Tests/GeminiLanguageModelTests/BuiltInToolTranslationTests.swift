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
  #if canImport(UniformTypeIdentifiers)
    import UniformTypeIdentifiers
  #endif
  @_spi(GeminiWireTypes) import _GeminiGenerateContentWire

  @testable import GeminiLanguageModel

  @Suite(.requireFoundationModels)
  struct BuiltInToolTranslationTests {
    @Generable(description: "Arguments for looking up weather")
    @available(iOS 27.2, macOS 27.2, watchOS 27.2, visionOS 27.2, *)
    @available(tvOS, unavailable)
    struct WeatherArguments {
      var city: String
    }

    @Generable(description: "A structured answer")
    @available(iOS 27.2, macOS 27.2, watchOS 27.2, visionOS 27.2, *)
    @available(tvOS, unavailable)
    struct StructuredAnswer {
      var summary: String
    }

    enum CombinationModeCase: String, CaseIterable, Sendable, CustomTestStringConvertible {
      case unspecified
      case allowed
      case required

      var testDescription: String { rawValue }
    }

    enum ServerToolPartKind: String, CaseIterable, Sendable, CustomTestStringConvertible {
      case toolCall
      case toolResponse
      case executableCode
      case codeExecutionResult
      case text
      case functionCall
      case unrecognized

      var testDescription: String { rawValue }

      var expected: Bool {
        switch self {
        case .toolCall, .toolResponse, .executableCode, .codeExecutionResult:
          true
        case .text, .functionCall, .unrecognized:
          false
        }
      }

      var partData: Shared.Part.PartData {
        switch self {
        case .toolCall: .toolCall(Shared.ToolCall())
        case .toolResponse: .toolResponse(Shared.ToolResponse())
        case .executableCode: .executableCode(Shared.ExecutableCode())
        case .codeExecutionResult: .codeExecutionResult(Shared.CodeExecutionResult())
        case .text: .text("Hello")
        case .functionCall: .functionCall(Shared.FunctionCall { $0.name = "getWeather" })
        case .unrecognized: .unrecognized(["future": .string("x")])
        }
      }
    }

    enum ReplayRejectionCase: String, CaseIterable, Sendable, CustomTestStringConvertible {
      case duplicateContext
      case corruptSiblingContext
      case editedResponseText
      case missingReasoning
      case wrongToolName
      case wrongToolID
      case structuredResponseSegment
      case differentModelName
      case differentBackendPrefix
      case nilModelResourceName
      case unsupportedVersion
      case unknownBackend
      case emptyModel

      var testDescription: String { rawValue }
    }

    struct UTISupportCase: Sendable, CustomTestStringConvertible {
      let label: String
      let identifier: String
      let expected: Bool

      var testDescription: String { label }
    }

    // MARK: - BuiltInTool Configuration

    @Test
    @available(iOS 27.2, macOS 27.2, watchOS 27.2, visionOS 27.2, *)
    func `builtInTools deduplicates and preserves executorConfiguration with headerProvider`() {
      let baseModel = GeminiLanguageModel(
        modelResource: .gemini38Flash,
        endpointConfiguration: .geminiDeveloperAPI,
        headerProvider: { ["x-test": "value"] }
      )

      let updatedModel = baseModel.builtInTools([.googleSearch, .googleSearch])

      #expect(baseModel.builtInTools.isEmpty)
      #expect(updatedModel.builtInTools == [.googleSearch])
      #expect(updatedModel.builtInTools([]).builtInTools.isEmpty)
      #expect(updatedModel.executorConfiguration == baseModel.executorConfiguration)
      #expect(
        updatedModel.executorConfiguration.hashValue == baseModel.executorConfiguration.hashValue
      )
    }

    @Test
    @available(iOS 27.2, macOS 27.2, watchOS 27.2, visionOS 27.2, *)
    func `canonicalized deduplicates storage entries preserving order`() {
      let raw: [GeminiBuiltInToolStorage] = [.googleSearch, .googleSearch]

      let canonical = GeminiBuiltInToolStorage.canonicalized(raw)

      #expect(canonical == [.googleSearch])
      #expect(GeminiBuiltInToolStorage.canonicalized([]).isEmpty)
    }

    // MARK: - Request Translation & ToolConfig Matrix

    @Test
    @available(iOS 27.2, macOS 27.2, watchOS 27.2, visionOS 27.2, *)
    func `translate with neither built-in tools nor functions omits tools and toolConfig`() throws {
      let request = Self.makeRequest()

      let translated = try GeminiRequestTranslator.translate(
        request,
        isAtToolCallingTurnLimit: false,
        builtInTools: []
      )

      #expect(translated.tools == nil)
      #expect(translated.toolConfig == nil)
    }

    @Test
    @available(iOS 27.2, macOS 27.2, watchOS 27.2, visionOS 27.2, *)
    func `translate with search only omits toolConfig and deduplicates googleSearch`() throws {
      let request = Self.makeRequest()

      let translated = try GeminiRequestTranslator.translate(
        request,
        isAtToolCallingTurnLimit: false,
        builtInTools: [.googleSearch, .googleSearch]
      )

      let tools = try #require(translated.tools)
      #expect(tools == [Shared.Tool { $0.googleSearch = Shared.GoogleSearch() }])
      #expect(translated.toolConfig == nil)
    }

    @Test
    @available(iOS 27.2, macOS 27.2, watchOS 27.2, visionOS 27.2, *)
    func `translate with search only and schema omits toolConfig`() throws {
      let request = Self.makeRequest(schema: StructuredAnswer.generationSchema)

      let translated = try GeminiRequestTranslator.translate(
        request,
        isAtToolCallingTurnLimit: false,
        builtInTools: [.googleSearch]
      )

      let tools = try #require(translated.tools)
      #expect(tools == [Shared.Tool { $0.googleSearch = Shared.GoogleSearch() }])
      #expect(translated.toolConfig == nil)
      #expect(translated.generationConfig?.responseJSONSchema != nil)
    }

    @Test(arguments: CombinationModeCase.allCases)
    @available(iOS 27.2, macOS 27.2, watchOS 27.2, visionOS 27.2, *)
    func `translate with search and functions sets includeServerSideToolInvocations`(
      modeCase: CombinationModeCase
    ) throws {
      let mode: GenerationOptions.ToolCallingMode? =
        switch modeCase {
        case .unspecified: nil
        case .allowed: .allowed
        case .required: .required
        }
      let expectedMode: Shared.FunctionCallingConfig.Mode =
        switch modeCase {
        case .unspecified, .allowed: .validated
        case .required: .any
        }
      let request = Self.makeRequest(
        enabledTools: [Self.weatherToolDefinition],
        generationOptions: GenerationOptions(toolCallingMode: mode)
      )

      let translated = try GeminiRequestTranslator.translate(
        request,
        isAtToolCallingTurnLimit: false,
        builtInTools: [.googleSearch]
      )

      let tools = try #require(translated.tools)
      #expect(tools.count == 2)
      #expect(tools[0].functionDeclarations?.count == 1)
      #expect(tools[0].googleSearch == nil)
      #expect(tools[1].functionDeclarations == nil)
      #expect(tools[1].googleSearch == Shared.GoogleSearch())
      let toolConfig = try #require(translated.toolConfig)
      #expect(toolConfig.functionCallingConfig?.mode == expectedMode)
      #expect(toolConfig.includeServerSideToolInvocations == true)
    }

    @Test
    @available(iOS 27.2, macOS 27.2, watchOS 27.2, visionOS 27.2, *)
    func `translate with functions only omits includeServerSideToolInvocations`() throws {
      let request = Self.makeRequest(
        enabledTools: [Self.weatherToolDefinition],
        generationOptions: GenerationOptions(toolCallingMode: .allowed)
      )

      let translated = try GeminiRequestTranslator.translate(
        request,
        isAtToolCallingTurnLimit: false,
        builtInTools: []
      )

      let toolConfig = try #require(translated.toolConfig)
      #expect(toolConfig.functionCallingConfig?.mode == .validated)
      #expect(toolConfig.includeServerSideToolInvocations == nil)
    }

    @Test
    @available(iOS 27.2, macOS 27.2, watchOS 27.2, visionOS 27.2, *)
    func `translate with search and disallowed mode without prior tool calls omits toolConfig`()
      throws
    {
      let request = Self.makeRequest(
        enabledTools: [],
        generationOptions: GenerationOptions(toolCallingMode: .disallowed)
      )

      let translated = try GeminiRequestTranslator.translate(
        request,
        isAtToolCallingTurnLimit: false,
        builtInTools: [.googleSearch]
      )

      #expect(translated.tools == [Shared.Tool { $0.googleSearch = Shared.GoogleSearch() }])
      #expect(translated.toolConfig == nil)
    }

    @Test
    @available(iOS 27.2, macOS 27.2, watchOS 27.2, visionOS 27.2, *)
    func `translate with search and disallowed mode with prior tool calls sets mode none and flag`()
      throws
    {
      let request = Self.makeRequest(
        transcript: Self.transcriptWithPriorToolCall(toolDefinition: Self.weatherToolDefinition),
        enabledTools: [],
        generationOptions: GenerationOptions(toolCallingMode: .disallowed)
      )

      let translated = try GeminiRequestTranslator.translate(
        request,
        isAtToolCallingTurnLimit: false,
        builtInTools: [.googleSearch]
      )

      let tools = try #require(translated.tools)
      #expect(tools.count == 2)
      #expect(tools[0].functionDeclarations?.map(\.name) == ["getWeather"])
      #expect(tools[1].googleSearch == Shared.GoogleSearch())
      let toolConfig = try #require(translated.toolConfig)
      #expect(toolConfig.functionCallingConfig?.mode == Shared.FunctionCallingConfig.Mode.none)
      #expect(toolConfig.includeServerSideToolInvocations == true)
    }

    @Test
    @available(iOS 27.2, macOS 27.2, watchOS 27.2, visionOS 27.2, *)
    func `translate with search at tool-calling turn limit sets mode none and keeps googleSearch`()
      throws
    {
      let request = Self.makeRequest(
        transcript: Self.transcriptWithPriorToolCall(toolDefinition: Self.weatherToolDefinition),
        enabledTools: [Self.weatherToolDefinition],
        generationOptions: GenerationOptions(toolCallingMode: .required)
      )

      let translated = try GeminiRequestTranslator.translate(
        request,
        isAtToolCallingTurnLimit: true,
        builtInTools: [.googleSearch]
      )

      let tools = try #require(translated.tools)
      #expect(tools.count == 2)
      #expect(tools[0].functionDeclarations?.map(\.name) == ["getWeather"])
      #expect(tools[1].googleSearch == Shared.GoogleSearch())
      let toolConfig = try #require(translated.toolConfig)
      #expect(toolConfig.functionCallingConfig?.mode == Shared.FunctionCallingConfig.Mode.none)
      #expect(toolConfig.includeServerSideToolInvocations == true)
    }

    @Test
    @available(iOS 27.2, macOS 27.2, watchOS 27.2, visionOS 27.2, *)
    func `translate replays context without flag for search-only request`() throws {
      let (transcript, parts) = try Self.transcriptWithServerToolContext(includeInstructions: false)

      let translated = try GeminiRequestTranslator.translate(
        Self.makeRequest(transcript: transcript),
        isAtToolCallingTurnLimit: false,
        builtInTools: [.googleSearch],
        modelResourceName: Self.defaultModelName
      )

      #expect(translated.tools == [Shared.Tool { $0.googleSearch = Shared.GoogleSearch() }])
      #expect(translated.toolConfig == nil)
      #expect(translated.contents?[1].parts == parts)
    }

    @Test
    @available(iOS 27.2, macOS 27.2, watchOS 27.2, visionOS 27.2, *)
    func `translate replays context without flag for functions-only request`() throws {
      let (transcript, parts) = try Self.transcriptWithServerToolContext(includeInstructions: false)

      let translated = try GeminiRequestTranslator.translate(
        Self.makeRequest(
          transcript: transcript,
          enabledTools: [Self.weatherToolDefinition],
          generationOptions: GenerationOptions(toolCallingMode: .allowed)
        ),
        isAtToolCallingTurnLimit: false,
        builtInTools: [],
        modelResourceName: Self.defaultModelName
      )

      #expect(translated.toolConfig?.functionCallingConfig?.mode == .validated)
      #expect(translated.toolConfig?.includeServerSideToolInvocations == nil)
      #expect(translated.contents?[1].parts == parts)
    }

    @Test
    @available(iOS 27.2, macOS 27.2, watchOS 27.2, visionOS 27.2, *)
    func `translate replays context without flag for search-off without declarations`() throws {
      let (transcript, parts) = try Self.transcriptWithServerToolContext(includeInstructions: false)

      let translated = try GeminiRequestTranslator.translate(
        Self.makeRequest(transcript: transcript),
        isAtToolCallingTurnLimit: false,
        builtInTools: [],
        modelResourceName: Self.defaultModelName
      )

      #expect(translated.tools == nil)
      #expect(translated.toolConfig == nil)
      #expect(translated.contents?[1].parts == parts)
    }

    @Test
    @available(iOS 27.2, macOS 27.2, watchOS 27.2, visionOS 27.2, *)
    func `translate replays context without flag for search-off with best-effort declarations`()
      throws
    {
      let (transcript, parts) = try Self.transcriptWithServerToolContext(includeInstructions: true)

      let translated = try GeminiRequestTranslator.translate(
        Self.makeRequest(transcript: transcript),
        isAtToolCallingTurnLimit: false,
        builtInTools: [],
        modelResourceName: Self.defaultModelName
      )

      #expect(translated.tools?.count == 1)
      #expect(
        translated.toolConfig?.functionCallingConfig?.mode == Shared.FunctionCallingConfig.Mode.none
      )
      #expect(translated.toolConfig?.includeServerSideToolInvocations == nil)
      #expect(translated.contents?[1].parts == parts)
    }

    @Test
    @available(iOS 27.2, macOS 27.2, watchOS 27.2, visionOS 27.2, *)
    func `translateToolConfig omits toolConfig when no function declarations are present`() throws {
      let config = try GeminiRequestTranslator.translateToolConfig(
        toolCallingMode: .allowed,
        hasFunctionDeclarations: false,
        isFunctionCallingDisabled: false,
        includeServerSideToolInvocations: true
      )

      #expect(config == nil)
    }

    // MARK: - ModelTurnRecorder

    @Test
    @available(iOS 27.2, macOS 27.2, watchOS 27.2, visionOS 27.2, *)
    func `ModelTurnRecorder coalesces unsigned text and normalizes empty signature`() {
      var recorder = ModelTurnRecorder()

      recorder.record(
        Shared.Part {
          $0.data = .text("Think ")
          $0.thought = true
          $0.thoughtSignature = ""
        }
      )
      recorder.record(
        Shared.Part {
          $0.data = .text("more")
          $0.thought = true
        }
      )
      recorder.record(Shared.Part { $0.data = .text("Hello ") })
      recorder.record(Shared.Part { $0.data = .text("world") })

      #expect(recorder.parts.count == 2)
      #expect(recorder.parts[0].data == .text("Think more"))
      #expect(recorder.parts[0].thoughtSignature == nil)
      #expect(recorder.parts[1].data == .text("Hello world"))
      #expect(recorder.responseText == "Hello world")
      #expect(recorder.visibleTextPartCount == 1)
      #expect(recorder.logicalPartRanges[1] == 0..<11)
    }

    @Test
    @available(iOS 27.2, macOS 27.2, watchOS 27.2, visionOS 27.2, *)
    func `ModelTurnRecorder attaches empty-text signature only when thought polarity matches`() {
      var recorder = ModelTurnRecorder()
      recorder.record(
        Shared.Part {
          $0.data = .text("Think")
          $0.thought = true
        }
      )
      recorder.record(
        Shared.Part {
          $0.data = .text("")
          $0.thought = true
          $0.thoughtSignature = "sig-match"
        }
      )
      recorder.record(Shared.Part { $0.data = .text("Visible") })

      recorder.record(
        Shared.Part {
          $0.data = .text("")
          $0.thought = true
          $0.thoughtSignature = "sig-mismatch"
        }
      )

      #expect(recorder.parts.count == 3)
      #expect(recorder.parts[0].thoughtSignature == "sig-match")
      #expect(recorder.parts[1].thoughtSignature == nil)
      #expect(recorder.parts[2].data == .text(""))
      #expect(recorder.parts[2].thought == true)
      #expect(recorder.parts[2].thoughtSignature == "sig-mismatch")
    }

    @Test
    @available(iOS 27.2, macOS 27.2, watchOS 27.2, visionOS 27.2, *)
    func `ModelTurnRecorder attaches nil-data signature or appends empty thought`() {
      var recorder = ModelTurnRecorder()
      recorder.record(Shared.Part { $0.data = .text("Visible") })

      recorder.record(Shared.Part { $0.thoughtSignature = "sig-attached" })
      recorder.record(Shared.Part { $0.thoughtSignature = "sig-orphan" })

      #expect(recorder.parts.count == 2)
      #expect(recorder.parts[0].thoughtSignature == "sig-attached")
      #expect(recorder.parts[1].data == .text(""))
      #expect(recorder.parts[1].thought == true)
      #expect(recorder.parts[1].thoughtSignature == "sig-orphan")
    }

    @Test
    @available(iOS 27.2, macOS 27.2, watchOS 27.2, visionOS 27.2, *)
    func `ModelTurnRecorder isolates signed and auxiliary-metadata parts`() {
      var recorder = ModelTurnRecorder()

      recorder.record(Shared.Part { $0.data = .text("A") })
      recorder.record(
        Shared.Part {
          $0.data = .text("B")
          $0.thoughtSignature = "sig-b"
        }
      )
      recorder.record(
        Shared.Part {
          $0.data = .text("C")
          $0.partMetadata = ["k": .string("v")]
        }
      )
      recorder.record(Shared.Part { $0.data = .text("D") })
      recorder.record(Shared.Part { $0.data = .text("") })
      recorder.record(Shared.Part())
      recorder.record(
        Shared.Part {
          $0.data = .text("")
          $0.partMetadata = ["keep": .bool(true)]
        }
      )

      #expect(recorder.parts.count == 5)
      #expect(recorder.visibleTextPartCount == 4)
      #expect(recorder.responseText == "ABCD")
      #expect(recorder.logicalPartRanges[0] == 0..<1)
      #expect(recorder.logicalPartRanges[1] == 1..<2)
      #expect(recorder.logicalPartRanges[2] == 2..<3)
      #expect(recorder.logicalPartRanges[3] == 3..<4)
      #expect(recorder.parts[4].partMetadata == ["keep": .bool(true)])
    }

    @Test
    @available(iOS 27.2, macOS 27.2, watchOS 27.2, visionOS 27.2, *)
    func `ModelTurnRecorder aligns functionCall ID with emitted callID`() {
      var recorder = ModelTurnRecorder()

      recorder.record(
        Shared.Part {
          $0.data = .functionCall(Shared.FunctionCall { $0.name = "getWeather" })
          $0.thoughtSignature = "sig-fc"
        },
        functionCallID: "generated-id"
      )

      if case .functionCall(let call) = recorder.parts.first?.data {
        #expect(call.id == "generated-id")
        #expect(call.name == "getWeather")
      } else {
        Issue.record("Expected aligned functionCall part.")
      }
    }

    @Test(arguments: ServerToolPartKind.allCases)
    @available(iOS 27.2, macOS 27.2, watchOS 27.2, visionOS 27.2, *)
    func `ModelTurnRecorder tracks containsServerToolParts via single predicate`(
      kind: ServerToolPartKind
    ) {
      var recorder = ModelTurnRecorder()

      recorder.record(Shared.Part { $0.data = kind.partData })

      #expect(recorder.containsServerToolParts == kind.expected)
    }

    // MARK: - ServerToolContextReplay & Transcript Translation

    @Test
    @available(iOS 27.2, macOS 27.2, watchOS 27.2, visionOS 27.2, *)
    func `ServerToolContextReplay replays active tool loop after dropping completed tool calls`()
      throws
    {
      let fixture = try Self.makeReplayFixture()
      let entries: [Transcript.Entry] = [
        fixture.prompt, fixture.reasoning, fixture.response, fixture.toolCalls,
        .data(fixture.grounding), .data(fixture.context), fixture.toolOutput,
      ]
      let pruned = Self.dropCompletedToolCalls(entries)

      let replay = ServerToolContextReplay(
        entries: pruned,
        modelResourceName: Self.defaultModelName
      )

      #expect(replay.replacementParts[1] == fixture.recordedParts)
    }

    @Test
    @available(iOS 27.2, macOS 27.2, watchOS 27.2, visionOS 27.2, *)
    func `ServerToolContextReplay rejects context when trailing response drops mid-loop call`()
      throws
    {
      let fixture = try Self.makeReplayFixture()
      let entries: [Transcript.Entry] = [
        fixture.prompt, fixture.reasoning, fixture.toolCalls, fixture.response,
        .data(fixture.grounding), .data(fixture.context), fixture.toolOutput,
      ]
      let pruned = Self.dropCompletedToolCalls(entries)

      let replay = ServerToolContextReplay(
        entries: pruned,
        modelResourceName: Self.defaultModelName
      )

      #expect(replay.replacementParts.isEmpty)
    }

    @Test
    @available(iOS 27.2, macOS 27.2, watchOS 27.2, visionOS 27.2, *)
    func `ServerToolContextReplay skips stale context post-response without orphan functionCall`()
      throws
    {
      let fixture = try Self.makeReplayFixture()
      let finalResponse = Transcript.Entry.response(
        Transcript.Response(
          id: "resp-2",
          segments: [.text(Transcript.TextSegment(content: "Done."))]
        )
      )
      let pruned = Self.dropCompletedToolCalls([
        fixture.prompt, fixture.reasoning, fixture.response, fixture.toolCalls,
        .data(fixture.grounding), .data(fixture.context), fixture.toolOutput, finalResponse,
        fixture.prompt,
      ])

      let translated = try GeminiRequestTranslator.translate(
        Self.makeRequest(transcript: Transcript(entries: pruned)),
        isAtToolCallingTurnLimit: false,
        builtInTools: [],
        modelResourceName: Self.defaultModelName
      )

      #expect(translated.toolConfig == nil)
      let hasOrphanCall =
        translated.contents?.contains { content in
          content.parts?.contains {
            if case .functionCall = $0.data { return true }
            return false
          } ?? false
        } ?? false
      #expect(!hasOrphanCall)
    }

    @Test(arguments: ReplayRejectionCase.allCases)
    @available(iOS 27.2, macOS 27.2, watchOS 27.2, visionOS 27.2, *)
    func `ServerToolContextReplay rejects mismatched or invalid context`(
      rejection: ReplayRejectionCase
    ) throws {
      let (entries, targetModel) = try Self.makeReplayRejectionEntries(for: rejection)

      let replay = ServerToolContextReplay(entries: entries, modelResourceName: targetModel)

      #expect(replay.replacementParts.isEmpty)
    }

    @Test
    @available(iOS 27.2, macOS 27.2, watchOS 27.2, visionOS 27.2, *)
    func `translator skips grounding without flushing pending reasoning signature`() throws {
      let grounding = GeminiLanguageModel.Grounding(
        id: "g-1",
        searchSuggestions: [],
        webSearchQueries: ["q"],
        sources: [],
        citations: [],
        responseEntryID: "r-1"
      ).transcriptRepresentation
      let transcript = Transcript(entries: [
        .prompt(Transcript.Prompt(segments: [.text(Transcript.TextSegment(content: "Hi"))])),
        .reasoning(Transcript.Reasoning(segments: [], signature: Data("sig-resp".utf8))),
        .data(grounding),
        .response(
          Transcript.Response(id: "r-1", segments: [.text(Transcript.TextSegment(content: "Hey"))])
        ),
      ])

      let translated = try GeminiTranscriptTranslator.translate(transcript)

      let modelParts = try #require(translated.contents[1].parts)
      #expect(modelParts.count == 1)
      #expect(modelParts[0].data == .text("Hey"))
      #expect(modelParts[0].thoughtSignature == "sig-resp")
    }

    @Test
    @available(iOS 27.2, macOS 27.2, watchOS 27.2, visionOS 27.2, *)
    func `translator throws unsupportedTranscriptContent for unknown data entry`() throws {
      let unknownEntry = Transcript.DataEntry(
        id: "u-1",
        contentType: UTType(exportedAs: "com.example.unknown", conformingTo: .json),
        content: Data("{}".utf8)
      )
      let transcript = Transcript(entries: [.data(unknownEntry)])

      do {
        _ = try GeminiTranscriptTranslator.translate(transcript)
        Issue.record("Expected LanguageModelError.unsupportedTranscriptContent.")
      } catch LanguageModelError.unsupportedTranscriptContent(let context) {
        #expect(context.unsupportedContent == [.data(unknownEntry)])
      } catch {
        Issue.record("Unexpected error thrown: \(error)")
      }
    }

    @Test(arguments: [
      UTISupportCase(
        label: "grounding",
        identifier: "com.google.gemini.language-model.grounding",
        expected: true
      ),
      UTISupportCase(
        label: "serverToolContext",
        identifier: "com.google.gemini.language-model.server-tool-context",
        expected: true
      ),
      UTISupportCase(
        label: "uppercaseGrounding",
        identifier: "COM.GOOGLE.GEMINI.LANGUAGE-MODEL.GROUNDING",
        expected: true
      ),
      UTISupportCase(
        label: "uppercaseServerToolContext",
        identifier: "COM.GOOGLE.GEMINI.LANGUAGE-MODEL.SERVER-TOOL-CONTEXT",
        expected: true
      ),
      UTISupportCase(label: "unknown", identifier: "com.example.custom", expected: false),
      UTISupportCase(label: "publicJSON", identifier: "public.json", expected: false),
    ])
    @available(iOS 27.2, macOS 27.2, watchOS 27.2, visionOS 27.2, *)
    func `supportsDataEntryType matches Gemini UTIs case-insensitively`(
      testCase: UTISupportCase
    ) async throws {
      let model = GeminiLanguageModel(
        modelResource: .gemini38Flash,
        endpointConfiguration: .geminiDeveloperAPI
      )
      let contentType = UTType(exportedAs: testCase.identifier, conformingTo: .json)

      let supported = try await model.supportsDataEntryType(contentType)

      #expect(supported == testCase.expected)
    }

    // MARK: - Helpers

    private static let defaultModelName = "models/gemini-3.8-flash"

    @available(iOS 27.2, macOS 27.2, watchOS 27.2, visionOS 27.2, *)
    private struct ReplayFixture {
      let recordedParts: [Shared.Part]
      let context: Transcript.DataEntry
      let grounding: Transcript.DataEntry
      let prompt: Transcript.Entry
      let reasoning: Transcript.Entry
      let response: Transcript.Entry
      let toolCalls: Transcript.Entry
      let toolOutput: Transcript.Entry
    }

    @available(iOS 27.2, macOS 27.2, watchOS 27.2, visionOS 27.2, *)
    private static var weatherToolDefinition: Transcript.ToolDefinition {
      Transcript.ToolDefinition(
        name: "getWeather",
        description: "Get the current weather for a city.",
        parameters: WeatherArguments.generationSchema
      )
    }

    @available(iOS 27.2, macOS 27.2, watchOS 27.2, visionOS 27.2, *)
    private static func makeRequest(
      transcript: Transcript = Transcript(entries: [
        .prompt(Transcript.Prompt(segments: [.text(Transcript.TextSegment(content: "Hello"))]))
      ]),
      enabledTools: [Transcript.ToolDefinition] = [],
      schema: GenerationSchema? = nil,
      generationOptions: GenerationOptions = GenerationOptions()
    ) -> LanguageModelExecutorGenerationRequest {
      LanguageModelExecutorGenerationRequest(
        id: UUID(),
        transcript: transcript,
        enabledTools: enabledTools,
        schema: schema,
        generationOptions: generationOptions,
        contextOptions: ContextOptions(),
        metadata: [:]
      )
    }

    @available(iOS 27.2, macOS 27.2, watchOS 27.2, visionOS 27.2, *)
    private static func transcriptWithPriorToolCall(
      toolDefinition: Transcript.ToolDefinition
    ) -> Transcript {
      let call = Transcript.ToolCall(
        id: "call-1",
        toolName: toolDefinition.name,
        arguments: GeneratedContent(properties: ["city": "Paris"])
      )
      return Transcript(entries: [
        .instructions(
          Transcript.Instructions(
            segments: [.text(Transcript.TextSegment(content: "Be helpful."))],
            toolDefinitions: [toolDefinition]
          )
        ),
        .prompt(
          Transcript.Prompt(segments: [.text(Transcript.TextSegment(content: "Weather?"))])
        ),
        .toolCalls(Transcript.ToolCalls(id: "calls-1", [call])),
        .toolOutput(
          Transcript.ToolOutput(
            id: "call-1",
            toolName: toolDefinition.name,
            segments: [.text(Transcript.TextSegment(content: "Sunny."))]
          )
        ),
      ])
    }

    @available(iOS 27.2, macOS 27.2, watchOS 27.2, visionOS 27.2, *)
    private static func transcriptWithServerToolContext(
      includeInstructions: Bool
    ) throws -> (Transcript, [Shared.Part]) {
      let parts = [
        Shared.Part {
          $0.data = .toolCall(
            Shared.ToolCall {
              $0.id = "s-1"
              $0.toolType = .googleSearchWeb
              $0.args = ["queries": .array([.string("swift")])]
            }
          )
          $0.thoughtSignature = "sig-tc"
        },
        Shared.Part {
          $0.data = .toolResponse(
            Shared.ToolResponse {
              $0.id = "s-1"
              $0.toolType = .googleSearchWeb
              $0.response = [:]
            }
          )
          $0.thoughtSignature = "sig-tr"
        },
        Shared.Part {
          $0.data = .functionCall(
            Shared.FunctionCall {
              $0.id = "call-1"
              $0.name = "getWeather"
            }
          )
          $0.thoughtSignature = "sig-fc"
        },
      ]
      let contextEntry = try makeContextEntry(model: defaultModelName, parts: parts)
      let call = Transcript.ToolCall(
        id: "call-1",
        toolName: "getWeather",
        arguments: GeneratedContent(properties: [:])
      )
      var entries: [Transcript.Entry] = []
      if includeInstructions {
        entries.append(
          .instructions(
            Transcript.Instructions(
              segments: [.text(Transcript.TextSegment(content: "System"))],
              toolDefinitions: [weatherToolDefinition]
            )
          )
        )
      }
      entries.append(contentsOf: [
        .prompt(Transcript.Prompt(segments: [.text(Transcript.TextSegment(content: "Hi"))])),
        .toolCalls(Transcript.ToolCalls(id: "tc-1", [call])),
        .data(contextEntry),
        .toolOutput(
          Transcript.ToolOutput(
            id: "call-1",
            toolName: "getWeather",
            segments: [.text(Transcript.TextSegment(content: "20C"))]
          )
        ),
      ])
      return (Transcript(entries: entries), parts)
    }

    @available(iOS 27.2, macOS 27.2, watchOS 27.2, visionOS 27.2, *)
    private static func makeReplayFixture() throws -> ReplayFixture {
      let recordedParts = [
        Shared.Part {
          $0.data = .text("Think")
          $0.thought = true
          $0.thoughtSignature = "sig-r"
        },
        Shared.Part {
          $0.data = .toolCall(
            Shared.ToolCall {
              $0.id = "s-1"
              $0.toolType = .googleSearchWeb
            }
          )
          $0.thoughtSignature = "sig-s"
        },
        Shared.Part { $0.data = .text("Checking.") },
        Shared.Part {
          $0.data = .functionCall(
            Shared.FunctionCall {
              $0.id = "c-1"
              $0.name = "getWeather"
            }
          )
          $0.thoughtSignature = "sig-f"
        },
      ]
      let toolCall = Transcript.ToolCall(
        id: "c-1",
        toolName: "getWeather",
        arguments: GeneratedContent(properties: [:])
      )
      return ReplayFixture(
        recordedParts: recordedParts,
        context: try makeContextEntry(model: defaultModelName, parts: recordedParts),
        grounding: GeminiLanguageModel.Grounding(
          id: "g-1",
          searchSuggestions: [],
          webSearchQueries: ["q"],
          sources: [],
          citations: [],
          responseEntryID: "resp-1"
        ).transcriptRepresentation,
        prompt: .prompt(
          Transcript.Prompt(segments: [.text(Transcript.TextSegment(content: "Hi"))])
        ),
        reasoning: .reasoning(
          Transcript.Reasoning(segments: [.text(Transcript.TextSegment(content: "Think"))])
        ),
        response: .response(
          Transcript.Response(
            id: "resp-1",
            segments: [.text(Transcript.TextSegment(content: "Checking."))]
          )
        ),
        toolCalls: .toolCalls(Transcript.ToolCalls(id: "tc-1", [toolCall])),
        toolOutput: .toolOutput(
          Transcript.ToolOutput(
            id: "c-1",
            toolName: "getWeather",
            segments: [.text(Transcript.TextSegment(content: "20C"))]
          )
        )
      )
    }

    @available(iOS 27.2, macOS 27.2, watchOS 27.2, visionOS 27.2, *)
    private static func makeReplayRejectionEntries(
      for rejection: ReplayRejectionCase
    ) throws -> ([Transcript.Entry], String?) {
      let fixture = try makeReplayFixture()
      let base: [Transcript.Entry] = [
        fixture.reasoning, fixture.response, fixture.toolCalls, .data(fixture.context),
      ]
      switch rejection {
      case .duplicateContext:
        return (base + [.data(fixture.context)], defaultModelName)
      case .corruptSiblingContext:
        return (base + [.data(rawContextEntry("{bad"))], defaultModelName)
      case .editedResponseText:
        let edited = Transcript.Entry.response(
          Transcript.Response(segments: [.text(Transcript.TextSegment(content: "Edited."))])
        )
        return (
          [fixture.reasoning, edited, fixture.toolCalls, .data(fixture.context)],
          defaultModelName
        )
      case .missingReasoning:
        return ([fixture.response, fixture.toolCalls, .data(fixture.context)], defaultModelName)
      case .wrongToolName:
        let call = Transcript.ToolCall(
          id: "c-1",
          toolName: "otherTool",
          arguments: GeneratedContent(properties: [:])
        )
        return (
          [
            fixture.reasoning, fixture.response,
            .toolCalls(Transcript.ToolCalls(id: "tc-1", [call])), .data(fixture.context),
          ],
          defaultModelName
        )
      case .wrongToolID:
        let call = Transcript.ToolCall(
          id: "c-wrong",
          toolName: "getWeather",
          arguments: GeneratedContent(properties: [:])
        )
        return (
          [
            fixture.reasoning, fixture.response,
            .toolCalls(Transcript.ToolCalls(id: "tc-1", [call])), .data(fixture.context),
          ],
          defaultModelName
        )
      case .structuredResponseSegment:
        let structured = Transcript.Entry.response(
          Transcript.Response(
            segments: [
              .structure(
                Transcript.StructuredSegment(
                  id: "seg-1",
                  schemaName: "Checking",
                  content: GeneratedContent(properties: ["text": "Checking."])
                )
              )
            ]
          )
        )
        return (
          [fixture.reasoning, structured, fixture.toolCalls, .data(fixture.context)],
          defaultModelName
        )
      case .differentModelName:
        return (base, "models/other")
      case .differentBackendPrefix:
        return (base, "publishers/google/\(defaultModelName)")
      case .nilModelResourceName:
        return (base, nil)
      case .unsupportedVersion:
        let json =
          #"{"backend":"generateContent","model":"models/gemini-3.8-flash","parts":[],"version":2}"#
        return ([.data(rawContextEntry(json))], defaultModelName)
      case .unknownBackend:
        let json =
          #"{"backend":"interactions","model":"models/gemini-3.8-flash","parts":[],"version":1}"#
        return ([.data(rawContextEntry(json))], defaultModelName)
      case .emptyModel:
        let json = #"{"backend":"generateContent","model":"","parts":[],"version":1}"#
        return ([.data(rawContextEntry(json))], defaultModelName)
      }
    }

    @available(iOS 27.2, macOS 27.2, watchOS 27.2, visionOS 27.2, *)
    private static func makeContextEntry(
      model: String,
      parts: [Shared.Part]
    ) throws -> Transcript.DataEntry {
      Transcript.DataEntry(
        id: "ctx-\(UUID().uuidString)",
        contentType: GeminiDataEntryKind.serverToolContext.contentType,
        content: try ServerToolContext(model: model, parts: parts).encoded()
      )
    }

    @available(iOS 27.2, macOS 27.2, watchOS 27.2, visionOS 27.2, *)
    private static func rawContextEntry(_ json: String) -> Transcript.DataEntry {
      Transcript.DataEntry(
        id: "raw-\(UUID().uuidString)",
        contentType: GeminiDataEntryKind.serverToolContext.contentType,
        content: Data(json.utf8)
      )
    }

    @available(iOS 27.2, macOS 27.2, watchOS 27.2, visionOS 27.2, *)
    private static func dropCompletedToolCalls(_ history: [Transcript.Entry]) -> [Transcript.Entry]
    {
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
#endif  // compiler(>=6.4.2) && (FoundationModelsFake || canImport(FoundationModels))
