// Copyright 2023 Google LLC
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

import FirebaseAILogic
import FirebaseCore
import XCTest
#if canImport(AppKit)
  import AppKit // For NSImage extensions.
#elseif canImport(UIKit)
  import UIKit // For UIImage extensions.
#endif

@available(*, deprecated)
final class APITests: XCTestCase {
  func codeSamples() async throws {
    let app = FirebaseApp.app()
    let config = GenerationConfig(temperature: 0.2,
                                  topP: 0.1,
                                  topK: 16,
                                  candidateCount: 4,
                                  maxOutputTokens: 256,
                                  stopSequences: ["..."],
                                  responseMIMEType: "text/plain")
    let filters = [SafetySetting(harmCategory: .dangerousContent, threshold: .blockOnlyHigh)]
    let systemInstruction = ModelContent(
      role: "system",
      parts: TextPart("Talk like a pirate.")
    )

    let requestOptions = RequestOptions()
    let _ = RequestOptions(timeout: 30.0)

    // Instantiate Firebase AI SDK - Default App
    let firebaseAI = FirebaseAI.firebaseAI()
    let _ = FirebaseAI.firebaseAI(backend: .googleAI())
    let _ = FirebaseAI.firebaseAI(backend: .agentPlatform())
    let _ = FirebaseAI.firebaseAI(backend: .agentPlatform(location: "my-location"))

    // Instantiate Firebase AI SDK - Custom App
    let _ = FirebaseAI.firebaseAI(app: app!)
    let _ = FirebaseAI.firebaseAI(app: app!, backend: .googleAI())
    let _ = FirebaseAI.firebaseAI(app: app!, backend: .agentPlatform())
    let _ = FirebaseAI.firebaseAI(app: app!, backend: .agentPlatform(location: "my-location"))

    // Permutations without optional arguments.

    let _ = firebaseAI.generativeModel(modelName: "gemini-2.0-flash")

    let _ = firebaseAI.generativeModel(
      modelName: "gemini-2.0-flash",
      safetySettings: filters
    )

    let _ = firebaseAI.generativeModel(
      modelName: "gemini-2.0-flash",
      generationConfig: config
    )

    let _ = firebaseAI.generativeModel(
      modelName: "gemini-2.0-flash",
      systemInstruction: systemInstruction
    )

    // All arguments passed.
    let model = firebaseAI.generativeModel(
      modelName: "gemini-2.0-flash",
      generationConfig: config, // Optional
      safetySettings: filters, // Optional
      systemInstruction: systemInstruction, // Optional
      requestOptions: requestOptions // Optional
    )

    // Full Typed Usage
    let pngData = Data() // ....
    let contents = [ModelContent(
      role: "user",
      parts: [
        TextPart("Is it a cat?"),
        InlineDataPart(data: pngData, mimeType: "image/png"),
      ]
    )]

    do {
      let response = try await model.generateContent(contents)
      print(response.text ?? "Couldn't get text... check status")
    } catch {
      print("Error generating content: \(error)")
    }

    // Content input combinations.
    let _ = try await model.generateContent("Constant String")
    let str = "String Variable"
    let _ = try await model.generateContent(str)
    let _ = try await model.generateContent([str])
    let _ = try await model.generateContent(str, "abc", "def")
    let _ = try await model.generateContent(
      str,
      FileDataPart(uri: "gs://test-bucket/image.jpg", mimeType: "image/jpeg")
    )
    #if canImport(UIKit)
      _ = try await model.generateContent(UIImage())
      _ = try await model.generateContent([UIImage()])
      _ = try await model.generateContent([str, UIImage(), TextPart(str)])
      _ = try await model.generateContent(str, UIImage(), "def", UIImage())
      _ = try await model.generateContent([str, UIImage(), "def", UIImage()])
      _ = try await model.generateContent([ModelContent(parts: "def", UIImage()),
                                           ModelContent(parts: "def", UIImage())])
    #elseif canImport(AppKit)
      _ = try await model.generateContent(NSImage())
      _ = try await model.generateContent([NSImage()])
      _ = try await model.generateContent(str, NSImage(), "def", NSImage())
      _ = try await model.generateContent([str, NSImage(), "def", NSImage()])
    #endif

    // PartsRepresentable combinations.
    let _ = ModelContent(parts: [TextPart(str)])
    let _ = ModelContent(role: "model", parts: [TextPart(str)])
    let _ = ModelContent(parts: "Constant String")
    let _ = ModelContent(parts: str)
    let _ = ModelContent(parts: [str])
    let _ = ModelContent(parts: [str, InlineDataPart(data: Data(), mimeType: "foo")])
    #if canImport(UIKit)
      _ = ModelContent(role: "user", parts: UIImage())
      _ = ModelContent(role: "user", parts: [UIImage()])
      _ = ModelContent(parts: [str, UIImage()])
      // Note: without explicitly specifying`: [any PartsRepresentable]` this will fail to compile
      // below with "Cannot convert value of type `[Any]` to expected type `[any Part]`.
      let representable2: [any PartsRepresentable] = [str, UIImage()]
      _ = ModelContent(parts: representable2)
      _ = ModelContent(parts: [str, UIImage(), TextPart(str)])
    #elseif canImport(AppKit)
      _ = ModelContent(role: "user", parts: NSImage())
      _ = ModelContent(role: "user", parts: [NSImage()])
      _ = ModelContent(parts: [str, NSImage()])
      // Note: without explicitly specifying`: [any PartsRepresentable]` this will fail to compile
      // below with "Cannot convert value of type `[Any]` to expected type `[any Part]`.
      let representable2: [any PartsRepresentable] = [str, NSImage()]
      _ = ModelContent(parts: representable2)
      _ = ModelContent(parts: [str, NSImage(), TextPart(str)])
    #endif

    // countTokens API
    let _: CountTokensResponse = try await model.countTokens("What color is the Sky?")
    #if canImport(UIKit)
      let _: CountTokensResponse = try await model.countTokens("What color is the Sky?",
                                                               UIImage())
      let _: CountTokensResponse = try await model.countTokens([
        ModelContent(parts: "What color is the Sky?", UIImage()),
        ModelContent(parts: UIImage(), "What color is the Sky?", UIImage()),
      ])
    #endif

    // Chat
    _ = model.startChat()
    _ = model.startChat(history: [ModelContent(parts: "abc")])
  }

  // Public API tests for GenerateContentResponse.
  func generateContentResponseAPI() {
    let response = GenerateContentResponse(candidates: [])

    let _: [Candidate] = response.candidates
    let _: PromptFeedback? = response.promptFeedback

    // Usage Metadata
    guard let usageMetadata = response.usageMetadata else { fatalError() }
    let _: Int = usageMetadata.promptTokenCount
    let _: Int = usageMetadata.cachedContentTokenCount
    let _: Int = usageMetadata.candidatesTokenCount
    let _: Int = usageMetadata.totalTokenCount

    // Computed Properties
    let _: String? = response.text
    let _: [FunctionCallPart] = response.functionCalls
    let _: [AudioTranscriptionPart] = response.audioTranscriptionParts
  }

  // WatchOS-available compile-only public API checks for audio transcription & translation.
  func audioTranscriptionAndTranslationAPI() {
    let modes: Set<TranscriptionMode> = [.verbatim, .smart]
    let defaultTranscriptionConfig = AudioTranscriptionConfig()
    let fullTranscriptionConfig = AudioTranscriptionConfig(
      languageCodes: ["en-US"],
      customVocabulary: ["Firebase"],
      mode: .verbatim,
      diarization: true,
      wordTimestamp: true
    )
    let transcriptionConfigs: Set<AudioTranscriptionConfig> = [
      defaultTranscriptionConfig,
      fullTranscriptionConfig,
    ]
    let generationConfig = GenerationConfig(audioTranscriptionConfig: fullTranscriptionConfig)

    let word = WordTimestamp(word: "hello", startOffset: 0.16, endOffset: 0.48)
    let wordNoOffsets = WordTimestamp(word: "world")
    let _: String = word.word
    let _: TimeInterval? = word.startOffset
    let _: TimeInterval? = word.endOffset
    let wordSet: Set<WordTimestamp> = [word, wordNoOffsets]

    let part = AudioTranscriptionPart(
      text: "hello world",
      speakerLabel: "Speaker 1",
      words: [word, wordNoOffsets]
    )
    let minimalPart = AudioTranscriptionPart(text: "hello")
    let _: String = part.text
    let _: String? = part.speakerLabel
    let _: [WordTimestamp] = part.words
    let _: Bool = part.isThought
    let partSet: Set<AudioTranscriptionPart> = [part, minimalPart]

    let translationConfig = TranslationConfig(
      targetLanguageCode: "es-US",
      echoTargetLanguage: false
    )
    let defaultTranslationConfig = TranslationConfig(targetLanguageCode: "es-US")
    let translationConfigs: Set<TranslationConfig> = [translationConfig, defaultTranslationConfig]

    _ = (modes, transcriptionConfigs, generationConfig, wordSet, partSet, translationConfigs)
  }

  func testGenerateContentResponseWithCacheMetadata() throws {
    let json = """
    {
      "candidates": [
        {
          "content": {
            "parts": [
              { "text": "Hello world!" }
            ],
            "role": "model"
          },
          "finishReason": "STOP",
          "index": 0,
          "safetyRatings": []
        }
      ],
      "usageMetadata": {
        "promptTokenCount": 100,
        "cachedContentTokenCount": 50,
        "candidatesTokenCount": 20,
        "totalTokenCount": 170,
        "promptTokensDetails": [],
        "cacheTokensDetails": [
          { "modality": "TEXT", "tokenCount": 50 }
        ],
        "candidatesTokensDetails": []
      }
    }
    """.data(using: .utf8)!

    let decoder = JSONDecoder()
    let response = try decoder.decode(GenerateContentResponse.self, from: json)

    guard let usageMetadata = response.usageMetadata else {
      XCTFail("Missing usageMetadata")
      return
    }

    XCTAssertEqual(usageMetadata.promptTokenCount, 100)
    XCTAssertEqual(usageMetadata.cachedContentTokenCount, 50)
    XCTAssertEqual(usageMetadata.candidatesTokenCount, 20)
    XCTAssertEqual(usageMetadata.totalTokenCount, 170)

    XCTAssertEqual(usageMetadata.cacheTokensDetails.count, 1)
    let cacheDetail = usageMetadata.cacheTokensDetails.first
    XCTAssertEqual(cacheDetail?.modality, .text)
    XCTAssertEqual(cacheDetail?.tokenCount, 50)
  }

  func testFinishReason_decoding() throws {
    let decoder = JSONDecoder()
    let testCases: [FinishReason] = [
      .language,
      .unexpectedToolCall,
      .tooManyToolCalls,
      .missingThoughtSignature,
      .malformedResponse,
      .imageSafety,
      .imageProhibitedContent,
      .imageOther,
      .noImage,
      .imageRecitation,
    ]

    for expectedReason in testCases {
      let reasonString = expectedReason.rawValue
      let json = createResponseJSON(finishReason: reasonString)
      let response = try decoder.decode(GenerateContentResponse.self, from: json)
      XCTAssertEqual(
        response.candidates.first?.finishReason,
        expectedReason,
        "Failed to decode finishReason '\(reasonString)'"
      )
    }
  }

  // Helper function to create JSON for GenerateContentResponse with a specific finish reason
  private func createResponseJSON(finishReason: String) -> Data {
    return """
    {
      "candidates": [
        {
          "content": {
            "parts": [
              { "text": "Test reply" }
            ],
            "role": "model"
          },
          "finishReason": "\(finishReason)",
          "index": 0,
          "safetyRatings": []
        }
      ],
      "usageMetadata": {
        "promptTokenCount": 10,
        "cachedContentTokenCount": 0,
        "candidatesTokenCount": 5,
        "totalTokenCount": 15,
        "promptTokensDetails": [],
        "cacheTokensDetails": [],
        "candidatesTokensDetails": []
      }
    }
    """.data(using: .utf8)!
  }
}

@available(watchOS, unavailable)
final class LiveAPITests: XCTestCase {
  func liveThinkingNonBlockingToolsAndInteractionStatusAPI() {
    let config = LiveGenerationConfig(
      maxOutputTokens: 256,
      responseModalities: [.audio],
      speech: nil,
      inputAudioTranscription: nil,
      outputAudioTranscription: AudioTranscriptionConfig(),
      contextWindowCompression: nil,
      realtimeInputConfig: nil,
      thinkingConfig: ThinkingConfig(thinkingLevel: .low, includeThoughts: true)
    )
    let defaultConfig = LiveGenerationConfig(responseModalities: [.audio])
    _ = (config, defaultConfig)

    let behaviors: Set<LiveFunctionBehavior> = [.blocking, .nonBlocking]
    let declaration = FunctionDeclaration(
      name: "lookup",
      description: "Looks up information.",
      parameters: ["query": .string()],
      optionalParameters: ["query"],
      behavior: .nonBlocking
    )
    let defaultBehaviorDeclaration = FunctionDeclaration(
      name: "lookup",
      description: "Looks up information.",
      parameters: ["query": .string()],
      behavior: nil
    )
    _ = (behaviors, declaration, defaultBehaviorDeclaration)

    let schedulings: Set<FunctionResponseScheduling> = [.silent, .whenIdle, .interrupt]
    let responsePart = FunctionResponsePart(
      name: "lookup",
      response: ["ok": .bool(true)],
      functionId: "1",
      scheduling: .whenIdle
    )
    let omittedSchedulingPart = FunctionResponsePart(
      name: "lookup",
      response: ["ok": .bool(true)],
      scheduling: nil
    )
    let _: FunctionResponseScheduling? = responsePart.scheduling
    _ = (schedulings, omittedSchedulingPart)

    let statuses: Set<InteractionStatus> = [.unspecified, .inProgress, .idle]
    let describedStatuses = statuses.map(describeInteractionStatus)
    let _: (LiveServerContent) -> InteractionStatus? = { $0.interactionStatus }
    _ = describedStatuses
  }

  func liveAudioTranscriptionAndTranslationAPI(session: LiveSession) async {
    let translationConfig = TranslationConfig(
      targetLanguageCode: "es-US",
      echoTargetLanguage: false
    )
    let config = LiveGenerationConfig(
      maxOutputTokens: 256,
      responseModalities: [.audio],
      speech: nil,
      inputAudioTranscription: AudioTranscriptionConfig(
        languageCodes: ["en-US"],
        customVocabulary: ["Firebase"],
        mode: .smart
      ),
      outputAudioTranscription: AudioTranscriptionConfig(),
      contextWindowCompression: nil,
      realtimeInputConfig: nil,
      thinkingConfig: ThinkingConfig(thinkingLevel: .low, includeThoughts: true),
      translationConfig: translationConfig
    )
    let _: (LiveAudioTranscription) -> String? = { $0.languageCode }
    let _: (LiveServerContent) -> LiveAudioTranscription? = { $0.interimInputAudioTranscription }
    await session.sendAudioStreamEndRealtime()
    _ = config
  }

  private func describeInteractionStatus(_ status: InteractionStatus) -> String {
    switch status {
    case .unspecified:
      return "unspecified"
    case .inProgress:
      return "inProgress"
    case .idle:
      return "idle"
    @unknown default:
      return "unknown"
    }
  }
}
