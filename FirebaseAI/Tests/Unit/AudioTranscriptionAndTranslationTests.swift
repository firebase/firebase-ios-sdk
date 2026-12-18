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

@testable import FirebaseAILogic

struct AudioTranscriptionAndTranslationTests {
  private let decoder = JSONDecoder()
  private let encoder: JSONEncoder = {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
    return encoder
  }()

  // MARK: - OneOfData Audio Transcription Decoding Precedence (All 6 Cases)

  @Test
  func `OneOfData decodes text-only part as TextPart`() throws {
    let json = """
    {
      "role": "model",
      "parts": [
        { "text": "Hello world" }
      ]
    }
    """

    let content = try decoder.decode(ModelContent.self, from: Data(json.utf8))

    #expect(content.parts.count == 1)
    let textPart = try #require(content.parts.first as? TextPart)
    #expect(textPart.text == "Hello world")
  }

  @Test
  func `OneOfData decodes audioTranscription-only part including sparse object`() throws {
    let json = """
    {
      "role": "model",
      "parts": [
        {
          "audioTranscription": {
            "text": "Hello there.",
            "speakerLabel": "Speaker 1",
            "words": [
              { "word": "Hello", "startOffset": "0.160s", "endOffset": "0.480s" },
              { "word": "there." }
            ]
          }
        },
        {
          "audioTranscription": {}
        }
      ]
    }
    """

    let content = try decoder.decode(ModelContent.self, from: Data(json.utf8))

    #expect(content.parts.count == 2)
    let firstPart = try #require(content.parts[0] as? AudioTranscriptionPart)
    #expect(firstPart.text == "Hello there.")
    #expect(firstPart.speakerLabel == "Speaker 1")
    #expect(firstPart.words.count == 2)
    #expect(firstPart.words[0].word == "Hello")
    let startOffset = try #require(firstPart.words[0].startOffset)
    let endOffset = try #require(firstPart.words[0].endOffset)
    #expect(abs(startOffset - 0.16) < 1e-9)
    #expect(abs(endOffset - 0.48) < 1e-9)
    #expect(firstPart.words[1].word == "there.")
    #expect(firstPart.words[1].startOffset == nil)
    #expect(firstPart.words[1].endOffset == nil)

    let sparsePart = try #require(content.parts[1] as? AudioTranscriptionPart)
    #expect(sparsePart.text == "")
    #expect(sparsePart.speakerLabel == nil)
    #expect(sparsePart.words.isEmpty)
  }

  @Test
  func `OneOfData keeps TextPart when dual-populated without structured metadata`() throws {
    let json = """
    {
      "role": "model",
      "parts": [
        {
          "text": "Hello world",
          "audioTranscription": {
            "text": "Hello world",
            "speakerLabel": "",
            "words": [],
            "languageCode": "en"
          }
        }
      ]
    }
    """

    let content = try decoder.decode(ModelContent.self, from: Data(json.utf8))

    #expect(content.parts.count == 1)
    let textPart = try #require(content.parts.first as? TextPart)
    #expect(textPart.text == "Hello world")
  }

  @Test
  func `OneOfData promotes dual-populated part with non-empty speakerLabel or words`() throws {
    let json = """
    {
      "role": "model",
      "parts": [
        {
          "text": "Hello from speaker",
          "audioTranscription": {
            "text": "Hello from speaker",
            "speakerLabel": "Speaker 1"
          }
        },
        {
          "text": "Timed words",
          "audioTranscription": {
            "text": "Timed words",
            "words": [
              { "word": "Timed", "startOffset": "0.100s", "endOffset": "0.300s" }
            ]
          }
        }
      ]
    }
    """

    let content = try decoder.decode(ModelContent.self, from: Data(json.utf8))

    #expect(content.parts.count == 2)
    let speakerPart = try #require(content.parts[0] as? AudioTranscriptionPart)
    #expect(speakerPart.text == "Hello from speaker")
    #expect(speakerPart.speakerLabel == "Speaker 1")
    #expect(speakerPart.words.isEmpty)

    let timedPart = try #require(content.parts[1] as? AudioTranscriptionPart)
    #expect(timedPart.text == "Timed words")
    #expect(timedPart.speakerLabel == nil)
    #expect(timedPart.words.count == 1)
    #expect(timedPart.words[0].word == "Timed")
  }

  @Test
  func `OneOfData preserves InlineDataPart when paired with audioTranscription`() throws {
    let audioBytes = Data([0x01, 0x02, 0x03, 0x04])
    let json = """
    {
      "role": "model",
      "parts": [
        {
          "inlineData": {
            "mimeType": "audio/wav",
            "data": "\(audioBytes.base64EncodedString())"
          },
          "audioTranscription": {
            "text": "Hello",
            "speakerLabel": "Speaker 1"
          }
        }
      ]
    }
    """

    let content = try decoder.decode(ModelContent.self, from: Data(json.utf8))

    #expect(content.parts.count == 1)
    let inlinePart = try #require(content.parts.first as? InlineDataPart)
    #expect(inlinePart.mimeType == "audio/wav")
    #expect(inlinePart.data == audioBytes)
  }

  @Test
  func `OneOfData handles null text and malformed audioTranscription safely`() throws {
    let json = """
    {
      "candidates": [
        {
          "content": {
            "role": "model",
            "parts": [
              {
                "text": null,
                "audioTranscription": {
                  "text": "Decoded despite null text"
                }
              },
              {
                "text": "Fallback text",
                "audioTranscription": "not-an-object"
              },
              {
                "audioTranscription": "not-an-object"
              },
              {
                "text": null,
                "audioTranscription": {
                  "words": "not-an-array"
                }
              }
            ]
          },
          "finishReason": "STOP"
        }
      ]
    }
    """

    let response = try decoder.decode(GenerateContentResponse.self, from: Data(json.utf8))

    let candidate = try #require(response.candidates.first)
    #expect(candidate.content.parts.count == 2)
    let transcriptionPart = try #require(candidate.content.parts[0] as? AudioTranscriptionPart)
    #expect(transcriptionPart.text == "Decoded despite null text")
    let textPart = try #require(candidate.content.parts[1] as? TextPart)
    #expect(textPart.text == "Fallback text")
    #expect(response.audioTranscriptionParts == [transcriptionPart])
    #expect(response.text == "Fallback text")
  }

  // MARK: - AudioTranscriptionConfig Equality & Request Encoding

  @Test
  func `AudioTranscriptionConfig preserves empty array inequality while wire omits empty arrays`()
    throws {
    let emptyLanguages = AudioTranscriptionConfig(languageCodes: [])
    let nilLanguages = AudioTranscriptionConfig(languageCodes: nil)
    let emptyVocabulary = AudioTranscriptionConfig(customVocabulary: [])
    let nilVocabulary = AudioTranscriptionConfig(customVocabulary: nil)
    let request = GenerateContentRequest(
      model: "models/gemini-3.5-transcribe-preview",
      contents: [ModelContent(role: "user", parts: "Transcribe")],
      generationConfig: GenerationConfig(
        audioTranscriptionConfig: AudioTranscriptionConfig(
          languageCodes: [],
          customVocabulary: [],
          mode: .verbatim,
          diarization: true,
          wordTimestamp: true
        )
      ),
      safetySettings: nil,
      tools: nil,
      toolConfig: nil,
      systemInstruction: nil,
      apiConfig: FirebaseAI.defaultAgentPlatformAPIConfig,
      apiMethod: .generateContent,
      options: RequestOptions()
    )

    let encodedData = try encoder.encode(request)

    let jsonObject = try #require(
      JSONSerialization.jsonObject(with: encodedData) as? [String: Any]
    )
    let generationConfigJSON = try #require(jsonObject["generationConfig"] as? [String: Any])
    let transcriptionJSON = try #require(
      generationConfigJSON["audioTranscriptionConfig"] as? [String: Any]
    )
    #expect(emptyLanguages != nilLanguages)
    #expect(emptyVocabulary != nilVocabulary)
    #expect(Set([emptyLanguages, nilLanguages]).count == 2)
    #expect(transcriptionJSON["languageCodes"] == nil)
    #expect(transcriptionJSON["customVocabulary"] == nil)
    #expect(transcriptionJSON["mode"] as? String == "VERBATIM")
    #expect(transcriptionJSON["diarization"] as? Bool == true)
    #expect(transcriptionJSON["wordTimestamp"] as? Bool == true)
  }

  // MARK: - ModelContent & WordTimestamp Round-Trip

  @Test
  func `ModelContent encodes and round-trips AudioTranscriptionPart with 9-digit nanos`() throws {
    let part = AudioTranscriptionPart(
      AudioTranscription(
        text: "Hello world",
        speakerLabel: "Speaker 1",
        words: [
          WordInfo(word: "Hello", startOffset: 0.16, endOffset: 0.48),
          WordInfo(word: "world", startOffset: 0.5, endOffset: nil),
        ]
      ),
      isThought: false,
      thoughtSignature: "sig-123"
    )
    let content = ModelContent(role: "model", parts: [part])

    let encodedData = try encoder.encode(content)
    let decoded = try decoder.decode(ModelContent.self, from: encodedData)

    let json = try #require(String(data: encodedData, encoding: .utf8))
    #expect(json == """
    {
      "parts" : [
        {
          "audioTranscription" : {
            "speakerLabel" : "Speaker 1",
            "text" : "Hello world",
            "words" : [
              {
                "endOffset" : "0.480000000s",
                "startOffset" : "0.160000000s",
                "word" : "Hello"
              },
              {
                "startOffset" : "0.500000000s",
                "word" : "world"
              }
            ]
          },
          "thought" : false,
          "thoughtSignature" : "sig-123"
        }
      ],
      "role" : "model"
    }
    """)
    #expect(decoded.role == "model")
    #expect(decoded.parts.count == 1)
    let decodedPart = try #require(decoded.parts.first as? AudioTranscriptionPart)
    #expect(decodedPart.text == "Hello world")
    #expect(decodedPart.speakerLabel == "Speaker 1")
    #expect(decodedPart.thoughtSignature == "sig-123")
    #expect(decodedPart.isThought == false)
    #expect(decodedPart.words.count == 2)
    let firstStart = try #require(decodedPart.words[0].startOffset)
    let firstEnd = try #require(decodedPart.words[0].endOffset)
    let secondStart = try #require(decodedPart.words[1].startOffset)
    #expect(abs(firstStart - 0.16) < 1e-9)
    #expect(abs(firstEnd - 0.48) < 1e-9)
    #expect(abs(secondStart - 0.5) < 1e-9)
    #expect(decodedPart.words[1].endOffset == nil)
  }

  @Test
  func `ModelContent omits empty words array when encoding diarization-only AudioTranscriptionPart`(
  ) throws {
    let part = AudioTranscriptionPart(text: "Hello there", speakerLabel: "Speaker 1")
    let content = ModelContent(role: "model", parts: [part])

    let encodedData = try encoder.encode(content)
    let decoded = try decoder.decode(ModelContent.self, from: encodedData)

    let json = try #require(String(data: encodedData, encoding: .utf8))
    #expect(json == """
    {
      "parts" : [
        {
          "audioTranscription" : {
            "speakerLabel" : "Speaker 1",
            "text" : "Hello there"
          }
        }
      ],
      "role" : "model"
    }
    """)
    let decodedPart = try #require(decoded.parts.first as? AudioTranscriptionPart)
    #expect(decodedPart == part)
    #expect(decodedPart.words.isEmpty)
  }

  @Test
  func `WordTimestamp omits out-of-range offsets on wire and tolerates malformed offsets`() throws {
    let invalidOffsetsPart = AudioTranscriptionPart(
      text: "bounds",
      words: [
        WordTimestamp(word: "maxInt64", startOffset: Double(Int64.max), endOffset: .infinity),
        WordTimestamp(
          word: "overCeiling",
          startOffset: Double(ProtoDuration.maxSeconds) + 1.0,
          endOffset: -0.5
        ),
        WordTimestamp(word: "nan", startOffset: .nan, endOffset: -.infinity),
        WordTimestamp(word: "atCeiling", startOffset: Double(ProtoDuration.maxSeconds)),
      ]
    )
    let malformedJSON = """
    {
      "audioTranscription": {
        "text": "hello",
        "words": [
          { "word": "hello", "startOffset": "not-a-duration", "endOffset": 42 },
          { "startOffset": "0.160s" }
        ]
      }
    }
    """

    let encodedData = try encoder.encode(ModelContent(role: "model", parts: [invalidOffsetsPart]))
    let decodedMalformed = try decoder.decode(ModelContent.self, from: Data("""
    { "role": "model", "parts": [\(malformedJSON)] }
    """.utf8))

    let encodedJSON = try #require(String(data: encodedData, encoding: .utf8))
    #expect(encodedJSON == """
    {
      "parts" : [
        {
          "audioTranscription" : {
            "text" : "bounds",
            "words" : [
              {
                "word" : "maxInt64"
              },
              {
                "word" : "overCeiling"
              },
              {
                "word" : "nan"
              },
              {
                "startOffset" : "315576000000.000000000s",
                "word" : "atCeiling"
              }
            ]
          }
        }
      ],
      "role" : "model"
    }
    """)
    let part = try #require(decodedMalformed.parts.first as? AudioTranscriptionPart)
    #expect(part.words.count == 2)
    #expect(part.words[0] == WordTimestamp(word: "hello", startOffset: nil, endOffset: nil))
    #expect(part.words[1].word == "")
    let secondStart = try #require(part.words[1].startOffset)
    #expect(abs(secondStart - 0.16) < 1e-9)
    #expect(part.words[1].endOffset == nil)
  }

  @Test
  func `WordTimestamp round-trips direct Codable and supports Hashable`() throws {
    let original = WordTimestamp(word: "Firebase", startOffset: 1.25, endOffset: 2.5)
    let different = WordTimestamp(word: "AI", startOffset: 2.5, endOffset: 3.0)

    let data = try encoder.encode(original)
    let decoded = try decoder.decode(WordTimestamp.self, from: data)

    #expect(decoded == original)
    #expect(Set([original, decoded, different]).count == 2)
  }

  // MARK: - TranslationConfig

  @Test
  func `TranslationConfig constructs with blank targetLanguageCode without throwing`() {
    let blank = TranslationConfig(targetLanguageCode: "")
    let whitespace = TranslationConfig(targetLanguageCode: "   ", echoTargetLanguage: true)
    let equalBlank = TranslationConfig(targetLanguageCode: "")

    #expect(blank == equalBlank)
    #expect(blank != whitespace)
    #expect(Set([blank, equalBlank, whitespace]).count == 2)
  }
}
