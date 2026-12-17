# GeminiLanguageModel Integration Tests

End-to-end integration tests validating `GeminiLanguageModel` sessions against
remote Gemini and Firebase AI Logic backends.

## Quick Start

```bash
# Run integration tests (using environment variables or GoogleService-Info.plist)
swift test --filter IntegrationTests

# Run a specific integration test suite
swift test --filter ToolCallingIntegrationTests

# Run all unit tests (fast, skips all integration tests)
swift test --skip IntegrationTests
```

## Running Integration Tests

Integration tests in this directory connect to Google Cloud or Firebase
endpoints when credentials are configured:

1. **Gemini Developer API**:
   Set `GEMINI_API_KEY` or `GOOGLE_API_KEY` in your environment.
2. **Firebase AI Logic**:
   Provide credentials via a configuration file or individual variables:
   - Set `FIREBASE_PLIST_PATH` pointing to a valid `GoogleService-Info.plist`
     file, along with `AppCheckDebugToken`.
   - Alternatively, supply `FIREBASE_PROJECT_ID`, `FIREBASE_APP_ID`,
     `FIREBASE_API_KEY`, and `AppCheckDebugToken`.

### Automatic Skipping

If credentials are not present in the environment, integration tests marked with
`.requireIntegrationTestingBackend` are automatically and cleanly skipped
without failing test execution.

## Supported Backends

All integration tests are parameterized across
`IntegrationTestingBackend.availableBackends`:

* `.developerAPI`: Direct Gemini Developer API
  (`generativelanguage.googleapis.com`).
* `.firebaseAILogicDeveloperAPI`: Firebase AI Logic proxy to Gemini Developer
  API (`firebasevertexai.googleapis.com`).
* `.firebaseAILogicAgentPlatform(location:)`: Firebase AI Logic proxy to Gemini
  Enterprise Agent Platform (defaulting to `location: "global"`).

## Files in this Directory

* [`BasicContentGenerationIntegrationTests.swift`](BasicContentGenerationIntegrationTests.swift):
  Parameterized integration tests for single-turn prompt response, multi-turn
  chat sessions, and streaming chunk responses.
* [`GuidedGenerationIntegrationTests.swift`](GuidedGenerationIntegrationTests.swift):
  Parameterized integration tests for guided generation (structured outputs)
  using `@Generable` types, including single-turn and streaming generation,
  enum classification, and rich multi-type recursive hierarchies.
* [`ToolCallingIntegrationTests.swift`](ToolCallingIntegrationTests.swift):
  Parameterized integration tests for tool calling (function calling) using
  FoundationModels `Tool` definitions, covering single-turn tool calls,
  sequential tool calls, parallel tool calls, tool calling mode configuration,
  parameterless tools with empty arguments, thought signatures recorded as
  reasoning entries, and the limit on tool-calling turns per prompt.
* [`ImageReferenceToolIntegrationTests.swift`](ImageReferenceToolIntegrationTests.swift):
  Parameterized integration tests for tools taking an `ImageReference` and
  resolving attached images from session history by attachment label. Prompts
  never mention the labels, verifying that labels are shown to the model with
  their images for one and two labeled images and matched to the right image.
  Tests using a custom `Tool` (`ImageCodeTool`) build on all Apple platforms
  (including iOS Simulators, where CI runs them) and with
  `FoundationModelsFake`. Additional tests using Vision's `BarcodeReaderTool`
  and `OCRTool` only build on macOS and physical devices (not simulators or
  `FoundationModelsFake`), since the simulator SDKs don't include those Vision
  tools.
* [`ImageUnderstandingIntegrationTests.swift`](ImageUnderstandingIntegrationTests.swift):
  Parameterized integration tests for image input (`vision`) using images
  generated in code, covering single and multiple images, `@Generable`
  classification, image orientation, PNG and HEIC file URLs, streaming, and
  images in multi-turn history. These tests use the default sampling mode with
  tightly constrained prompts, since many Gemini 3 models don't support greedy
  sampling.
* [`GoogleSearchIntegrationTests.swift`](GoogleSearchIntegrationTests.swift):
  Parameterized integration tests (Xcode 27.2+, `gemini-3.8-flash`) for
  Grounding with Google Search, covering streaming with `collect()`, structured
  output (Issue 1), tool combination with a client `Tool` (Issue 2), multi-byte
  citation resolution and `domain` availability (Issues 4 and 5), `imageSearch`
  HTTP 400 rejection (Issue 5), `DynamicProfile` `disallowed`/search-off
  transitions, and Search-only replay after removing a hidden-schema tool
  (Issue 6).
* [`IntegrationTestingBackend+GeminiLanguageModel.swift`](IntegrationTestingBackend+GeminiLanguageModel.swift):
  Convenience extension providing `backend.makeModel()` to instantiate a
  pre-configured `GeminiLanguageModel`.

## Writing New Integration Tests

To add a new integration test suite, parameterize on
`IntegrationTestingBackend`:

```swift
@Suite("My New Feature Integration Tests", .requireFoundationModels)
struct MyNewFeatureIntegrationTests {
  @Test(
    .tags(.integration),
    .requireIntegrationTestingBackend,
    arguments: IntegrationTestingBackend.availableBackends
  )
  @available(macOS 27.0, iOS 27.0, watchOS 27.0, visionOS 27.0, *)
  func testFeature(backend: IntegrationTestingBackend) async throws {
    let model = try await backend.makeModel()
    let session = LanguageModelSession(model: model)
    // Execute test assertions...
  }
}
```
