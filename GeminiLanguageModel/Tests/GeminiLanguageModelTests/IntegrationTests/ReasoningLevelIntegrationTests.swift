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

#if compiler(>=6.4) && (FoundationModelsFake || canImport(FoundationModels))
  import Foundation
  #if FoundationModelsFake
    import FoundationModelsFake
  #else
    import FoundationModels
  #endif
  import GeminiAPIClient
  import GeminiTestUtilities
  import Testing

  @testable import GeminiLanguageModel

  /// Integration tests for `ContextOptions.reasoningLevel` using `GeminiLanguageModel`.
  @Suite(
    .requireFoundationModels,
    .tags(.integration)
  )
  struct ReasoningLevelIntegrationTests {
    @Test(
      .requireIntegrationTestingBackend,
      arguments: IntegrationTestingBackend.availableBackends,
      [ContextOptions.ReasoningLevel.custom("minimal"), .light]
    )
    @available(macOS 27.0, iOS 27.0, watchOS 27.0, visionOS 27.0, *)
    func `session.respond succeeds with supported reasoning level`(
      backend: IntegrationTestingBackend,
      reasoningLevel: ContextOptions.ReasoningLevel
    ) async throws {
      let model = try await backend.makeModel(modelID: ModelResource.gemini35FlashLiteID)
      let session = LanguageModelSession(model: model)

      let response = try await session.respond(
        to: "Reply with the single word 'HELLO'.",
        contextOptions: ContextOptions(reasoningLevel: reasoningLevel)
      )

      #expect(!response.content.isEmpty)
      #expect(response.content.localizedCaseInsensitiveContains("HELLO"))
      #expect(response.usage.output.totalTokenCount > 0)
    }

    /// Verifies reasoning token count reporting under `.deep`.
    ///
    /// Forwarding of `thinkingLevel` itself is validated by the HTTP 400 cases below and by
    /// unit/mock-HTTP tests.
    @Test(
      .requireIntegrationTestingBackend,
      arguments: IntegrationTestingBackend.availableBackends
    )
    @available(macOS 27.0, iOS 27.0, watchOS 27.0, visionOS 27.0, *)
    func `session.respond reports reasoning tokens with deep reasoning level`(
      backend: IntegrationTestingBackend
    ) async throws {
      let model = try await backend.makeModel(modelID: ModelResource.gemini38FlashID)
      let session = LanguageModelSession(model: model)

      let response = try await session.respond(
        to: "What is 17 * 23? Reply with the number only.",
        contextOptions: ContextOptions(reasoningLevel: .deep)
      )

      #expect(!response.content.isEmpty)
      #expect(response.content.contains("391"))
      #expect(response.usage.output.totalTokenCount > 0)
      #expect(response.usage.output.reasoningTokenCount > 0)
    }

    /// A model and reasoning level combination expected to be rejected with HTTP 400.
    @available(macOS 27.0, iOS 27.0, watchOS 27.0, visionOS 27.0, *)
    @available(tvOS, unavailable)
    struct UnsupportedReasoningLevelCase: Sendable, CustomTestStringConvertible {
      /// The Gemini model identifier.
      let modelID: String

      /// The unsupported reasoning level to send.
      let reasoningLevel: ContextOptions.ReasoningLevel

      /// A description of the test case for test reports.
      let testDescription: String

      /// All model and reasoning level combinations expected to fail with HTTP 400.
      ///
      /// `minimal` on `gemini-3.8-flash` and `xhigh` on `gemini-3.5-flash-lite` depend on those
      /// pinned model IDs' supported `thinkingLevel` sets and should be updated if the pinned
      /// models change or add support. `not_a_real_level` is model-independent.
      static let all: [Self] = [
        Self(
          modelID: ModelResource.gemini38FlashID,
          reasoningLevel: .custom("minimal"),
          testDescription: "\(ModelResource.gemini38FlashID) / minimal"
        ),
        Self(
          modelID: ModelResource.gemini35FlashLiteID,
          reasoningLevel: .custom("xhigh"),
          testDescription: "\(ModelResource.gemini35FlashLiteID) / xhigh"
        ),
        Self(
          modelID: ModelResource.gemini35FlashLiteID,
          reasoningLevel: .custom("not_a_real_level"),
          testDescription: "\(ModelResource.gemini35FlashLiteID) / not_a_real_level"
        ),
      ]
    }

    @Test(
      .requireIntegrationTestingBackend,
      arguments: IntegrationTestingBackend.availableBackends,
      UnsupportedReasoningLevelCase.all
    )
    @available(macOS 27.0, iOS 27.0, watchOS 27.0, visionOS 27.0, *)
    func `session.respond throws HTTP 400 apiError for unsupported reasoning level`(
      backend: IntegrationTestingBackend,
      testCase: UnsupportedReasoningLevelCase
    ) async throws {
      let model = try await backend.makeModel(modelID: testCase.modelID)
      let session = LanguageModelSession(model: model)

      do {
        _ = try await session.respond(
          to: "Hello",
          contextOptions: ContextOptions(reasoningLevel: testCase.reasoningLevel)
        )
        Issue.record("Expected GeminiLanguageModel.Error.apiError.")
      } catch GeminiLanguageModel.Error.apiError(let apiError) {
        #expect(apiError.statusCode == 400)
        #expect(apiError.code == "INVALID_ARGUMENT")
      } catch {
        Issue.record("Unexpected error thrown: \(error)")
      }
    }
  }
#endif  // compiler(>=6.4) && (FoundationModelsFake || canImport(FoundationModels))
