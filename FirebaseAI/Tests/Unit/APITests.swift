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
  }

  // Public API compile checks for `thoughtSignature` on `Part` types.
  func partThoughtSignatureAPI() {
    let data = Data([0x01, 0x02])
    let text = TextPart("a", thoughtSignature: "sig")
    let textNil = TextPart("a", thoughtSignature: nil)
    let textSpeech = TextPart(
      "a",
      speechMetadata: SpeechMetadata(speaker: "Joe"),
      thoughtSignature: "sig-speech"
    )
    let textNilSpeech = TextPart("a", speechMetadata: nil)
    let textNilSpeechSig = TextPart("a", speechMetadata: nil, thoughtSignature: "sig-nil-speech")
    let inline = InlineDataPart(data: data, mimeType: "image/png", thoughtSignature: "sig")
    let inlineNil = InlineDataPart(data: data, mimeType: "image/png", thoughtSignature: nil)
    let file = FileDataPart(
      uri: "gs://bucket/file",
      mimeType: "image/jpeg",
      thoughtSignature: "sig"
    )
    let fileNil = FileDataPart(
      uri: "gs://bucket/file",
      mimeType: "image/jpeg",
      thoughtSignature: nil
    )
    let call = FunctionCallPart(name: "f", args: [:], thoughtSignature: "sig")
    let callWithID = FunctionCallPart(name: "f", args: [:], id: "1", thoughtSignature: "sig")
    let callNil = FunctionCallPart(name: "f", args: [:], id: "1", thoughtSignature: nil)
    let code = ExecutableCodePart(language: .python, code: "print(1)", thoughtSignature: "sig")
    let codeNil = ExecutableCodePart(language: .python, code: "print(1)", thoughtSignature: nil)
    let result = CodeExecutionResultPart(outcome: .ok, output: "out", thoughtSignature: "sig")
    let resultNilOutput = CodeExecutionResultPart(
      outcome: .ok,
      output: nil,
      thoughtSignature: "sig"
    )
    let resultNilOutputDefaultSig = CodeExecutionResultPart(outcome: .ok, output: nil)
    let resultNilSig = CodeExecutionResultPart(outcome: .ok, output: "out", thoughtSignature: nil)
    let functionResponse = FunctionResponsePart(name: "f", response: [:])
    let existingText = TextPart("a")
    let existingTextSpeech = TextPart("a", speechMetadata: SpeechMetadata(speaker: "Joe"))
    let existingInline = InlineDataPart(data: data, mimeType: "image/png")
    let existingFile = FileDataPart(uri: "gs://bucket/file", mimeType: "image/jpeg")
    let existingCall = FunctionCallPart(name: "f", args: [:])
    let existingCallWithID = FunctionCallPart(name: "f", args: [:], id: "1")
    let existingCode = ExecutableCodePart(language: .python, code: "print(1)")
    let existingResult = CodeExecutionResultPart(outcome: .ok, output: "out")
    let anyParts: [any Part] = [
      text,
      textNil,
      textSpeech,
      textNilSpeech,
      textNilSpeechSig,
      inline,
      inlineNil,
      file,
      fileNil,
      call,
      callWithID,
      callNil,
      code,
      codeNil,
      result,
      resultNilOutput,
      resultNilOutputDefaultSig,
      resultNilSig,
      functionResponse,
      existingText,
      existingTextSpeech,
      existingInline,
      existingFile,
      existingCall,
      existingCallWithID,
      existingCode,
      existingResult,
    ]

    let _: String? = text.thoughtSignature
    let _: String? = inline.thoughtSignature
    let _: String? = file.thoughtSignature
    let _: String? = call.thoughtSignature
    let _: String? = callWithID.functionId
    let _: String? = code.thoughtSignature
    let _: String? = result.thoughtSignature
    let _: String? = resultNilOutput.output
    let _: String? = functionResponse.thoughtSignature
    let _: [String?] = anyParts.map(\.thoughtSignature)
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
