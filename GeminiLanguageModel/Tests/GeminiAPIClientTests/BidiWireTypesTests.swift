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

import Foundation
import Testing
@_spi(GeminiWireTypes) import _GeminiGenerateContentWire

@Suite("BidiWireTypes Tests")
struct BidiWireTypesTests {
  private let encoder = JSONEncoder()
  private let decoder = JSONDecoder()

  // MARK: - ClientMessage

  @Test
  func clientMessageSetupRoundTrip() throws {
    let setup = BidiGenerateContent.Setup {
      $0.model = "models/gemini-2.5-flash"
      $0.inputAudioTranscription = Shared.AudioTranscriptionConfig {
        $0.languageCodes = ["en-US"]
        $0.mode = .verbatim
      }
      $0.outputAudioTranscription = Shared.AudioTranscriptionConfig {
        $0.mode = .smart
      }
      $0.realtimeInputConfig = BidiGenerateContent.RealtimeInputConfig {
        $0.activityHandling = .startOfActivityInterrupts
        $0.turnCoverage = .onlyActivity
        $0.automaticActivityDetection = BidiGenerateContent.AutomaticActivityDetection {
          $0.disabled = false
          $0.startOfSpeechSensitivity = .high
          $0.endOfSpeechSensitivity = .low
          $0.prefixPaddingMs = 200
          $0.silenceDurationMs = 500
        }
      }
      $0.contextWindowCompression = BidiGenerateContent.ContextWindowCompressionConfig {
        $0.triggerTokens = "16384"
        $0.slidingWindow = BidiGenerateContent.SlidingWindow {
          $0.targetTokens = "8192"
        }
      }
    }
    let message = BidiGenerateContent.ClientMessage {
      $0.messageType = .setup(setup)
    }

    let data = try encoder.encode(message)
    let jsonObject = try decoder.decode([String: Core.JSONValue].self, from: data)
    #expect(Set(jsonObject.keys) == ["setup"])

    let decoded = try decoder.decode(BidiGenerateContent.ClientMessage.self, from: data)
    #expect(decoded == message)
  }

  @Test
  func clientMessageRealtimeInputRoundTrip() throws {
    let startMessage = BidiGenerateContent.ClientMessage {
      $0.messageType = .realtimeInput(
        BidiGenerateContent.RealtimeInput {
          $0.activityStart = BidiGenerateContent.ActivityStart()
        }
      )
    }
    let endMessage = BidiGenerateContent.ClientMessage {
      $0.messageType = .realtimeInput(
        BidiGenerateContent.RealtimeInput {
          $0.activityEnd = BidiGenerateContent.ActivityEnd()
          $0.audio = Shared.Blob {
            $0.data = Data([1, 2, 3])
            $0.mimeType = "audio/pcm"
          }
        }
      )
    }

    for message in [startMessage, endMessage] {
      let data = try encoder.encode(message)
      let decoded = try decoder.decode(BidiGenerateContent.ClientMessage.self, from: data)
      #expect(decoded == message)
    }
  }

  @Test
  func clientMessageContentToolResponseAndContextUpdateRoundTrip() throws {
    let clientContent = BidiGenerateContent.ClientMessage {
      $0.messageType = .clientContent(
        BidiGenerateContent.ClientContent {
          $0.turns = [.text("Hello", role: "user")]
          $0.turnComplete = true
        }
      )
    }
    let toolResponse = BidiGenerateContent.ClientMessage {
      $0.messageType = .toolResponse(
        BidiGenerateContent.ToolResponse {
          $0.functionResponses = [
            Shared.FunctionResponse {
              $0.id = "call-1"
              $0.name = "getWeather"
              $0.response = ["tempC": .number(21)]
            }
          ]
        }
      )
    }
    let contextUpdate = BidiGenerateContent.ClientMessage {
      $0.messageType = .contextUpdate(
        BidiGenerateContent.ContextUpdate {
          $0.systemInstruction = .text("Updated instructions")
          $0.tools = BidiGenerateContent.ContextUpdateTools {
            $0.tools = [
              Shared.Tool {
                $0.functionDeclarations = [
                  Shared.FunctionDeclaration {
                    $0.name = "ping"
                  }
                ]
              }
            ]
          }
        }
      )
    }

    for message in [clientContent, toolResponse, contextUpdate] {
      let data = try encoder.encode(message)
      let decoded = try decoder.decode(BidiGenerateContent.ClientMessage.self, from: data)
      #expect(decoded == message)
    }
  }

  @Test
  func clientMessageUnrecognizedRoundTrip() throws {
    let json = #"{"futureClientPayload": {"flag": true}}"#
    let decoded = try decoder.decode(
      BidiGenerateContent.ClientMessage.self, from: Data(json.utf8)
    )
    guard case .unrecognized(let fields) = decoded.messageType else {
      Issue.record("Expected .unrecognized, got \(String(describing: decoded.messageType))")
      return
    }
    #expect(fields["futureClientPayload"] == .object(["flag": .bool(true)]))

    let reencoded = try encoder.encode(decoded)
    let reparsed = try decoder.decode(BidiGenerateContent.ClientMessage.self, from: reencoded)
    #expect(reparsed == decoded)
  }

  // MARK: - ServerMessage

  @Test
  func decodeServerMessageSetupComplete() throws {
    let json = #"{"setupComplete": {"sessionId": "sess-123"}}"#
    let message = try decoder.decode(
      BidiGenerateContent.ServerMessage.self, from: Data(json.utf8)
    )
    guard case .setupComplete(let complete) = message.messageType else {
      Issue.record("Expected .setupComplete, got \(String(describing: message.messageType))")
      return
    }
    #expect(complete.sessionID == "sess-123")
  }

  @Test
  func decodeServerMessageServerContentWithTranscriptionsAndUsageMetadata() throws {
    let json = """
      {
        "serverContent": {
          "modelTurn": {
            "role": "model",
            "parts": [{"text": "Hi there"}]
          },
          "generationComplete": true,
          "turnComplete": true,
          "inputTranscription": {
            "text": "Hello",
            "languageCode": "en-US",
            "startOffset": "0.100s",
            "endOffset": "0.500s",
            "finished": true
          },
          "outputTranscription": {
            "text": "Hi there"
          },
          "interactionStatus": "IDLE"
        },
        "usageMetadata": {
          "promptTokenCount": 5,
          "responseTokenCount": 10,
          "totalTokenCount": 15
        }
      }
      """

    let message = try decoder.decode(
      BidiGenerateContent.ServerMessage.self, from: Data(json.utf8)
    )
    guard case .serverContent(let content) = message.messageType else {
      Issue.record("Expected .serverContent, got \(String(describing: message.messageType))")
      return
    }
    #expect(content.generationComplete == true)
    #expect(content.turnComplete == true)
    #expect(content.interactionStatus == .idle)
    #expect(content.inputTranscription?.text == "Hello")
    #expect(content.inputTranscription?.languageCode == "en-US")
    #expect(content.inputTranscription?.startOffset == TimeSpan(seconds: 0, nanos: 100_000_000))
    #expect(content.inputTranscription?.endOffset == TimeSpan(seconds: 0, nanos: 500_000_000))
    #expect(content.inputTranscription?.finished == true)
    #expect(content.outputTranscription?.text == "Hi there")
    #expect(message.usageMetadata?.promptTokenCount == 5)
    #expect(message.usageMetadata?.responseTokenCount == 10)
    #expect(message.usageMetadata?.totalTokenCount == 15)
  }

  @Test
  func decodeServerMessageToolCallAndCancellation() throws {
    let toolCallJSON = """
      {
        "toolCall": {
          "functionCalls": [{"id": "call-1", "name": "sum", "args": {"a": 1}}]
        }
      }
      """
    let toolCallMessage = try decoder.decode(
      BidiGenerateContent.ServerMessage.self, from: Data(toolCallJSON.utf8)
    )
    guard case .toolCall(let toolCall) = toolCallMessage.messageType else {
      Issue.record("Expected .toolCall, got \(String(describing: toolCallMessage.messageType))")
      return
    }
    #expect(toolCall.functionCalls?.first?.id == "call-1")
    #expect(toolCall.functionCalls?.first?.name == "sum")

    let cancelJSON = #"{"toolCallCancellation": {"ids": ["call-1", "call-2"]}}"#
    let cancelMessage = try decoder.decode(
      BidiGenerateContent.ServerMessage.self, from: Data(cancelJSON.utf8)
    )
    guard case .toolCallCancellation(let cancellation) = cancelMessage.messageType else {
      Issue.record(
        "Expected .toolCallCancellation, got \(String(describing: cancelMessage.messageType))"
      )
      return
    }
    #expect(cancellation.ids == ["call-1", "call-2"])
  }

  @Test
  func decodeServerMessageGoAwayAndSessionResumptionUpdate() throws {
    let goAwayJSON = #"{"goAway": {"timeLeft": "1.250s"}}"#
    let goAwayMessage = try decoder.decode(
      BidiGenerateContent.ServerMessage.self, from: Data(goAwayJSON.utf8)
    )
    guard case .goAway(let goAway) = goAwayMessage.messageType else {
      Issue.record("Expected .goAway, got \(String(describing: goAwayMessage.messageType))")
      return
    }
    #expect(goAway.timeLeft == TimeSpan(seconds: 1, nanos: 250_000_000))

    let resumptionJSON = """
      {
        "sessionResumptionUpdate": {
          "newHandle": "handle-abc",
          "resumable": true,
          "lastConsumedClientMessageIndex": "7"
        }
      }
      """
    let resumptionMessage = try decoder.decode(
      BidiGenerateContent.ServerMessage.self, from: Data(resumptionJSON.utf8)
    )
    guard case .sessionResumptionUpdate(let update) = resumptionMessage.messageType else {
      Issue.record(
        "Expected .sessionResumptionUpdate, got \(String(describing: resumptionMessage.messageType))"
      )
      return
    }
    #expect(update.newHandle == "handle-abc")
    #expect(update.resumable == true)
    #expect(update.lastConsumedClientMessageIndex == "7")
  }

  @Test
  func decodeServerMessageVoiceActivity() throws {
    let startJSON = """
      {
        "voiceActivity": {
          "type": "ACTIVITY_START",
          "audioOffset": "2.520s"
        }
      }
      """
    let startMessage = try decoder.decode(
      BidiGenerateContent.ServerMessage.self, from: Data(startJSON.utf8)
    )
    #expect(startMessage.messageType == nil)
    let startActivity = try #require(startMessage.voiceActivity)
    #expect(startActivity.type == BidiGenerateContent.VoiceActivity.ActivityType.start)
    #expect(startActivity.audioOffset == TimeSpan(seconds: 2, nanos: 520_000_000))

    let reencodedStart = try encoder.encode(startMessage)
    let reparsedStart = try decoder.decode(
      BidiGenerateContent.ServerMessage.self, from: reencodedStart
    )
    #expect(reparsedStart == startMessage)

    let endJSON = #"{"voiceActivity": {"type": "ACTIVITY_END", "audioOffset": "3.640s"}}"#
    let endMessage = try decoder.decode(
      BidiGenerateContent.ServerMessage.self, from: Data(endJSON.utf8)
    )
    #expect(endMessage.messageType == nil)
    let endActivity = try #require(endMessage.voiceActivity)
    #expect(endActivity.type == .end)
    #expect(endActivity.audioOffset == TimeSpan(seconds: 3, nanos: 640_000_000))
  }

  @Test
  func serverMessageCombinedServerContentAndVoiceActivityRoundTrip() throws {
    let json = """
      {
        "serverContent": {},
        "voiceActivity": {
          "type": "ACTIVITY_START",
          "audioOffset": "2.520s"
        },
        "usageMetadata": {
          "totalTokenCount": 7
        }
      }
      """
    let message = try decoder.decode(
      BidiGenerateContent.ServerMessage.self, from: Data(json.utf8)
    )
    guard case .serverContent(let content) = message.messageType else {
      Issue.record("Expected .serverContent, got \(String(describing: message.messageType))")
      return
    }
    #expect(content == BidiGenerateContent.ServerContent())
    let activity = try #require(message.voiceActivity)
    #expect(activity.type == .start)
    #expect(activity.audioOffset == TimeSpan(seconds: 2, nanos: 520_000_000))
    #expect(message.usageMetadata?.totalTokenCount == 7)

    let reencoded = try encoder.encode(message)
    let jsonObject = try decoder.decode([String: Core.JSONValue].self, from: reencoded)
    #expect(Set(jsonObject.keys) == ["serverContent", "voiceActivity", "usageMetadata"])
    let reparsed = try decoder.decode(BidiGenerateContent.ServerMessage.self, from: reencoded)
    #expect(reparsed == message)
  }

  @Test
  func decodeServerMessageUnrecognized() throws {
    let json = #"{"futureServerPayload": {"code": 42}, "usageMetadata": {"totalTokenCount": 3}}"#
    let message = try decoder.decode(
      BidiGenerateContent.ServerMessage.self, from: Data(json.utf8)
    )
    guard case .unrecognized(let fields) = message.messageType else {
      Issue.record("Expected .unrecognized, got \(String(describing: message.messageType))")
      return
    }
    #expect(fields["futureServerPayload"] == .object(["code": .number(42)]))
    #expect(fields["usageMetadata"] == nil)
    #expect(message.usageMetadata?.totalTokenCount == 3)
    #expect(message.voiceActivity == nil)
  }
}
