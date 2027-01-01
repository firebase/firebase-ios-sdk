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

/// Wire representation of audio transcription configuration for unary generation requests.
struct ProtoAudioTranscriptionConfig: Encodable, Sendable, Equatable {
  /// Wire representation of ``TranscriptionMode`` available on all platforms including `watchOS`.
  enum Mode: String, Encodable, Sendable {
    case verbatim = "VERBATIM"
    case smart = "SMART"
  }

  /// BCP-47 language codes to guide transcription, omitted when `nil` or empty.
  let languageCodes: [String]?

  /// Custom vocabulary terms to bias recognition, omitted when `nil` or empty.
  let customVocabulary: [String]?

  /// Wire value for the transcription mode (`"VERBATIM"` or `"SMART"`).
  let mode: Mode?

  /// Whether to label distinct speakers in the transcription.
  let diarization: Bool?

  /// Whether to include per-word timing offsets in the transcription.
  let wordTimestamp: Bool?
}
