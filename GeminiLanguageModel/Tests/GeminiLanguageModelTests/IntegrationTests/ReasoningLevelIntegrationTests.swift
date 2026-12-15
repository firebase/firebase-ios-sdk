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
      let model = try await backend.makeModel()
      let session = LanguageModelSession(model: model)

      let response = try await session.respond(
        to: "Reply with the single word 'HELLO'.",
        contextOptions: ContextOptions(reasoningLevel: reasoningLevel)
      )

      #expect(!response.content.isEmpty)
      #expect(response.content.localizedCaseInsensitiveContains("HELLO"))
      #expect(response.usage.output.totalTokenCount > 0)
    }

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

    @Test(
      .requireIntegrationTestingBackend,
      arguments: IntegrationTestingBackend.availableBackends
    )
    @available(macOS 27.0, iOS 27.0, watchOS 27.0, visionOS 27.0, *)
    func `session.respond throws HTTP 400 apiError when model rejects custom minimal level`(
      backend: IntegrationTestingBackend
    ) async throws {
      let model = try await backend.makeModel(modelID: ModelResource.gemini38FlashID)
      let session = LanguageModelSession(model: model)

      do {
        _ = try await session.respond(
          to: "Hello",
          contextOptions: ContextOptions(reasoningLevel: .custom("minimal"))
        )
        Issue.record("Expected GeminiLanguageModel.Error.apiError.")
      } catch GeminiLanguageModel.Error.apiError(let apiError) {
        #expect(apiError.statusCode == 400)
      } catch {
        Issue.record("Unexpected error thrown: \(error)")
      }
    }

    @Test(
      .requireIntegrationTestingBackend,
      arguments: IntegrationTestingBackend.availableBackends
    )
    @available(macOS 27.0, iOS 27.0, watchOS 27.0, visionOS 27.0, *)
    func `session.respond throws HTTP 400 apiError when model rejects custom xhigh level`(
      backend: IntegrationTestingBackend
    ) async throws {
      let model = try await backend.makeModel()
      let session = LanguageModelSession(model: model)

      do {
        _ = try await session.respond(
          to: "Hello",
          contextOptions: ContextOptions(reasoningLevel: .custom("xhigh"))
        )
        Issue.record("Expected GeminiLanguageModel.Error.apiError.")
      } catch GeminiLanguageModel.Error.apiError(let apiError) {
        #expect(apiError.statusCode == 400)
      } catch {
        Issue.record("Unexpected error thrown: \(error)")
      }
    }

    @Test(
      .requireIntegrationTestingBackend,
      arguments: IntegrationTestingBackend.availableBackends
    )
    @available(macOS 27.0, iOS 27.0, watchOS 27.0, visionOS 27.0, *)
    func `session.respond throws HTTP 400 apiError for unknown custom reasoning level`(
      backend: IntegrationTestingBackend
    ) async throws {
      let model = try await backend.makeModel()
      let session = LanguageModelSession(model: model)

      do {
        _ = try await session.respond(
          to: "Hello",
          contextOptions: ContextOptions(reasoningLevel: .custom("not_a_real_level"))
        )
        Issue.record("Expected GeminiLanguageModel.Error.apiError.")
      } catch GeminiLanguageModel.Error.apiError(let apiError) {
        #expect(apiError.statusCode == 400)
      } catch {
        Issue.record("Unexpected error thrown: \(error)")
      }
    }
  }
#endif  // compiler(>=6.4) && (FoundationModelsFake || canImport(FoundationModels))
