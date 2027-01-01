// Copyright 2025 Google LLC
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

import XCTest

@testable import FirebaseAILogic

@available(watchOS, unavailable)
final class BidiGenerateContentServerMessageTests: XCTestCase {
  let decoder = JSONDecoder()

  func testDecodeBidiGenerateContentServerMessage_setupComplete() throws {
    let json = """
    {
      "setupComplete" : {}
    }
    """
    let jsonData = try XCTUnwrap(json.data(using: .utf8))

    let serverMessage = try decoder.decode(BidiGenerateContentServerMessage.self, from: jsonData)
    guard case .setupComplete = serverMessage.messageType else {
      XCTFail("Decoded message is not a setupComplete message.")
      return
    }
  }

  func testDecodeBidiGenerateContentServerMessage_serverContent() throws {
    let json = """
    {
      "serverContent" : {
        "modelTurn" : {
          "parts" : [
            {
              "inlineData" : {
                "data" : "BQUFBQU=",
                "mimeType" : "audio/pcm"
              }
            }
          ],
          "role" : "model"
        },
        "turnComplete": true,
        "groundingMetadata": {
          "webSearchQueries": ["query1", "query2"],
          "groundingChunks": [
            { "web": { "uri": "uri1", "title": "title1" } }
          ],
          "groundingSupports": [
            { "segment": { "endIndex": 10, "text": "text" }, "groundingChunkIndices": [0] }
          ],
          "searchEntryPoint": { "renderedContent": "html" }
        },
        "inputTranscription": {
          "text": "What day of the week is it?"
        },
        "outputTranscription": {
          "text": "Today is friday"
        }
      }
    }
    """
    let jsonData = try XCTUnwrap(json.data(using: .utf8))

    let serverMessage = try decoder.decode(BidiGenerateContentServerMessage.self, from: jsonData)
    guard case let .serverContent(serverContent) = serverMessage.messageType else {
      XCTFail("Decoded message is not a serverContent message.")
      return
    }

    XCTAssertEqual(serverContent.turnComplete, true)
    XCTAssertNil(serverContent.interrupted)
    XCTAssertNil(serverContent.generationComplete)

    let modelTurn = try XCTUnwrap(serverContent.modelTurn)
    XCTAssertEqual(modelTurn.role, "model")
    XCTAssertEqual(modelTurn.parts.count, 1)
    let part = try XCTUnwrap(modelTurn.parts.first as? InlineDataPart)
    XCTAssertEqual(part.data, Data(repeating: 5, count: 5))
    XCTAssertEqual(part.mimeType, "audio/pcm")

    let metadata = try XCTUnwrap(serverContent.groundingMetadata)
    XCTAssertEqual(metadata.webSearchQueries, ["query1", "query2"])
    XCTAssertEqual(metadata.groundingChunks.count, 1)
    let groundingChunk = try XCTUnwrap(metadata.groundingChunks.first)
    let webChunk = try XCTUnwrap(groundingChunk.web)
    XCTAssertEqual(webChunk.uri, "uri1")
    XCTAssertEqual(metadata.groundingSupports.count, 1)
    let groundingSupport = try XCTUnwrap(metadata.groundingSupports.first)
    XCTAssertEqual(groundingSupport.segment.startIndex, 0)
    XCTAssertEqual(groundingSupport.segment.partIndex, 0)
    XCTAssertEqual(groundingSupport.segment.endIndex, 10)
    XCTAssertEqual(groundingSupport.segment.text, "text")
    let searchEntryPoint = try XCTUnwrap(metadata.searchEntryPoint)
    XCTAssertEqual(searchEntryPoint.renderedContent, "html")

    let inputTranscription = try XCTUnwrap(serverContent.inputTranscription)
    XCTAssertEqual(inputTranscription.text, "What day of the week is it?")

    let outputTranscription = try XCTUnwrap(serverContent.outputTranscription)
    XCTAssertEqual(outputTranscription.text, "Today is friday")
  }

  func testDecodeBidiGenerateContentServerMessage_toolCall() throws {
    let json = """
    {
      "toolCall" : {
        "functionCalls" : [
          {
            "name": "changeBackgroundColor",
            "id": "functionCall-12345-67890",
            "args" : {
              "color": "#F54927"
            }
          }
        ]
      }
    }
    """
    let jsonData = try XCTUnwrap(json.data(using: .utf8))

    let serverMessage = try decoder.decode(BidiGenerateContentServerMessage.self, from: jsonData)
    guard case let .toolCall(toolCall) = serverMessage.messageType else {
      XCTFail("Decoded message is not a toolCall message.")
      return
    }

    let functionCalls = try XCTUnwrap(toolCall.functionCalls)
    XCTAssertEqual(functionCalls.count, 1)
    let functionCall = try XCTUnwrap(functionCalls.first)
    XCTAssertEqual(functionCall.name, "changeBackgroundColor")
    XCTAssertEqual(functionCall.id, "functionCall-12345-67890")
    let args = try XCTUnwrap(functionCall.args)
    guard case let .string(color) = args["color"] else {
      XCTFail("Missing color argument")
      return
    }
    XCTAssertEqual(color, "#F54927")
  }

  func testDecodeBidiGenerateContentServerMessage_toolCallCancellation() throws {
    let json = """
    {
      "toolCallCancellation" : {
        "ids" : ["functionCall-12345-67890"]
      }
    }
    """
    let jsonData = try XCTUnwrap(json.data(using: .utf8))

    let serverMessage = try decoder.decode(BidiGenerateContentServerMessage.self, from: jsonData)
    guard case let .toolCallCancellation(toolCallCancellation) = serverMessage.messageType else {
      XCTFail("Decoded message is not a toolCallCancellation message.")
      return
    }

    let ids = try XCTUnwrap(toolCallCancellation.ids)
    XCTAssertEqual(ids, ["functionCall-12345-67890"])
  }

  func testDecodeBidiGenerateContentServerMessage_goAway() throws {
    let json = """
    {
      "goAway" : {
        "timeLeft": "1.23456789s"
      }
    }
    """
    let jsonData = try XCTUnwrap(json.data(using: .utf8))

    let serverMessage = try decoder.decode(BidiGenerateContentServerMessage.self, from: jsonData)
    guard case let .goAway(goAway) = serverMessage.messageType else {
      XCTFail("Decoded message is not a goAway message.")
      return
    }

    XCTAssertEqual(goAway.timeLeft?.seconds, 1)
    XCTAssertEqual(goAway.timeLeft?.nanos, 234_567_890)
  }

  func testDecodeBidiGenerateContentServerMessage_voiceActivity_activityStart() throws {
    let json = """
    {
      "voiceActivity" : {
        "type" : "ACTIVITY_START",
        "audioOffset" : "2.520s"
      }
    }
    """
    let jsonData = try XCTUnwrap(json.data(using: .utf8))

    let serverMessage = try decoder.decode(BidiGenerateContentServerMessage.self, from: jsonData)
    guard case let .voiceActivity(voiceActivity) = serverMessage.messageType else {
      XCTFail("Decoded message is not a voiceActivity message.")
      return
    }

    XCTAssertEqual(voiceActivity.type, .start)
    XCTAssertEqual(voiceActivity.audioOffset?.seconds, 2)
    XCTAssertEqual(voiceActivity.audioOffset?.nanos, 520_000_000)
  }

  func testDecodeBidiGenerateContentServerMessage_voiceActivity_activityEnd() throws {
    let json = """
    {
      "voiceActivity" : {
        "type" : "ACTIVITY_END",
        "audioOffset" : "3.640s"
      }
    }
    """
    let jsonData = try XCTUnwrap(json.data(using: .utf8))

    let serverMessage = try decoder.decode(BidiGenerateContentServerMessage.self, from: jsonData)
    guard case let .voiceActivity(voiceActivity) = serverMessage.messageType else {
      XCTFail("Decoded message is not a voiceActivity message.")
      return
    }

    XCTAssertEqual(voiceActivity.type, .end)
    XCTAssertEqual(voiceActivity.audioOffset?.seconds, 3)
    XCTAssertEqual(voiceActivity.audioOffset?.nanos, 640_000_000)
  }

  func testDecodeBidiGenerateContentServerMessage_voiceActivity_missingFields() throws {
    let json = """
    {
      "voiceActivity" : {}
    }
    """
    let jsonData = try XCTUnwrap(json.data(using: .utf8))

    let serverMessage = try decoder.decode(BidiGenerateContentServerMessage.self, from: jsonData)
    guard case let .voiceActivity(voiceActivity) = serverMessage.messageType else {
      XCTFail("Decoded message is not a voiceActivity message.")
      return
    }

    XCTAssertNil(voiceActivity.type)
    XCTAssertNil(voiceActivity.audioOffset)
  }

  func testDecodeBidiGenerateContentServerMessage_unsupportedMessageType() throws {
    let json = """
    {
      "someFutureMessage" : {
        "someField" : "someValue"
      }
    }
    """
    let jsonData = try XCTUnwrap(json.data(using: .utf8))

    XCTAssertThrowsError(
      try decoder.decode(BidiGenerateContentServerMessage.self, from: jsonData)
    ) { error in
      XCTAssert(
        error is InvalidMessageTypeError,
        "Expected InvalidMessageTypeError, but got \(error) instead."
      )
    }
  }

  func testDecodeBidiGenerateContentServerMessage_interactionStatus_omittedIsNil() throws {
    let serverContent = try decodeServerContent("""
    {
      "serverContent" : {
        "turnComplete" : true
      }
    }
    """)

    let content = LiveServerContent(serverContent)

    XCTAssertNil(content.interactionStatus)
  }

  func testDecodeBidiGenerateContentServerMessage_interactionStatus_knownValues() throws {
    let testCases: [(String, InteractionStatus)] = [
      ("IN_PROGRESS", .inProgress),
      ("IDLE", .idle),
      ("INTERACTION_STATUS_UNSPECIFIED", .unspecified),
    ]

    for (rawStatus, expectedStatus) in testCases {
      let serverContent = try decodeServerContent("""
      {
        "serverContent" : {
          "turnComplete" : true,
          "interactionStatus" : "\(rawStatus)"
        }
      }
      """)

      let content = LiveServerContent(serverContent)

      XCTAssertEqual(content.interactionStatus, expectedStatus)
    }
  }

  func testDecodeBidiGenerateContentServerMessage_interactionStatus_requiresAction_isSilent()
    throws {
    #if DEBUG
      var loggedCodes = [AILog.MessageCode]()
      var errorCodes = [AILog.MessageCode]()
      AILog.logInterceptor = { level, code, _ in
        loggedCodes.append(code)
        if level == .error {
          errorCodes.append(code)
        }
      }
      defer { AILog.logInterceptor = nil }
    #endif
    let json = """
    {
      "serverContent" : {
        "interactionStatus" : "REQUIRES_ACTION"
      }
    }
    """

    let content = try LiveServerContent(decodeServerContent(json))

    XCTAssertEqual(content.interactionStatus, .unspecified)
    #if DEBUG
      XCTAssertTrue(loggedCodes.isEmpty)
      XCTAssertTrue(errorCodes.isEmpty)
    #endif
  }

  func testDecodeBidiGenerateContentServerMessage_interactionStatus_unknown_logsError() throws {
    #if DEBUG
      var errorCodes = [AILog.MessageCode]()
      AILog.logInterceptor = { level, code, _ in
        if level == .error {
          errorCodes.append(code)
        }
      }
      defer { AILog.logInterceptor = nil }
    #endif
    let json = """
    {
      "serverContent" : {
        "interactionStatus" : "FUTURE_STATUS"
      }
    }
    """

    let content = try LiveServerContent(decodeServerContent(json))

    XCTAssertEqual(content.interactionStatus, .unspecified)
    #if DEBUG
      XCTAssertEqual(errorCodes, [.liveSessionUnrecognizedInteractionStatus])
    #endif
  }

  func testDecodeBidiGenerateContentServerMessage_transcriptionLanguageCode() throws {
    let serverContent = try decodeServerContent("""
    {
      "serverContent" : {
        "inputTranscription" : {
          "text" : "Hello there",
          "languageCode" : "en-US"
        },
        "outputTranscription" : {
          "text" : "Hola",
          "languageCode" : "es-US"
        }
      }
    }
    """)

    let content = LiveServerContent(serverContent)

    XCTAssertEqual(content.inputAudioTranscription?.text, "Hello there")
    XCTAssertEqual(content.inputAudioTranscription?.languageCode, "en-US")
    XCTAssertEqual(content.outputAudioTranscription?.text, "Hola")
    XCTAssertEqual(content.outputAudioTranscription?.languageCode, "es-US")
    XCTAssertNil(content.interimInputAudioTranscription)
  }

  func testDecodeBidiGenerateContentServerMessage_transcriptionLanguageCodeOmitted_isNil() throws {
    let serverContent = try decodeServerContent("""
    {
      "serverContent" : {
        "inputTranscription" : {
          "text" : "Hello there"
        }
      }
    }
    """)

    let content = LiveServerContent(serverContent)

    XCTAssertEqual(content.inputAudioTranscription?.text, "Hello there")
    XCTAssertNil(content.inputAudioTranscription?.languageCode)
  }

  func testDecodeBidiGenerateContentServerMessage_interimInputTranscription() throws {
    let serverContent = try decodeServerContent("""
    {
      "serverContent" : {
        "interimInputTranscription" : {
          "text" : "Hel",
          "languageCode" : "en-US"
        }
      }
    }
    """)

    let content = LiveServerContent(serverContent)

    XCTAssertEqual(content.interimInputAudioTranscription?.text, "Hel")
    XCTAssertEqual(content.interimInputAudioTranscription?.languageCode, "en-US")
    XCTAssertNil(content.inputAudioTranscription)
  }

  private func decodeServerContent(_ json: String) throws -> BidiGenerateContentServerContent {
    let jsonData = try XCTUnwrap(json.data(using: .utf8))
    let serverMessage = try decoder.decode(BidiGenerateContentServerMessage.self, from: jsonData)
    guard case let .serverContent(serverContent) = serverMessage.messageType else {
      return try XCTUnwrap(
        nil,
        "Expected a serverContent message, but got \(serverMessage.messageType) instead."
      )
    }

    return serverContent
  }
}
