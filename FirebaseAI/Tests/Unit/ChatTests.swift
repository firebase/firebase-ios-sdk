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

import FirebaseCore
import Foundation
import XCTest

@testable import FirebaseAILogic

@available(macOS 12.0, watchOS 8.0, *)
final class ChatTests: XCTestCase {
  let modelName = "test-model-name"
  let modelResourceName = "projects/my-project/locations/us-central1/models/test-model-name"

  var urlSession: URLSession!

  override func setUp() {
    let configuration = URLSessionConfiguration.default
    configuration.protocolClasses = [MockURLProtocol.self]
    urlSession = URLSession(configuration: configuration)
  }

  override func tearDown() {
    MockURLProtocol.requestHandler = nil
  }

  func testMergingText() async throws {
    let bundle = BundleTestUtil.bundle()
    let fileURL = try XCTUnwrap(bundle.url(
      forResource: "streaming-success-basic-reply-parts",
      withExtension: "txt",
      subdirectory: "mock-responses/vertexai"
    ))

    // Skip tests using MockURLProtocol on watchOS; unsupported in watchOS 2 and later, see
    // https://developer.apple.com/documentation/foundation/urlprotocol for details.
    #if os(watchOS)
      throw XCTSkip("Custom URL protocols are unsupported in watchOS 2 and later.")
    #else // os(watchOS)
      MockURLProtocol.requestHandler = { request in
        let response = HTTPURLResponse(
          url: request.url!,
          statusCode: 200,
          httpVersion: nil,
          headerFields: nil
        )!
        return (response, fileURL.lines)
      }

      let app = FirebaseApp(instanceWithName: "testApp",
                            options: FirebaseOptions(googleAppID: "ignore",
                                                     gcmSenderID: "ignore"))
      let model = GenerativeModel(
        modelName: modelName,
        modelResourceName: modelResourceName,
        firebaseInfo: FirebaseInfo(
          projectID: "my-project-id",
          apiKey: "API_KEY",
          firebaseAppID: "My app ID",
          firebaseApp: app,
          useLimitedUseAppCheckTokens: false
        ),
        apiConfig: FirebaseAI.defaultAgentPlatformAPIConfig,
        tools: nil,
        requestOptions: RequestOptions(),
        urlSession: urlSession
      )
      let chat = Chat(model: model, history: [])
      let input = "Test input"
      let stream = try chat.sendMessageStream(input)

      // Ensure the values are parsed correctly
      for try await value in stream {
        XCTAssertNotNil(value.text)
      }

      XCTAssertEqual(chat.history.count, 2)
      let part = try XCTUnwrap(chat.history[0].parts[0])
      let textPart = try XCTUnwrap(part as? TextPart)
      XCTAssertEqual(textPart.text, input)

      let finalText = "1 2 3 4 5 6 7 8"
      let assembledExpectation = ModelContent(role: "model", parts: finalText)
      XCTAssertEqual(chat.history[1], assembledExpectation)
    #endif // os(watchOS)
  }

  func testSendMessage_unary_appendsHistory() async throws {
    let expectedInput = "Test input"
    MockURLProtocol.requestHandler = try GenerativeModelTestUtil.httpRequestHandler(
      forResource: "unary-success-basic-reply-short",
      withExtension: "json",
      subdirectory: "mock-responses/googleai"
    )
    let model = GenerativeModel(
      modelName: modelName,
      modelResourceName: modelResourceName,
      firebaseInfo: GenerativeModelTestUtil.testFirebaseInfo(),
      apiConfig: FirebaseAI.defaultAgentPlatformAPIConfig,
      tools: nil,
      requestOptions: RequestOptions(),
      urlSession: urlSession
    )
    let chat = model.startChat()

    // Pre-condition: History should be empty.
    XCTAssertTrue(chat.history.isEmpty)

    let response = try await chat.sendMessage(expectedInput)

    XCTAssertNotNil(response.text)
    let text = try XCTUnwrap(response.text)
    XCTAssertFalse(text.isEmpty)

    // Post-condition: History should have the user's message and the model's response.
    XCTAssertEqual(chat.history.count, 2)
    let userInput = try XCTUnwrap(chat.history.first)
    XCTAssertEqual(userInput.role, "user")
    XCTAssertEqual(userInput.parts.count, 1)
    let userInputText = try XCTUnwrap(userInput.parts.first as? TextPart)
    XCTAssertEqual(userInputText.text, expectedInput)

    let modelResponse = try XCTUnwrap(chat.history.last)
    XCTAssertEqual(modelResponse.role, "model")
    XCTAssertEqual(modelResponse.parts.count, 1)
    let modelResponseText = try XCTUnwrap(modelResponse.parts.first as? TextPart)
    XCTAssertFalse(modelResponseText.text.isEmpty)
  }

  func testSendMessageStream_error_doesNotAppendHistory() async throws {
    MockURLProtocol.requestHandler = try GenerativeModelTestUtil.httpRequestHandler(
      forResource: "streaming-failure-finish-reason-safety",
      withExtension: "txt",
      subdirectory: "mock-responses/vertexai"
    )
    let model = GenerativeModel(
      modelName: modelName,
      modelResourceName: modelResourceName,
      firebaseInfo: GenerativeModelTestUtil.testFirebaseInfo(),
      apiConfig: FirebaseAI.defaultAgentPlatformAPIConfig,
      tools: nil,
      requestOptions: RequestOptions(),
      urlSession: urlSession
    )
    let chat = model.startChat()
    let input = "Test input"

    // Pre-condition: History should be empty.
    XCTAssertTrue(chat.history.isEmpty)

    do {
      let stream = try chat.sendMessageStream(input)
      for try await _ in stream {
        // Consume the stream.
      }
      XCTFail("Should have thrown a responseStoppedEarly error.")
    } catch let GenerateContentError.responseStoppedEarly(reason, _) {
      XCTAssertEqual(reason, .safety)
    } catch {
      XCTFail("Unexpected error thrown: \(error)")
    }

    // Post-condition: History should still be empty.
    XCTAssertEqual(chat.history.count, 0)
  }

  func testStartChat_withHistory_initializesCorrectly() async throws {
    let history = [
      ModelContent(role: "user", parts: "Question 1"),
      ModelContent(role: "model", parts: "Answer 1"),
    ]
    let model = GenerativeModel(
      modelName: modelName,
      modelResourceName: modelResourceName,
      firebaseInfo: GenerativeModelTestUtil.testFirebaseInfo(),
      apiConfig: FirebaseAI.defaultAgentPlatformAPIConfig,
      tools: nil,
      requestOptions: RequestOptions(),
      urlSession: urlSession
    )

    let chat = model.startChat(history: history)

    XCTAssertEqual(chat.history.count, 2)
    XCTAssertEqual(chat.history, history)
  }

  func testAggregatedChunks_speechMetadata_notCombined() throws {
    let history = History(history: [])
    let chunk1 = ModelContent(role: "model", parts: [TextPart("Regular text A")])
    let chunk2 = ModelContent(
      role: "model",
      parts: [
        TextPart("Spoken turn", speechMetadata: SpeechMetadata(speaker: "Joe", style: "cheerful")),
      ]
    )
    let chunk3 = ModelContent(role: "model", parts: [TextPart("Regular text B")])
    let chunk4 = ModelContent(role: "model", parts: [TextPart(" and C")])

    let result = history.aggregatedChunks([chunk1, chunk2, chunk3, chunk4])

    XCTAssertEqual(result.parts.count, 3)
    let part1 = try XCTUnwrap(result.parts[0] as? TextPart)
    XCTAssertEqual(part1.text, "Regular text A")
    XCTAssertNil(part1.speechMetadata)
    let part2 = try XCTUnwrap(result.parts[1] as? TextPart)
    XCTAssertEqual(part2.text, "Spoken turn")
    XCTAssertEqual(part2.speechMetadata, SpeechMetadata(speaker: "Joe", style: "cheerful"))
    let part3 = try XCTUnwrap(result.parts[2] as? TextPart)
    XCTAssertEqual(part3.text, "Regular text B and C")
    XCTAssertNil(part3.speechMetadata)
  }

  func testAggregatedChunks_adjacentSpeechMetadata_notCombined() throws {
    let history = History(history: [])
    let chunk1 = ModelContent(
      role: "model",
      parts: [
        TextPart("First turn", speechMetadata: SpeechMetadata(speaker: "Joe", style: "cheerful")),
      ]
    )
    let chunk2 = ModelContent(
      role: "model",
      parts: [
        TextPart("Second turn", speechMetadata: SpeechMetadata(speaker: "Joe", style: "cheerful")),
      ]
    )
    let chunk3 = ModelContent(
      role: "model",
      parts: [
        TextPart("Third turn", speechMetadata: SpeechMetadata(speaker: "Jane", style: "calm")),
      ]
    )

    let result = history.aggregatedChunks([chunk1, chunk2, chunk3])

    XCTAssertEqual(result.parts.count, 3)
    let part1 = try XCTUnwrap(result.parts[0] as? TextPart)
    XCTAssertEqual(part1.text, "First turn")
    XCTAssertEqual(part1.speechMetadata, SpeechMetadata(speaker: "Joe", style: "cheerful"))
    let part2 = try XCTUnwrap(result.parts[1] as? TextPart)
    XCTAssertEqual(part2.text, "Second turn")
    XCTAssertEqual(part2.speechMetadata, SpeechMetadata(speaker: "Joe", style: "cheerful"))
    let part3 = try XCTUnwrap(result.parts[2] as? TextPart)
    XCTAssertEqual(part3.text, "Third turn")
    XCTAssertEqual(part3.speechMetadata, SpeechMetadata(speaker: "Jane", style: "calm"))
  }

  func testAggregatedChunks_thoughtSignature_notCombined() throws {
    let history = History(history: [])
    let chunk1 = ModelContent(role: "model", parts: [TextPart("Regular text A")])
    let chunk2 = ModelContent(role: "model", parts: [TextPart("Signed 1", thoughtSignature: "sig")])
    let chunk3 = ModelContent(role: "model", parts: [TextPart("Empty sig", thoughtSignature: "")])
    let chunk4 = ModelContent(role: "model", parts: [TextPart("Signed 2", thoughtSignature: "sig")])
    let chunk5 = ModelContent(role: "model", parts: [TextPart("Regular text B")])
    let chunk6 = ModelContent(role: "model", parts: [TextPart(" and C")])

    let result = history.aggregatedChunks([chunk1, chunk2, chunk3, chunk4, chunk5, chunk6])

    XCTAssertEqual(result.parts.count, 5)
    let part1 = try XCTUnwrap(result.parts[0] as? TextPart)
    XCTAssertEqual(part1.text, "Regular text A")
    XCTAssertNil(part1.thoughtSignature)
    let part2 = try XCTUnwrap(result.parts[1] as? TextPart)
    XCTAssertEqual(part2.text, "Signed 1")
    XCTAssertEqual(part2.thoughtSignature, "sig")
    let part3 = try XCTUnwrap(result.parts[2] as? TextPart)
    XCTAssertEqual(part3.text, "Empty sig")
    XCTAssertEqual(part3.thoughtSignature, "")
    let part4 = try XCTUnwrap(result.parts[3] as? TextPart)
    XCTAssertEqual(part4.text, "Signed 2")
    XCTAssertEqual(part4.thoughtSignature, "sig")
    let part5 = try XCTUnwrap(result.parts[4] as? TextPart)
    XCTAssertEqual(part5.text, "Regular text B and C")
    XCTAssertNil(part5.thoughtSignature)
  }

  func testSendMessage_unary_codeExecution_appendsHistory() async throws {
    MockURLProtocol.requestHandler = try GenerativeModelTestUtil.httpRequestHandler(
      forResource: "unary-success-code-execution",
      withExtension: "json",
      subdirectory: "mock-responses/vertexai"
    )
    let model = GenerativeModel(
      modelName: modelName,
      modelResourceName: modelResourceName,
      firebaseInfo: GenerativeModelTestUtil.testFirebaseInfo(),
      apiConfig: FirebaseAI.defaultAgentPlatformAPIConfig,
      tools: [.codeExecution()],
      requestOptions: RequestOptions(),
      urlSession: urlSession
    )
    let chat = model.startChat()

    let response = try await chat.sendMessage("Test input")

    XCTAssertEqual(chat.history.count, 2)
    let modelResponse = try XCTUnwrap(chat.history.last)
    XCTAssertEqual(modelResponse.role, "model")
    let expectedParts = try XCTUnwrap(response.candidates.first?.content.parts)
    XCTAssertEqual(modelResponse.parts.count, expectedParts.count)
    XCTAssertEqual(modelResponse.parts.compactMap { $0 as? ExecutableCodePart }.count, 1)
    XCTAssertEqual(modelResponse.parts.compactMap { $0 as? CodeExecutionResultPart }.count, 1)
  }
}
