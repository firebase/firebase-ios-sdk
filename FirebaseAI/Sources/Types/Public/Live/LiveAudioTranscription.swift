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

/// Text transcription of some audio form during a live interaction with the model.
@available(watchOS, unavailable)
public struct LiveAudioTranscription: Sendable {
  let transcript: BidiGenerateContentTranscription
  /// Text representing the model's interpretation of what the audio said.
  public var text: String? { transcript.text }

  /// **[Public Preview]** The BCP-47 language code detected for the transcribed audio, if reported
  /// by the server.
  ///
  /// > Warning: `languageCode` is a **Public Preview** feature, which means that it is not subject
  /// > to any SLA or deprecation policy and could change in backwards-incompatible ways.
  public var languageCode: String? { transcript.languageCode }

  init(_ transcript: BidiGenerateContentTranscription) {
    self.transcript = transcript
  }
}
