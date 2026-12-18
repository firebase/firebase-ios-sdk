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

@testable import FirebaseAILogic
import Foundation
import XCTest

@available(watchOS, unavailable)
final class LiveGenerationConfigTests: XCTestCase {
  let encoder = JSONEncoder()

  override func setUp() {
    encoder.outputFormatting = .init(
      arrayLiteral: .prettyPrinted, .sortedKeys, .withoutEscapingSlashes
    )
  }

  func testEncodeLiveGenerationConfig_speechConfig() throws {
    let testCases: [(LiveGenerationConfig, String)] = [
      (
        LiveGenerationConfig(speech: SpeechConfig(voiceName: "Charon")),
        """
        "speechConfig" : {
            "voiceConfig" : {
              "prebuiltVoiceConfig" : {
                "voiceName" : "Charon"
              }
            }
          }
        """
      ),
      (
        LiveGenerationConfig(speech: SpeechConfig(voiceName: "Charon", languageCode: "en-US")),
        """
        "speechConfig" : {
            "languageCode" : "en-US",
            "voiceConfig" : {
              "prebuiltVoiceConfig" : {
                "voiceName" : "Charon"
              }
            }
          }
        """
      ),
      // Note: While multiSpeakerVoiceConfig is not supported by the Live API, we still
      // test that the underlying model correctly encodes this configuration in case
      // future support is added, or to verify encoding behavior.
      (
        LiveGenerationConfig(speech: SpeechConfig(
          multiSpeakerVoiceConfig: MultiSpeakerVoiceConfig(speakerVoiceConfigs: [
            SpeakerVoiceConfig(speaker: "Speaker1", voiceName: "Puck"),
            SpeakerVoiceConfig(speaker: "Speaker2", voiceName: "Charon"),
          ]),
          languageCode: "en-US"
        )),
        """
        "speechConfig" : {
            "languageCode" : "en-US",
            "multiSpeakerVoiceConfig" : {
              "speakerVoiceConfigs" : [
                {
                  "speaker" : "Speaker1",
                  "voiceConfig" : {
                    "prebuiltVoiceConfig" : {
                      "voiceName" : "Puck"
                    }
                  }
                },
                {
                  "speaker" : "Speaker2",
                  "voiceConfig" : {
                    "prebuiltVoiceConfig" : {
                      "voiceName" : "Charon"
                    }
                  }
                }
              ]
            }
          }
        """
      ),
    ]

    for (liveConfig, expectedJSONSnippet) in testCases {
      let jsonData = try encoder.encode(liveConfig.bidiGenerationConfig)
      let json = try XCTUnwrap(String(data: jsonData, encoding: .utf8))
      XCTAssertEqual(json, """
      {
        \(expectedJSONSnippet)
      }
      """)
    }
  }

  func testEncodeLiveGenerationConfig_thinkingConfig_inSetupMessage() throws {
    let liveConfig = LiveGenerationConfig(
      responseModalities: [.audio],
      thinkingConfig: ThinkingConfig(thinkingLevel: .low, includeThoughts: true)
    )
    let setupMessage = BidiGenerateContentClientMessage.setup(BidiGenerateContentSetup(
      model: "models/gemini-3.8-live-extended-thinking",
      generationConfig: liveConfig.bidiGenerationConfig
    ))

    let jsonData = try encoder.encode(setupMessage)

    let json = try XCTUnwrap(String(data: jsonData, encoding: .utf8))
    XCTAssertEqual(json, """
    {
      "setup" : {
        "generationConfig" : {
          "responseModalities" : [
            "AUDIO"
          ],
          "thinkingConfig" : {
            "includeThoughts" : true,
            "thinkingLevel" : "LOW"
          }
        },
        "model" : "models/gemini-3.8-live-extended-thinking"
      }
    }
    """)
  }

  func testEncodeLiveGenerationConfig_nilThinkingConfig_isOmitted() throws {
    let liveConfig = LiveGenerationConfig(responseModalities: [.audio], thinkingConfig: nil)
    let setupMessage = BidiGenerateContentClientMessage.setup(BidiGenerateContentSetup(
      model: "models/gemini-3.8-live",
      generationConfig: liveConfig.bidiGenerationConfig
    ))

    let jsonData = try encoder.encode(setupMessage)

    let json = try XCTUnwrap(String(data: jsonData, encoding: .utf8))
    XCTAssertEqual(json, """
    {
      "setup" : {
        "generationConfig" : {
          "responseModalities" : [
            "AUDIO"
          ]
        },
        "model" : "models/gemini-3.8-live"
      }
    }
    """)
  }

  func testEncodeLiveSetup_audioTranscription_emptyAndEmptyArraysEncodeEmptyObject() throws {
    let configs = [
      LiveGenerationConfig(
        inputAudioTranscription: AudioTranscriptionConfig(),
        outputAudioTranscription: AudioTranscriptionConfig()
      ),
      LiveGenerationConfig(
        inputAudioTranscription: AudioTranscriptionConfig(
          languageCodes: [],
          customVocabulary: [],
          diarization: true,
          wordTimestamp: true
        ),
        outputAudioTranscription: AudioTranscriptionConfig(
          languageCodes: [],
          customVocabulary: [],
          diarization: false,
          wordTimestamp: false
        )
      ),
    ]

    for liveConfig in configs {
      let setupMessage = BidiGenerateContentClientMessage.setup(BidiGenerateContentSetup(
        model: "models/gemini-3.5-transcribe-live",
        generationConfig: liveConfig.bidiGenerationConfig,
        inputAudioTranscription: liveConfig.inputAudioTranscription,
        outputAudioTranscription: liveConfig.outputAudioTranscription
      ))

      let jsonData = try encoder.encode(setupMessage)

      let json = try XCTUnwrap(String(data: jsonData, encoding: .utf8))
      XCTAssertEqual(json, """
      {
        "setup" : {
          "generationConfig" : {

          },
          "inputAudioTranscription" : {

          },
          "model" : "models/gemini-3.5-transcribe-live",
          "outputAudioTranscription" : {

          }
        }
      }
      """)
    }
  }

  func testEncodeLiveSetup_audioTranscription_optionsAndUnaryFieldsOmitted() throws {
    let liveConfig = LiveGenerationConfig(
      inputAudioTranscription: AudioTranscriptionConfig(
        languageCodes: ["en-US", "fr-FR"],
        customVocabulary: ["Firebase", "Gemini"],
        mode: .verbatim,
        diarization: true,
        wordTimestamp: true
      ),
      outputAudioTranscription: AudioTranscriptionConfig(
        languageCodes: ["es-US"],
        mode: .smart,
        diarization: true,
        wordTimestamp: true
      )
    )
    let setupMessage = BidiGenerateContentClientMessage.setup(BidiGenerateContentSetup(
      model: "models/gemini-3.5-transcribe-live",
      generationConfig: liveConfig.bidiGenerationConfig,
      inputAudioTranscription: liveConfig.inputAudioTranscription,
      outputAudioTranscription: liveConfig.outputAudioTranscription
    ))

    let jsonData = try encoder.encode(setupMessage)

    let json = try XCTUnwrap(String(data: jsonData, encoding: .utf8))
    XCTAssertEqual(json, """
    {
      "setup" : {
        "generationConfig" : {

        },
        "inputAudioTranscription" : {
          "customVocabulary" : [
            "Firebase",
            "Gemini"
          ],
          "languageCodes" : [
            "en-US",
            "fr-FR"
          ],
          "mode" : "VERBATIM"
        },
        "model" : "models/gemini-3.5-transcribe-live",
        "outputAudioTranscription" : {
          "languageCodes" : [
            "es-US"
          ],
          "mode" : "SMART"
        }
      }
    }
    """)
  }

  func testEncodeLiveSetup_translationConfig_withEchoTargetLanguage() throws {
    let liveConfig = LiveGenerationConfig(
      responseModalities: [.audio],
      translationConfig: TranslationConfig(
        targetLanguageCode: "es-US",
        echoTargetLanguage: false
      )
    )
    let setupMessage = BidiGenerateContentClientMessage.setup(BidiGenerateContentSetup(
      model: "models/gemini-3.5-live-translate-preview",
      generationConfig: liveConfig.bidiGenerationConfig
    ))

    let jsonData = try encoder.encode(setupMessage)

    let json = try XCTUnwrap(String(data: jsonData, encoding: .utf8))
    XCTAssertEqual(json, """
    {
      "setup" : {
        "generationConfig" : {
          "responseModalities" : [
            "AUDIO"
          ],
          "translationConfig" : {
            "echoTargetLanguage" : false,
            "targetLanguageCode" : "es-US"
          }
        },
        "model" : "models/gemini-3.5-live-translate-preview"
      }
    }
    """)
  }

  func testEncodeLiveSetup_translationConfig_omitsNilEchoTargetLanguage() throws {
    let liveConfig = LiveGenerationConfig(
      responseModalities: [.audio],
      translationConfig: TranslationConfig(targetLanguageCode: "fr-FR")
    )
    let setupMessage = BidiGenerateContentClientMessage.setup(BidiGenerateContentSetup(
      model: "models/gemini-3.5-live-translate-preview",
      generationConfig: liveConfig.bidiGenerationConfig
    ))

    let jsonData = try encoder.encode(setupMessage)

    let json = try XCTUnwrap(String(data: jsonData, encoding: .utf8))
    XCTAssertEqual(json, """
    {
      "setup" : {
        "generationConfig" : {
          "responseModalities" : [
            "AUDIO"
          ],
          "translationConfig" : {
            "targetLanguageCode" : "fr-FR"
          }
        },
        "model" : "models/gemini-3.5-live-translate-preview"
      }
    }
    """)
  }

  func testEncodeRealtimeInput_audioStreamEnd() throws {
    let message = BidiGenerateContentClientMessage.realtimeInput(
      BidiGenerateContentRealtimeInput(audioStreamEnd: true)
    )

    let jsonData = try encoder.encode(message)

    let json = try XCTUnwrap(String(data: jsonData, encoding: .utf8))
    XCTAssertEqual(json, """
    {
      "realtimeInput" : {
        "audioStreamEnd" : true
      }
    }
    """)
  }
}
