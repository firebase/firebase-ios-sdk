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

/// **[Public Preview]** Configuration options for speech-to-speech translation in the Gemini Live
/// API.
///
/// > Warning: Speech-to-speech translation is a **Public Preview** feature, which means that it is
/// > not subject to any SLA or deprecation policy and could change in backwards-incompatible ways.
///
/// Pass a `TranslationConfig` to
/// ``LiveGenerationConfig/init(maxOutputTokens:responseModalities:speech:inputAudioTranscription:outputAudioTranscription:contextWindowCompression:realtimeInputConfig:thinkingConfig:translationConfig:)``
/// to configure real-time speech-to-speech translation.
///
/// > Important: Speech-to-speech translation requires ``ResponseModality/audio`` in
/// > `responseModalities`, is required by Live translation models on the Agent Platform Gemini API,
/// > and requires a supported Live translation model and backend location (such as `"global"` on
/// > the Agent Platform Gemini API). Omitting `translationConfig` when required or using
/// > unsupported modalities or locations closes the session. See the
/// > [Live API docs](https://firebase.google.com/docs/ai-logic/live-api#supported-models) and
/// > [locations docs](https://firebase.google.com/docs/ai-logic/locations) for details.
public struct TranslationConfig: Sendable, Equatable, Hashable {
  /// The target language as a BCP-47 language code (for example, `"es"`, `"pl"`, or `"pt-BR"`).
  let targetLanguageCode: String

  /// Whether to echo input audio that is already in the target language.
  let echoTargetLanguage: Bool?

  /// **[Public Preview]** Creates a new `TranslationConfig` value.
  ///
  /// > Warning: Speech-to-speech translation is a **Public Preview** feature, which means that it
  /// > is not subject to any SLA or deprecation policy and could change in backwards-incompatible
  /// > ways.
  ///
  /// - Parameters:
  ///   - targetLanguageCode: The target language as a BCP-47 language code (for example, `"es"`,
  ///     `"pl"`, or `"pt-BR"`). Validated by the server.
  ///   - echoTargetLanguage: Whether to echo input audio that is already in the target language, or
  ///     `nil` to omit this option and use the server default.
  public init(targetLanguageCode: String, echoTargetLanguage: Bool? = nil) {
    self.targetLanguageCode = targetLanguageCode
    self.echoTargetLanguage = echoTargetLanguage
  }
}

@available(watchOS, unavailable)
extension TranslationConfig {
  /// Converts this configuration into its Live API wire representation.
  var bidiTranslationConfig: BidiTranslationConfig {
    BidiTranslationConfig(
      targetLanguageCode: targetLanguageCode,
      echoTargetLanguage: echoTargetLanguage
    )
  }
}
