// Copyright 2024 Google LLC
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

struct InlineData: Codable, Equatable, Sendable {
  let mimeType: String
  let data: Data

  init(data: Data, mimeType: String) {
    self.data = data
    self.mimeType = mimeType
  }
}

struct FileData: Codable, Equatable, Sendable {
  let fileURI: String
  let mimeType: String

  init(fileURI: String, mimeType: String) {
    self.fileURI = fileURI
    self.mimeType = mimeType
  }

  enum CodingKeys: String, CodingKey {
    case fileURI = "fileUri"
    case mimeType
  }
}

struct FunctionCall: Equatable, Sendable {
  let name: String
  let args: JSONObject
  let id: String?

  init(name: String, args: JSONObject, id: String?) {
    self.name = name
    self.args = args
    self.id = id
  }
}

struct FunctionResponse: Codable, Equatable, Sendable {
  /// Wire representation of ``FunctionResponseScheduling`` available on all platforms including
  /// `watchOS`.
  enum Scheduling: String, Encodable, Sendable {
    case silent = "SILENT"
    case whenIdle = "WHEN_IDLE"
    case interrupt = "INTERRUPT"
  }

  let name: String
  let response: JSONObject
  let id: String?
  let scheduling: Scheduling?

  private enum CodingKeys: String, CodingKey {
    case name
    case response
    case id
    case scheduling
  }

  init(name: String, response: JSONObject, id: String? = nil, scheduling: Scheduling? = nil) {
    self.name = name
    self.response = response
    self.id = id
    self.scheduling = scheduling
  }

  init(from decoder: any Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    name = try container.decode(String.self, forKey: .name)
    response = try container.decode(JSONObject.self, forKey: .response)
    id = try container.decodeIfPresent(String.self, forKey: .id)
    let rawScheduling = try container.decodeIfPresent(String.self, forKey: .scheduling)
    scheduling = rawScheduling.flatMap(Scheduling.init(rawValue:))
  }
}

struct ExecutableCode: Codable, Equatable, Sendable {
  struct Language: CodableProtoEnum, Sendable, Equatable {
    enum Kind: String {
      case unspecified = "LANGUAGE_UNSPECIFIED"
      case python = "PYTHON"
    }

    let rawValue: String

    static let unrecognizedValueMessageCode =
      AILog.MessageCode.executableCodeUnrecognizedLanguage
  }

  let language: Language?
  let code: String?

  init(language: Language, code: String) {
    self.language = language
    self.code = code
  }
}

struct CodeExecutionResult: Codable, Equatable, Sendable {
  struct Outcome: CodableProtoEnum, Sendable, Equatable {
    enum Kind: String {
      case unspecified = "OUTCOME_UNSPECIFIED"
      case ok = "OUTCOME_OK"
      case failed = "OUTCOME_FAILED"
      case deadlineExceeded = "OUTCOME_DEADLINE_EXCEEDED"
    }

    let rawValue: String

    static let unrecognizedValueMessageCode =
      AILog.MessageCode.codeExecutionResultUnrecognizedOutcome
  }

  let outcome: Outcome?
  let output: String?

  init(outcome: Outcome, output: String) {
    self.outcome = outcome
    self.output = output
  }
}

/// Wire representation of a single transcribed word and its timing offsets.
struct WordInfo: Codable, Sendable, Equatable, Hashable {
  /// The transcribed word text.
  let word: String

  /// The start offset of the word in seconds, if provided.
  let startOffset: TimeInterval?

  /// The end offset of the word in seconds, if provided.
  let endOffset: TimeInterval?

  private enum CodingKeys: String, CodingKey {
    case word
    case startOffset
    case endOffset
  }

  /// Creates a wire representation of a word timing entry.
  init(word: String, startOffset: TimeInterval? = nil, endOffset: TimeInterval? = nil) {
    self.word = word
    self.startOffset = startOffset
    self.endOffset = endOffset
  }

  init(from decoder: any Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    word = try container.decodeIfPresent(String.self, forKey: .word) ?? ""
    startOffset = (try? container.decodeIfPresent(ProtoDuration.self, forKey: .startOffset))?
      .timeInterval
    endOffset = (try? container.decodeIfPresent(ProtoDuration.self, forKey: .endOffset))?
      .timeInterval
  }

  func encode(to encoder: any Encoder) throws {
    var container = encoder.container(keyedBy: CodingKeys.self)
    try container.encode(word, forKey: .word)
    try container.encodeIfPresent(
      startOffset.flatMap(ProtoDuration.encodedString(from:)),
      forKey: .startOffset
    )
    try container.encodeIfPresent(
      endOffset.flatMap(ProtoDuration.encodedString(from:)),
      forKey: .endOffset
    )
  }
}

/// Wire representation of a structured unary audio transcription part.
struct AudioTranscription: Codable, Sendable, Equatable, Hashable {
  /// The transcribed text for this segment.
  let text: String

  /// The speaker label assigned to this segment, if diarization was enabled.
  let speakerLabel: String?

  /// Per-word timing metadata for this segment.
  let words: [WordInfo]

  private enum CodingKeys: String, CodingKey {
    case text
    case speakerLabel
    case words
  }

  /// Creates a wire representation of a structured audio transcription segment.
  init(text: String, speakerLabel: String? = nil, words: [WordInfo] = []) {
    self.text = text
    self.speakerLabel = speakerLabel
    self.words = words
  }

  init(from decoder: any Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    text = try container.decodeIfPresent(String.self, forKey: .text) ?? ""
    speakerLabel = try container.decodeIfPresent(String.self, forKey: .speakerLabel)
    words = try container.decodeIfPresent([WordInfo].self, forKey: .words) ?? []
  }

  func encode(to encoder: any Encoder) throws {
    var container = encoder.container(keyedBy: CodingKeys.self)
    try container.encode(text, forKey: .text)
    try container.encodeIfPresent(speakerLabel, forKey: .speakerLabel)
    if !words.isEmpty {
      try container.encode(words, forKey: .words)
    }
  }
}

struct ErrorPart: Part, Error {
  let error: Error

  let isThought = false
  let thoughtSignature: String? = nil

  init(_ error: Error) {
    self.error = error
  }
}

// MARK: - Codable Conformances

extension FunctionCall: Codable {
  init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    name = try container.decode(String.self, forKey: .name)
    if let args = try container.decodeIfPresent(JSONObject.self, forKey: .args) {
      self.args = args
    } else {
      args = JSONObject()
    }
    id = try container.decodeIfPresent(String.self, forKey: .id)
  }
}

extension ErrorPart: Codable {
  init(from decoder: any Decoder) throws {
    throw DecodingError.dataCorrupted(DecodingError.Context(
      codingPath: decoder.codingPath,
      debugDescription: "Decoding an ErrorPart is not supported."
    ))
  }

  func encode(to encoder: any Encoder) throws {
    throw EncodingError.invalidValue(self, EncodingError.Context(
      codingPath: encoder.codingPath,
      debugDescription: "Cannot encode a part that failed to convert: \(error)"
    ))
  }
}

// MARK: - Equatable Conformances

extension ErrorPart: Equatable {
  static func == (lhs: ErrorPart, rhs: ErrorPart) -> Bool {
    // `Error` is not `Equatable`; compare descriptions so that comparing `ModelContent` values
    // that contain an `ErrorPart` does not trap.
    return String(reflecting: lhs.error) == String(reflecting: rhs.error)
  }
}
