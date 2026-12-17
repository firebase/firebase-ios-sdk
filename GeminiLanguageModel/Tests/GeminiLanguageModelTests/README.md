# GeminiLanguageModel Tests

Unit and integration test suites validating `GeminiLanguageModel` protocol
conformance, streaming response generation, transcript translation, error
mapping, and backend integration.

## Quick Start

```bash
# Run all unit tests (fast, ~0.04s, skips integration tests)
swift test --skip IntegrationTests

# Run all tests in this target (including integration tests)
swift test --filter GeminiLanguageModelTests
```

## Test Suites

| Suite / File | Scope | Strategy |
|---|---|---|
| [`GeminiLanguageModelTests.swift`](GeminiLanguageModelTests.swift) | Protocol conformance, single/multi-turn responses, streaming, tool calling | Unit (`MockHTTPURLProtocol`) |
| [`BuiltInToolTranslationTests.swift`](BuiltInToolTranslationTests.swift) | Built-in tool configuration, `ToolConfig` gating, `ModelTurnRecorder`, `ServerToolContextReplay`, and `supportsDataEntryType(_:)` | Unit (pure transformation) |
| [`GroundingTests.swift`](GroundingTests.swift) | `Grounding` persistence, UTF-8 citation resolution, accumulator fallback/remapping, merging, and `.gemini` proxies | Unit (pure transformation) |
| [`GoogleSearchSessionTests.swift`](GoogleSearchSessionTests.swift) | End-to-end mocked Google Search sessions, streaming, structured output, tool combination, `DynamicProfile`, persistence, and multi-model switching | Unit (isolated `URLProtocol`) |
| [`GenerationSchema+GeminiTests.swift`](GenerationSchema+GeminiTests.swift) | JSON Schema encoding and property ordering conversion | Unit (pure transformation) |
| [`GeminiRequestTranslatorTests.swift`](GeminiRequestTranslatorTests.swift) | Request, generation config, tool declarations, tool mode mapping, and tool-calling turn counting | Unit (pure transformation) |
| [`GeminiTranscriptTranslatorTests.swift`](GeminiTranscriptTranslatorTests.swift) | Apple `Transcript` <-> Gemini payload mapping (tools, reasoning, prompts, image parts) | Unit (pure transformation) |
| [`GeminiImageTranslatorTests.swift`](GeminiImageTranslatorTests.swift) | Image attachment encoding, orientation, file pass-through, and URL handling | Unit (images generated in code) |
| [`TestImages.swift`](TestImages.swift) | Helpers that generate, encode, and sample test images without bundled resources | Test utility |
| [`GeminiErrorMapperTests.swift`](GeminiErrorMapperTests.swift) | HTTP and API error mapping to `LanguageModelError` | Unit (exhaustive mapping) |
| [`IntegrationTestingBackendTests.swift`](IntegrationTestingBackendTests.swift) | Endpoint resolution and credential discovery | Unit / Infrastructure |
| [`IntegrationTests/`](IntegrationTests/) | End-to-end Gemini and Firebase AI Logic integration tests | Integration (see [`IntegrationTests/README.md`](IntegrationTests/README.md)) |

## Testing Architecture

This target separates tests into two distinct tiers:

1. **Unit Tests (Default)**:
   - Use `MockHTTPURLProtocol` for deterministic, zero-network, sub-second
     execution.
   - Run cleanly in offline, CI, and local development environments without
     any credentials or background daemons.

2. **Integration Tests (`IntegrationTests/`)**:
   - Tagged with `.tags(.integration)` and gated by
     `.requireIntegrationTestingBackend`.
   - Exercise endpoints on Google Cloud and Firebase using configured
     credentials.
   - Isolated in the `IntegrationTests/` subfolder so unit test runs are never
     slowed down by network timeouts or external dependencies.

> [!TIP]
> For details on configuring credentials and parameterizing integration tests,
> see the [Integration Tests Guide](IntegrationTests/README.md).
