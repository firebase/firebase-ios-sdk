# Unreleased
- [feature] **Public Preview**: Added Speech-to-Speech Translation
  (`TranslationConfig` on `LiveGenerationConfig`) and extended unary and Live
  audio transcription support (`AudioTranscriptionConfig` with `languageCodes`,
  `customVocabulary`, `TranscriptionMode`, `diarization`, and `wordTimestamp`;
  `GenerationConfig.audioTranscriptionConfig`; `AudioTranscriptionPart`,
  `WordTimestamp`, and `GenerateContentResponse.audioTranscriptionParts`;
  `LiveAudioTranscription.languageCode`;
  `LiveServerContent.interimInputAudioTranscription`; and
  `LiveSession.sendAudioStreamEndRealtime()`). (#17274)
- [feature] **Public Preview**: Added Live API support for extended thinking
  (`thinkingConfig` on `LiveGenerationConfig`), non-blocking function calling
  (`LiveFunctionBehavior` on `FunctionDeclaration` and
  `FunctionResponseScheduling` on `FunctionResponsePart`), and interaction
  lifecycle tracking (`InteractionStatus` on `LiveServerContent`). (#17264)
- [feature] `GeminiLanguageModel` now forwards `ContextOptions.reasoningLevel`
  (previously ignored) to Gemini's `thinkingLevel`, mapping both built-in and
  custom levels. Previously ignored levels unsupported by the selected model now
  fail with `GeminiLanguageModel.Error.apiError`. (#17246)
- [fixed] Fixed `JSONValue.number` values being sent to the model as slightly
  different numbers, such as `176225586.99999997952` instead of `176225587` in a
  `FunctionResponsePart`. Encoding NaN or infinity now throws an `EncodingError`
  instead of producing invalid JSON or crashing. (#17306)

# 13.3.0
- [feature] `GeminiLanguageModel` now sends image attachment labels to the
  model, so tools that take an `ImageReference`, such as Vision's
  `BarcodeReaderTool` and `OCRTool`, can refer to labeled images. (#16919)

# 13.2.0
- [feature] `GeminiLanguageModel` now supports image input (the `vision`
  capability). Prompts can include image attachments created from a `CGImage`,
  a `CIImage`, a `CVPixelBuffer`, or a file URL; images from remote URLs aren't
  supported yet. (#16895)
- [changed] **Breaking Change**: Updated the **Public Preview** Live API voice
  activity types: renamed `VoiceActivityType.activityStart` and `activityEnd` to
  `start` and `end`, removed `VoiceActivityType.unknown` from the public API,
  and made `LiveServerVoiceActivity.audioOffset` a non-optional `TimeInterval`
  (defaulting to `0`).
- [changed] `GeminiLanguageModel` now limits each prompt to 10 tool-calling
  turns, including when `toolCallingMode` is `.required`. After 10 turns, the
  next request asks Gemini for a final response without calling tools; if
  Gemini calls a tool anyway, the session throws
  `GeminiLanguageModel.Error.invalidResponse`. (#17043)
- [fixed] Fixed `GeminiLanguageModel` running a tool, or throwing a
  `GeneratedContent.ParsingError`, when Gemini called a tool that wasn't enabled
  for the request, including when `toolCallingMode` was `.disallowed`. It now
  throws `GeminiLanguageModel.Error.invalidResponse` instead. (#17043)
- [fixed] Fixed a crash at launch on iOS 17 and earlier, and the corresponding
  macOS, tvOS, watchOS, and visionOS versions, in apps built with Xcode 27 when
  the app or a library (such as Realm) enumerated Objective-C classes with
  `objc_copyClassList`. (#17024)
- [fixed] Fixed a crash in `GeminiLanguageModel` when part of a prompt was
  served from the Gemini Developer API's implicit cache. (#17042)
- [fixed] Fixed `LanguageModelSession.streamResponse` delivering a
  `GeminiLanguageModel` response all at once, after it finished, when using the
  Gemini Enterprise Agent Platform. (#17040)
- [fixed] Fixed `GeminiLanguageModel` to include reasoning tokens in the output
  and total token counts. (#17042)
- [fixed] Fixed an issue where a Live API `LiveSession` released without
  calling `close()` kept its connection to the server open. Releasing a
  `LiveSession` now closes it, as documented, and finishes its `responses`
  stream, so keep a reference to the session while consuming `responses`.
  (#17045)

# 13.1.0
- [feature] **Public Preview**: Added `SpeechMetadata` support to `TextPart`
  for Gemini text-to-speech (TTS) models, enabling turn-level speaker routing
  in multi-speaker synthesis and sustained speech delivery styling. See the
  [speech generation guide](https://firebase.google.com/docs/ai-logic/generate-speech)
  for more details.
- [fixed] Fixed crashes when a chat session's history contained parts with
  unrecognized data or code execution parts received from the server, when
  creating a `ModelContent` with an unsupported `Part` type, and when decoding a
  malformed duration from the server. Requests that include an image that fails
  to convert now throw a `GenerateContentError` instead of crashing. (#16728)
- [fixed] Fixed intermittent `400 INVALID_ARGUMENT` errors from the Gemini
  Enterprise Agent Platform in multi-turn `GeminiLanguageModel` sessions, which
  occurred when a thought signature from a previous text response was sent back
  as a part containing no data. (#16886)
- [feature] Added support for voice activity signals in the Live API. When
  automatic activity detection detects the start or end of user speech, Gemini
  3.x Live models send a `LiveServerVoiceActivity`, which is surfaced as
  `LiveServerContent.voiceActivity`. (#16889)
- [fixed] Fixed an issue where `LiveSession.responses` finished with a
  `LiveSessionUnsupportedMessageError` when the server sent a message type that
  the SDK doesn't support, such as the `voiceActivity` messages sent by Gemini
  3.x Live models for each spoken turn. Unsupported message types are now logged
  and ignored. (#16889)
- [fixed] Fixed a "switch must be exhaustive" compiler warning when building
  `GeminiLanguageModel` with Xcode 27.2 beta. Transcripts containing
  `Transcript.Entry.data` entries continue to throw
  `LanguageModelError.unsupportedTranscriptContent`. (#16890)
- [changed] `GeminiLanguageModel` now throws
  `GeminiLanguageModel.Error.invalidResponse` instead of `networkFailure` when
  Gemini returns a response that cannot be decoded or used. (#16881)

# 13.0.0
- [changed] **Breaking Change**: Renamed `Tool` to `GenerativeModel.Tool` to
  avoid naming conflicts with Apple's Foundation Models `Tool` type. Calls
  passing array literals (e.g. `tools: [.googleSearch()]`) continue to work
  unmodified. (#16700)
- [removed] **Breaking Change**: Removed `GenerativeModelSession`,
  `SystemLanguageModel`, `HybridModel`, and associated types and protocols that
  previously provided an interim integration with Apple's Foundation Models
  framework. Going forward, use `GeminiLanguageModel` via
  `ai.geminiLanguageModel(name:)` directly with Apple's native Foundation
  Models framework.
- [removed] **Breaking Change:** Removed the deprecated `Backend.vertexAI()` and
  `Backend.vertexAI(location:)` methods. Use `Backend.agentPlatform(location:)`
  instead.
  The only difference for `Backend.agentPlatform` is the default
  [location for accessing the model](https://firebase.google.com/docs/ai-logic/locations?api=vertex).
  The default location for `Backend.agentPlatform` is `global`, whereas the
  default location for `Backend.vertexAI` was `us-central1`. To use
  `us-central1` with `Backend.agentPlatform`, specify
  `FirebaseAI.firebaseAI(backend: .agentPlatform(location: "us-central1"))` when
  initializing the SDK. However, note that most new Gemini models do not support
  `us-central1`. (#16689)
- [changed] **Breaking Change**: Update imports to `import FirebaseAILogic`
  and use the `FirebaseAILogic` Swift Package dependency instead of
  `FirebaseAI`, which has now been removed. See the
  [Swift module name change](https://firebase.google.com/docs/ai-logic/faq-and-troubleshooting#swift-module-name-change)
  FAQ entry for more details.
- [feature] **Public Preview**: Added support for multi-turn conversations
  (`TemplateChat`) and function calling (`TemplateTool`) with Server Prompt
  Templates. See the
  [getting started guide](https://firebase.google.com/docs/ai-logic/server-prompt-templates/get-started)
  for more details. (#16740)
- [changed] Updated the default function calling mode to `VALIDATED` and
  updated guided generation to use `responseJsonSchema` in
  `GeminiLanguageModel`. (#16649)
- [deprecated] Deprecated model tuning parameters (`temperature`, `topP`, `topK`, `candidateCount`,
  `presencePenalty`, and `frequencyPenalty`) in `GenerationConfig` and `LiveGenerationConfig` as
  they are unsupported in Gemini 3.x and later models.

# 12.19.0
- [feature] **Public Preview**: Added `GeminiLanguageModel`, allowing Gemini
  models to be used with Apple's Foundation Models framework. See the
  [getting started guide](https://firebase.google.com/docs/ai-logic/apple-foundation-models-framework/get-started)
  for more details.
- [fixed] Fixed an issue with a transitive import in the logger, which could cause
  a build error in explicit module mode. (#16563)
- [changed] In 12.5.0, the `FirebaseAI` module was renamed to
  `FirebaseAILogic`. In the upcoming Firebase 13.0.0 release, the `FirebaseAI`
  library will be removed. Ahead of the major release, imports should be changed
  to `import FirebaseAILogic` and the `FirebaseAILogic` Swift Package
  dependency should be selected. See the
  [Swift module name change](https://firebase.google.com/docs/ai-logic/faq-and-troubleshooting#swift-module-name-change)
  FAQ entry for more details.

# 12.18.0
- [removed] Removed deprecated Imagen methods and types due to Imagen models being shut down in
  August 2026. As a replacement, you can [migrate your apps to use Gemini Image models (the
  "Nano Banana" models)](https://firebase.google.com/docs/ai-logic/imagen-models-migration).
- [feature] Added support for `RealtimeInputConfig` in `LiveGenerationConfig`. (#16441)
- [feature] Added support for `sendStartActivityRealtime` and `sendStopActivityRealtime`
  in `LiveSession`. (#16441)

# 12.17.0
- [fixed] Fixed a stream leak in the Live API where the WebSocket connection
  would remain open indefinitely if the consumer cancelled the stream. (#16393)
- [changed] Deprecated `Backend.vertexAI` in favor of `Backend.agentPlatform` to
  reflect the renaming of Vertex AI to the Agent Platform Gemini API.
  (#16372)
  Note: The default location is now `global` instead of `us-central1` (no other
  functionality has changed). To continue using `us-central1`, specify
  `FirebaseAI.firebaseAI(backend: .agentPlatform(location: "us-central1"))` when
  initializing the SDK.

# 12.16.0
- [fixed] Fixed a decoding failure in `GenerateContentResponse` when the Vertex AI
  backend returns citation metadata with a missing `endIndex`. (#16328)
- [fixed] Fixed an issue where `generateContentStream` could stall indefinitely
  on mid-stream network drops. (#16298)
- [fixed] Fixed a resource leak where background network requests would
  continue downloading if the stream consumer terminated early. (#16298)

# 12.15.0
- [changed] Made Firebase App Check a dependency of Firebase AI Logic to
  simplify App Check setup. (#16185)
- [fixed] Fixed a namespace collision with the new
  `FoundationModels.LanguageModelSession.Error` type introduced in Xcode 27 Beta. (#16252)
- [feature] Added support for `SpeechConfig` in `GenerationConfig`, and `MultiSpeakerVoiceConfig`
  in `SpeechConfig`. (#16226)

# 12.14.0
- [fixed] Fixed an issue in `GenerativeModelSession` where `String` generation
  used the wrong overload for `respond(to:)` and `streamResponse(to:)`,
  resulting in occasional prompt refusals. (#16165)

# 12.13.0
- [feature] **Public Preview**: Added support for hybrid inference, enabling
  fallback between on-device (Foundation Models) and cloud (Gemini) models. (#16111)
- [feature] Added support for session resumption in the Live API via the `resumeSession` method on
  [`LiveSession`](https://firebase.google.com/docs/reference/swift/firebaseai/api/reference/Classes/LiveSession).
  (#15904)
- [feature] Added support for context window compression in the Live API via
  [`ContextWindowCompressionConfig`](https://firebase.google.com/docs/reference/swift/firebaseai/api/reference/Structs/ContextWindowCompressionConfig).
  (#15904)
- [feature] **Breaking Change**: Added a new Live API payload field for `LiveSessionResumptionUpdate` to
  support the new session resumption feature. (#15904)
- [feature] Adds support for configuring image generation properties,
  such as aspect ratio and image size, through the new `ImageConfig` struct
  and its integration with `GenerationConfig`. (#15923)
- [feature] Added support for GoogleMaps grounding, including for Server Prompt Templates.
- [fixed] Fix unfound file warnings from `swift build`. (#16012)
- [fixed] Fixed a `no member 'autoFunctionDeclaration'` compilation error on
  unofficially supported Xcode versions older than 26.2. (#16037)
- [fixed] Fixed missing thought summary output in `GenerativeModelSession.streamResponse`. (#16075)
- [fixed] Removed unnecessary log statements related to retrieving text parts during automatic function calling. (#16087, #16122)
- [feature] Adds support for configuring image generation properties,
  such as aspect ratio and image size, through the new `ImageConfig` struct
  and its integration with `GenerationConfig`. (#15923)
- [feature] Adds support for new `FinishReason` values including
  image-related reasons like `imageSafety`, `noImage`, and others for
  tool-use, language, and malformed responses. (#15931)

# 12.12.0
- [feature] Added support for automatic function calling in
  `GenerativeModelSession`. You can create Gemini-compatible function
  declarations by providing types conforming to the `FoundationModels.Tool`
  protocol when initializing a session. (#15915)
- [fixed] Updated `GenerativeModelSession` to handle intermediate JSON decoding
  failures when streaming structured data. (#15960)
- [changed] **Breaking Change**: `GenerativeModelSession.GenerationError` is now
  marked `@nonexhaustive` to support additional cases in a non-breaking manner.
  If switching on `GenerativeModelSession.GenerationError`, you must add an
  [`@unknown default:`](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0192-non-exhaustive-enums.md#unknown)
  case to your `switch` statement. (#16011)
- [deprecated] All Imagen models are deprecated and will shut down as early as June 2026.
  As a replacement, you can [migrate your apps to use Gemini Image models (the "Nano Banana" models)](https://firebase.google.com/docs/ai-logic/imagen-models-migration).

# 12.11.0
- [feature] **Public Preview**: Introduces `GenerativeModelSession` providing
  APIs for generating structured data from Gemini via the same `@Generable` and
  `@Guide` macros that are used with Foundation Models.

# 12.9.0
- [changed] The URL context tool APIs are now GA.
- [feature] Added support for implicit caching (context caching) metadata in `GenerateContentResponse`.
  You can now access `cachedContentTokenCount` and `cacheTokensDetails` in `UsageMetadata` to see
  savings from cached content. See the [caching documentation](https://ai.google.dev/gemini-api/docs/caching) for more details.

# 12.8.0
- [feature] Added support for configuring thinking levels with Gemini 3 series
  models and onwards. (#15557)

# 12.7.0
- [fixed] Fixed support for API keys with iOS+ app
  [Bundle ID restrictions](https://docs.cloud.google.com/docs/authentication/api-keys#adding-application-restrictions)
  by setting the `x-ios-bundle-identifier` header. (#15475)

# 12.6.0
- [feature] Added support for
  [Server Prompt Templates](https://firebase.google.com/docs/ai-logic/server-prompt-templates/get-started).

# 12.5.0
- [changed] Renamed the `FirebaseAI` module to `FirebaseAILogic`. This is a non-breaking change.
  `FirebaseAI` references will continue to work until a future breaking change release. Going
  forward, imports should be changed to `import FirebaseAILogic` and the `FirebaseAILogic` Swift
  Package dependency should be selected. See the
  [Swift module name change](https://firebase.google.com/docs/ai-logic/faq-and-troubleshooting#swift-module-name-change)
  FAQ entry for more details.
- [fixed] Fixed a nanoseconds parsing issue in the Live API when receiving a
  `LiveServerGoingAwayNotice` message. (#15410)
- [feature] Added support for sending video frames with the Live API via the `sendVideoRealtime`
  method on [`LiveSession`](https://firebase.google.com/docs/reference/swift/firebaseai/api/reference/Classes/LiveSession).
  (#15432)

# 12.4.0
- [feature] Added support for the URL context tool, which allows the model to access content
  from provided public web URLs to inform and enhance its responses. (#15221)
- [changed] Using Firebase AI Logic with the Gemini Developer API is now Generally Available (GA).
- [changed] Using Firebase AI Logic with the Imagen generation APIs is now Generally Available (GA).
- [feature] Added support for the Live API, which allows bidirectional
  communication with the model in realtime.

  To get started with the Live API, see the Firebase docs on
  [Bidirectional streaming using the Gemini Live API](https://firebase.google.com/docs/ai-logic/live-api).
  (#15309)

# 12.3.0
- [feature] Added support for the Code Execution tool, which enables the model
  to generate and run code to perform complex tasks like solving mathematical
  equations or visualizing data. (#15280)
- [fixed] Fixed a decoding error when generating images with the
  `gemini-2.5-flash-image-preview` model using `generateContentStream` or
  `sendMessageStream` with the Gemini Developer API. (#15262)

# 12.2.0
- [feature] Added support for returning thought summaries, which are synthesized
  versions of a model's internal reasoning process. (#15096)
- [feature] Added support for limited-use tokens with Firebase App Check.
  These limited-use tokens are required for an upcoming optional feature called
  _replay protection_. We recommend
  [enabling the usage of limited-use tokens](https://firebase.google.com/docs/ai-logic/app-check)
  now so that when replay protection becomes available, you can enable it sooner
  because more of your users will be on versions of your app that send limited-use tokens.
  (#15099)

# 12.0.0
- [feature] Added support for Grounding with Google Search. (#15014)
- [removed] Removed `CountTokensResponse.totalBillableCharacters` which was
  deprecated in 11.15.0. Use `totalTokens` instead. (#15056)

# 11.15.0
- [fixed] Fixed `Sendable` warnings introduced in the Xcode 26 beta. (#14947)
- [added] Added support for setting `title` in string, number and array `Schema`
  types. (#14971)
- [added] Added support for configuring the "thinking" budget when using Gemini
  2.5 series models. (#14909)
- [changed] Deprecated `CountTokensResponse.totalBillableCharacters`; use
  `totalTokens` instead. Gemini 2.0 series models and newer are always billed by
  token count. (#14934)

# 11.13.0
- [feature] Initial release of the Firebase AI Logic SDK (`FirebaseAI`). This
  SDK *replaces* the previous Vertex AI in Firebase SDK (`FirebaseVertexAI`) to
  accommodate the evolving set of supported features and services.
  - The new Firebase AI Logic SDK provides **preview** support for the Gemini
    Developer API, including its free tier offering.
  - Using the Firebase AI Logic SDK with the Vertex AI Gemini API is still
    generally available (GA).

  To start using the new SDK, import the `FirebaseAI` module and use the
  top-level `FirebaseAI` class. See details in the [migration guide
  ](https://firebase.google.com/docs/ai-logic/migrate-to-latest-sdk).
- [fixed] Fixed `ModalityTokenCount` decoding when the `tokenCount` field is
  omitted; this occurs when the count is 0. (#14745)
- [fixed] Fixed `Candidate` decoding when `SafetyRating` values are missing a
  category or probability; this may occur when using Gemini for image
  generation. (#14817)

# 11.12.0
- [added] **Public Preview**: Added support for specifying response modalities
  in `GenerationConfig`. This includes **public experimental** support for image
  generation using Gemini 2.0 Flash (`gemini-2.0-flash-exp`). (#14658)
  <br /><br />
  Note: This feature is in Public Preview and relies on experimental models,
  which means that it is not subject to any SLA or deprecation policy and could
  change in backwards-incompatible ways.
- [added] Added support for more `Schema` fields: `minItems`/`maxItems` (array
  size limits), `title` (schema name), `minimum`/`maximum` (numeric ranges),
  `anyOf` (select from sub-schemas), and `propertyOrdering` (JSON key order). (#14647)
- [fixed] Fixed an issue where network requests would fail in the iOS 18.4
  simulator due to a `URLSession` bug introduced in Xcode 16.3. (#14677)

# 11.11.0
- [added] Emits a warning when attempting to use an incompatible model with
  `GenerativeModel` or `ImagenModel`. (#14610)

# 11.10.0
- [feature] The Vertex AI SDK no longer requires `@preconcurrency` when imported in Swift 6.
- [feature] The Vertex AI Sample App now includes an image generation example.
- [changed] The Vertex AI Sample App is now part of the
  [quickstart-ios repo](https://github.com/firebase/quickstart-ios/tree/main/vertexai).
- [changed] The `role` in system instructions is now ignored; no code changes
  are required. (#14558)

# 11.9.0
- [feature] **Public Preview**: Added support for
  [generating images](https://firebase.google.com/docs/ai-logic/generate-images-imagen)
  using the Imagen 3 models.
  <br /><br />
  Note: This feature is in Public Preview, which means that it is not subject to
  any SLA or deprecation policy and could change in backwards-incompatible ways.
- [feature] Added support for modality-based token count. (#14406)

# 11.6.0
- [changed] The token counts from `GenerativeModel.countTokens(...)` now include
  tokens from the schema for JSON output and function calling; reported token
  counts will now be higher if using these features.

# 11.5.0
- [fixed] Fixed an issue where `VertexAI.vertexAI(app: app1)` and
  `VertexAI.vertexAI(app: app2)` would return the same instance if their
  `location` was the same, including the default `us-central1`. (#14007)
- [changed] Removed `format: "double"` in `Schema.double()` since
  double-precision accuracy isn't enforced by the model; continue using the
  Swift `Double` type when decoding data produced with this schema. (#13990)

# 11.4.0
- [feature] Vertex AI in Firebase is now Generally Available (GA) and can be
  used in production apps. (#13725)
  <br /><br />
  Use the Vertex AI in Firebase library to call the Vertex AI Gemini API
  directly from your app. This client library is built specifically for use with
  Swift apps, offering security options against unauthorized clients as well as
  integrations with other Firebase services.
  <br /><br />
  Note: Vertex AI in Firebase is currently only available in Swift Package
  Manager and CocoaPods. Stay tuned for the next release for the Zip and
  Carthage distributions.
  <br /><br />
  - If you're new to this library, visit the
    [getting started guide](https://firebase.google.com/docs/ai-logic/get-started).
  - If you used the preview version of the library, visit the
    [migration guide](https://firebase.google.com/docs/ai-logic/migrate-from-preview)
    to learn about some important updates.
- [changed] **Breaking Change**: The `HarmCategory` enum is no longer nested
  inside the `SafetySetting` struct and the `unspecified` case has been
  removed. (#13686)
- [changed] **Breaking Change**: The `BlockThreshold` enum in `SafetySetting`
  has been renamed to `HarmBlockThreshold`. (#13696)
- [changed] **Breaking Change**: The `unspecified` case has been removed from
  the `FinishReason`, `BlockReason` and `HarmProbability` enums; this scenario
  is now handled by the existing `unknown` case. (#13699)
- [changed] **Breaking Change**: The property `citationSources` of
  `CitationMetadata` has been renamed to `citations`. (#13702)
- [changed] **Breaking Change**: The initializer for `Schema` is now internal;
  use the new type methods `Schema.string(...)`, `Schema.object(...)`, etc.,
  instead. (#13852)
- [changed] **Breaking Change**: The initializer for `FunctionDeclaration` now
  accepts an array of *optional* parameters instead of a list of *required*
  parameters; if a parameter is not listed as optional it is assumed to be
  required. (#13616)
- [changed] **Breaking Change**: `CountTokensResponse.totalBillableCharacters`
  is now optional (`Int?`); it may be `null` in cases such as when a
  `GenerateContentRequest` contains only images or other non-text content.
  (#13721)
- [changed] **Breaking Change**: The `ImageConversionError` enum is no longer
  public; image conversion errors are still reported as
  `GenerateContentError.promptImageContentError`. (#13735)
- [changed] **Breaking Change**: The `CountTokensError` enum has been removed;
  errors occurring in `GenerativeModel.countTokens(...)` are now thrown directly
  instead of being wrapped in a `CountTokensError.internalError`. (#13736)
- [changed] **Breaking Change**: The enum `ModelContent.Part` has been replaced
  with a protocol named `Part` to avoid future breaking changes with new part
  types. The new types `TextPart` and `FunctionCallPart` may be received when
  generating content; additionally the types `InlineDataPart`, `FileDataPart`
  and `FunctionResponsePart` may be provided as input. (#13767)
- [changed] **Breaking Change**: All initializers for `ModelContent` now require
  the label `parts: `. (#13832)
- [changed] **Breaking Change**: `HarmCategory`, `HarmProbability`, and
  `FinishReason` are now structs instead of enums types and the `unknown` cases
  have been removed; in a `switch` statement, use the `default:` case to cover
  unknown or unhandled values. (#13728, #13854, #13860)
- [changed] **Breaking Change**: The `Tool` initializer is now internal; use the
  new type method `functionDeclarations(_:)` to create a `Tool` for function
  calling. (#13873)
- [changed] **Breaking Change**: The `FunctionCallingConfig` initializer and
  `Mode` enum are now internal; use one of the new type methods `auto()`,
  `any(allowedFunctionNames:)`, or `none()` to create a config. (#13873)
- [changed] **Breaking Change**: The `CandidateResponse` type is now named
  `Candidate`. (#13897)
- [changed] **Breaking Change**: The minimum deployment target for the SDK is
  now macOS 12.0; all other platform minimums remain the same at iOS 15.0,
  macCatalyst 15.0, tvOS 15.0, and watchOS 8.0. (#13903)
- [changed] **Breaking Change**: All of the public properties of
  `GenerationConfig` are now `internal`; they all remain configurable in the
  initializer. (#13904)
- [changed] The default request timeout is now 180 seconds instead of the
  platform-default value of 60 seconds for a `URLRequest`; this timeout may
  still be customized in `RequestOptions`. (#13722)
- [changed] The response from `GenerativeModel.countTokens(...)` now includes
  `systemInstruction`, `tools` and `generationConfig` in the `totalTokens` and
  `totalBillableCharacters` counts, where applicable. (#13813)
- [added] Added a new `HarmCategory` `.civicIntegrity` for filtering content
  that may be used to harm civic integrity. (#13728)
- [added] Added `probabilityScore`, `severity` and `severityScore` in
  `SafetyRating` to provide more fine-grained detail on blocked responses.
  (#13875)
- [added] Added a new `HarmBlockThreshold` `.off`, which turns off the safety
  filter. (#13863)
- [added] Added an optional `HarmBlockMethod` parameter `method` in
  `SafetySetting` that configures whether responses are blocked based on the
  `probability` and/or `severity` of content being in a `HarmCategory`. (#13876)
- [added] Added new `FinishReason` values `.blocklist`, `.prohibitedContent`,
  `.spii` and `.malformedFunctionCall` that may be reported. (#13860)
- [added] Added new `BlockReason` values `.blocklist` and `.prohibitedContent`
  that may be reported when a prompt is blocked. (#13861)
- [added] Added the `PromptFeedback` property `blockReasonMessage` that *may* be
  provided alongside the `blockReason`. (#13891)
- [added] Added an optional `publicationDate` property that *may* be provided in
  `Citation`. (#13893)
- [added] Added `presencePenalty` and `frequencyPenalty` parameters to
  `GenerationConfig`. (#13899)

# 11.3.0
- [added] Added `Decodable` conformance for `FunctionResponse`. (#13606)
- [changed] **Breaking Change**: Reverted refactor of `GenerativeModel` and
  `Chat` as Swift actors (#13545) introduced in 11.2; The methods
  `generateContentStream`, `startChat` and `sendMessageStream` no longer need to
  be called with `await`. (#13703)

# 11.2.0
- [fixed] Resolved a decoding error for citations without a `uri` and added
  support for decoding `title` fields, which were previously ignored. (#13518)
- [changed] **Breaking Change**: The methods for starting streaming requests
  (`generateContentStream` and `sendMessageStream`) are now throwing and
  asynchronous and must be called with `try await`. (#13545, #13573)
- [changed] **Breaking Change**: Creating a chat instance (`startChat`) is now
  asynchronous and must be called with `await`. (#13545)
- [changed] **Breaking Change**: The source image in the
  `ImageConversionError.couldNotConvertToJPEG` error case is now an enum value
  instead of the `Any` type. (#13575)
- [added] Added support for specifying a JSON `responseSchema` in
  `GenerationConfig`; see
  [control generated output](https://firebase.google.com/docs/ai-logic/generate-structured-output)
  for more details. (#13576)

# 10.29.0
- [feature] Added community support for watchOS. (#13215)

# 10.28.0
- [changed] Removed uses of the `gemini-1.5-flash-preview-0514` model in docs
  and samples. Developers should now use the auto-updated versions,
  `gemini-1.5-pro` or `gemini-1.5-flash`, or a specific stable version; see
  [available model names](https://firebase.google.com/docs/ai-logic/models#available-model-names)
  for more details. (#13099)
- [feature] Added community support for tvOS and visionOS. (#13090, #13092)

# 10.27.0
- [changed] Removed uses of the `gemini-1.5-pro-preview-0409` model in docs and
  samples. Developers should now use `gemini-1.5-pro-preview-0514` or
  `gemini-1.5-flash-preview-0514`; see
  [available model names](https://firebase.google.com/docs/ai-logic/models#available-model-names)
  for more details. (#12979)
- [changed] Logged additional details when required APIs for Vertex AI are
  not enabled or response payloads when requests fail. (#13007, #13009)

# 10.26.0
- [feature] Initial release of the Vertex AI for Firebase SDK (public preview).
  Learn how to
  [get started](https://firebase.google.com/docs/ai-logic/get-started)
  with the SDK in your app.
