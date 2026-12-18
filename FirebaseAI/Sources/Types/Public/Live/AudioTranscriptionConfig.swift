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

/// **[Public Preview]** The transcription style used when transcribing audio.
///
/// > Warning: Audio transcription options are a **Public Preview** feature, which means that they
/// > are not subject to any SLA or deprecation policy and could change in backwards-incompatible
/// > ways.
///
/// Pass a `TranscriptionMode` to ``AudioTranscriptionConfig`` to choose between literal
/// speech-to-text transcription (``verbatim``) and cleaned-up transcription (``smart``).
public struct TranscriptionMode: InternalEncodableProtoEnum, Hashable, Sendable {
  enum Kind: String {
    case verbatim = "VERBATIM"
    case smart = "SMART"
  }

  /// Transcribes spoken audio word-for-word, preserving filler words and phrasing.
  public static let verbatim = TranscriptionMode(kind: .verbatim)

  /// Produces a cleaned-up transcript with improved readability and formatting.
  ///
  /// > Important: `smart` mode is incompatible with `diarization` and `wordTimestamp` in
  /// > ``AudioTranscriptionConfig``; combining them results in a server error.
  public static let smart = TranscriptionMode(kind: .smart)

  /// The raw protobuf enum string value.
  let rawValue: String
}

/// Configuration options for audio transcriptions in unary ``GenerationConfig`` requests and
/// Gemini Live API sessions.
///
/// Providing an empty `AudioTranscriptionConfig()` enables audio transcription with server
/// defaults. Additional configuration options (language hints, custom vocabulary, transcription
/// mode, speaker diarization, and word timestamps) are in **Public Preview**.
///
/// > Warning: Configuring options on `AudioTranscriptionConfig` (including `languageCodes`,
/// > `customVocabulary`, `mode`, `diarization`, and `wordTimestamp`) is a **Public Preview**
/// > feature, which means that it is not subject to any SLA or deprecation policy and could change
/// > in backwards-incompatible ways.
///
/// > Important: `diarization` and `wordTimestamp` apply only to unary audio transcription via
/// > ``GenerationConfig`` and are incompatible with ``TranscriptionMode/smart`` (combining them
/// > results in a server error). When passed to ``LiveGenerationConfig``, `diarization` and
/// > `wordTimestamp` are omitted from Live setup messages. Support also depends on the model and
/// > backend location (Live audio transcription models require supported locations such as
/// > `"global"` on the Agent Platform Gemini API, whereas unary transcription models support
/// > regional and global locations); see the
/// > [Live API docs](https://firebase.google.com/docs/ai-logic/live-api#supported-models) and
/// > [locations docs](https://firebase.google.com/docs/ai-logic/locations) for details.
public struct AudioTranscriptionConfig: Sendable, Equatable, Hashable {
  let languageCodes: [String]?
  let customVocabulary: [String]?
  let mode: TranscriptionMode?
  let diarization: Bool?
  let wordTimestamp: Bool?

  /// Creates a new `AudioTranscriptionConfig` value.
  ///
  /// Calling `AudioTranscriptionConfig()` with all default `nil` arguments enables audio
  /// transcription using server defaults.
  ///
  /// > Warning: Passing non-`nil` arguments to `AudioTranscriptionConfig` is a **Public Preview**
  /// > feature, which means that it is not subject to any SLA or deprecation policy and could
  /// change
  /// > in backwards-incompatible ways.
  ///
  /// - Parameters:
  ///   - languageCodes: Optional BCP-47 language codes (for example, `["en-US"]`) to guide audio
  ///     transcription. Empty arrays are omitted from requests.
  ///   - customVocabulary: Optional domain-specific words, names, or phrases to bias recognition
  ///     toward. Empty arrays are omitted from requests.
  ///   - mode: Optional ``TranscriptionMode`` controlling literal (``TranscriptionMode/verbatim``)
  ///     versus cleaned-up (``TranscriptionMode/smart``) transcription.
  ///   - diarization: Whether to label distinct speakers in unary audio transcription responses.
  ///     Unary-only (omitted in Live API sessions) and incompatible with
  ///     ``TranscriptionMode/smart``.
  ///   - wordTimestamp: Whether to include per-word timing offsets in unary audio transcription
  ///     responses. Unary-only (omitted in Live API sessions) and incompatible with
  ///     ``TranscriptionMode/smart``.
  public init(languageCodes: [String]? = nil,
              customVocabulary: [String]? = nil,
              mode: TranscriptionMode? = nil,
              diarization: Bool? = nil,
              wordTimestamp: Bool? = nil) {
    self.languageCodes = languageCodes
    self.customVocabulary = customVocabulary
    self.mode = mode
    self.diarization = diarization
    self.wordTimestamp = wordTimestamp
  }

  var protoAudioTranscriptionConfig: ProtoAudioTranscriptionConfig {
    ProtoAudioTranscriptionConfig(
      languageCodes: languageCodes.flatMap { $0.isEmpty ? nil : $0 },
      customVocabulary: customVocabulary.flatMap { $0.isEmpty ? nil : $0 },
      mode: mode?.wireValue,
      diarization: diarization,
      wordTimestamp: wordTimestamp
    )
  }
}

@available(watchOS, unavailable)
extension AudioTranscriptionConfig {
  var bidiAudioTranscriptionConfig: BidiAudioTranscriptionConfig {
    BidiAudioTranscriptionConfig(
      languageCodes: languageCodes.flatMap { $0.isEmpty ? nil : $0 },
      customVocabulary: customVocabulary.flatMap { $0.isEmpty ? nil : $0 },
      mode: mode?.wireValue
    )
  }
}
