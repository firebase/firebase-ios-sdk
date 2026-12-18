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

import Foundation

/// Configuration options for live content generation.
@available(watchOS, unavailable)
public struct LiveGenerationConfig: Sendable {
  let bidiGenerationConfig: BidiGenerationConfig
  let inputAudioTranscription: BidiAudioTranscriptionConfig?
  let outputAudioTranscription: BidiAudioTranscriptionConfig?
  let contextWindowCompression: BidiContextWindowCompressionConfig?
  let realtimeInputConfig: BidiRealtimeInputConfig?

  /// Creates a new ``LiveGenerationConfig`` value.
  ///
  /// See the
  /// [Configure model
  /// parameters](https://firebase.google.com/docs/ai-logic/model-parameters#config-gemini-live-api)
  /// guide for more details.
  ///
  /// - Parameters:
  ///   - maxOutputTokens: Maximum number of tokens that can be generated in the response. See
  ///     [configure model
  ///     parameters](https://firebase.google.com/docs/ai-logic/model-parameters#config-gemini-live-api).
  ///   - responseModalities: The data types (modalities) that may be returned in model responses.
  ///
  ///     See the [configure model parameters
  ///     documentation](https://firebase.google.com/docs/ai-logic/model-parameters#parameters-descriptions-gemini)
  ///     for more details.
  ///
  ///     > Warning: Specifying response modalities is a **Public Preview** feature, which means
  ///     > that it is not subject to any SLA or deprecation policy and could change in
  ///     > backwards-incompatible ways.
  ///   - speech: Controls the voice of the model, when streaming `audio` via
  ///     ``ResponseModality``.
  ///   - inputAudioTranscription: Configures (and enables) input transcriptions when streaming to
  ///     the model.
  ///
  ///     Input transcripts are the model's interpretation of audio data sent to it, and they are
  ///     populated in model responses via ``LiveServerContent/inputAudioTranscription``. When this
  ///     field is set to `nil`, input transcripts are not populated in model responses.
  ///   - outputAudioTranscription: Configures (and enables) output transcriptions when streaming to
  ///     the model.
  ///
  ///     Output transcripts are text representations of the audio the model is sending to the
  ///     client, and they are populated in model responses via
  ///     ``LiveServerContent/outputAudioTranscription``. When this
  ///     field is set to `nil`, output transcripts are not populated in model responses.
  ///
  ///     > Important: Transcripts are independent to the model turn. This means transcripts may
  ///     > come earlier or later than when the model sends the corresponding audio responses.
  ///   - contextWindowCompression: Enables context window compression to manage the model's
  ///     context window.
  ///
  ///     This mechanism prevents the context from exceeding a given length.
  ///   - realtimeInputConfig: Configures model input behavior when generating content via the
  ///     realtime supported methods
  @available(
    *,
    deprecated,
    message: "candidateCount, temperature, topP, topK, presencePenalty, and frequencyPenalty are unsupported in Gemini 3.x and later models."
  )
  public init(temperature: Float? = nil, topP: Float? = nil, topK: Int? = nil,
              candidateCount: Int? = nil, maxOutputTokens: Int? = nil,
              presencePenalty: Float? = nil, frequencyPenalty: Float? = nil,
              responseModalities: [ResponseModality]? = nil,
              speech: SpeechConfig? = nil,
              inputAudioTranscription: AudioTranscriptionConfig? = nil,
              outputAudioTranscription: AudioTranscriptionConfig? = nil,
              contextWindowCompression: ContextWindowCompressionConfig? = nil,
              realtimeInputConfig: RealtimeInputConfig? = nil) {
    self.init(
      BidiGenerationConfig(
        temperature: temperature,
        topP: topP,
        topK: topK,
        candidateCount: candidateCount,
        maxOutputTokens: maxOutputTokens,
        presencePenalty: presencePenalty,
        frequencyPenalty: frequencyPenalty,
        responseModalities: responseModalities,
        speechConfig: speech?.speechConfig,
        thinkingConfig: nil,
        translationConfig: nil
      ),
      inputAudioTranscription: inputAudioTranscription?.bidiAudioTranscriptionConfig,
      outputAudioTranscription: outputAudioTranscription?.bidiAudioTranscriptionConfig,
      contextWindowCompression: contextWindowCompression?.bidiContextWindowCompressionConfig,
      realtimeInputConfig: realtimeInputConfig?.bidiRealtimeInputConfig
    )
  }

  /// Creates a new `LiveGenerationConfig` value.
  ///
  /// See the
  /// [Configure model
  /// parameters](https://firebase.google.com/docs/ai-logic/model-parameters#config-gemini-live-api)
  /// guide for more details.
  ///
  /// - Parameters:
  ///
  ///   - maxOutputTokens: Maximum number of tokens that can be generated in the response.
  ///     See [configure model
  ///     parameters](https://firebase.google.com/docs/ai-logic/model-parameters#config-gemini-live-api).
  ///
  ///   - responseModalities: The data types (modalities) that may be returned in model responses.
  ///     See [configure model parameters](https://firebase.google.com/docs/ai-logic/model-parameters#parameters-descriptions-gemini).
  ///
  ///     > Warning: Specifying response modalities is a **Public Preview** feature, which means
  ///     > that it is not subject to any SLA or deprecation policy and could change in
  ///     > backwards-incompatible ways.
  ///   - speech: Controls the voice of the model, when streaming `audio` via
  ///     ``ResponseModality``.
  ///   - inputAudioTranscription: Configures (and enables) input transcriptions when streaming to
  ///     the model.
  ///
  ///     Input transcripts are the model's interpretation of audio data sent to it, and they are
  ///     populated in model responses via ``LiveServerContent/inputAudioTranscription`` (with
  ///     optional interim updates via ``LiveServerContent/interimInputAudioTranscription``). When
  ///     this field is set to `nil`, input transcripts are not populated in model responses.
  ///     Unary-only options (`diarization` and `wordTimestamp`) on ``AudioTranscriptionConfig``
  ///     are omitted from Live setup messages.
  ///   - outputAudioTranscription: Configures (and enables) output transcriptions when streaming to
  ///     the model.
  ///
  ///     Output transcripts are text representations of the audio the model is sending to the
  ///     client, and they are populated in model responses via
  ///     ``LiveServerContent/outputAudioTranscription``. When this field is set to `nil`, output
  ///     transcripts are not populated in model responses. Unary-only options (`diarization` and
  ///     `wordTimestamp`) on ``AudioTranscriptionConfig`` are omitted from Live setup messages.
  ///
  ///     > Important: Transcripts are independent to the model turn. This means transcripts may
  ///     > come earlier or later than when the model sends the corresponding audio responses.
  ///   - contextWindowCompression: Enables context window compression to manage the model's
  ///     context window.
  ///
  ///     This mechanism prevents the context from exceeding a given length.
  ///   - realtimeInputConfig: Configures model input behavior when generating content via the
  ///     realtime supported methods
  ///   - thinkingConfig: **[Public Preview]** Configures the "thinking" behavior of compatible Live
  ///     API models.
  ///
  ///     > Warning: Configuring `thinkingConfig` in the Live API is a **Public Preview** feature,
  ///     > which means that it is not subject to any SLA or deprecation policy and could change in
  ///     > backwards-incompatible ways.
  ///
  ///     > Important: Support for `thinkingConfig` depends on the Live API model, response
  ///     > modalities, and backend location. Compatible models may require specific response
  ///     > modalities and thinking levels, while models without extended thinking reject
  ///     > `thinkingConfig`; unsupported configurations or locations close the session. See the
  ///     > [Live API docs](https://firebase.google.com/docs/ai-logic/live-api#supported-models),
  ///     > [thinking docs](https://firebase.google.com/docs/ai-logic/thinking), and
  ///     > [locations docs](https://firebase.google.com/docs/ai-logic/locations) for details.
  ///   - translationConfig: **[Public Preview]** Configures real-time speech-to-speech translation;
  ///     see ``TranslationConfig`` for more details.
  ///
  ///     > Warning: Speech-to-speech translation is a **Public Preview** feature, which means that
  ///     > it is not subject to any SLA or deprecation policy and could change in
  ///     > backwards-incompatible ways.
  ///
  ///     > Important: Speech-to-speech translation requires ``ResponseModality/audio`` in
  ///     > `responseModalities`, is required by Live translation models on the Agent Platform
  ///     > Gemini API, and requires a supported Live translation model and backend location (such
  /// as
  ///     > `"global"` on the Agent Platform Gemini API). Omitting `translationConfig` when required
  ///     > or using unsupported modalities or locations closes the session. See the
  ///     > [Live API docs](https://firebase.google.com/docs/ai-logic/live-api#supported-models)
  ///     > and [locations docs](https://firebase.google.com/docs/ai-logic/locations) for details.
  public init(maxOutputTokens: Int? = nil,
              responseModalities: [ResponseModality]? = nil,
              speech: SpeechConfig? = nil,
              inputAudioTranscription: AudioTranscriptionConfig? = nil,
              outputAudioTranscription: AudioTranscriptionConfig? = nil,
              contextWindowCompression: ContextWindowCompressionConfig? = nil,
              realtimeInputConfig: RealtimeInputConfig? = nil,
              thinkingConfig: ThinkingConfig? = nil,
              translationConfig: TranslationConfig? = nil) {
    self.init(
      BidiGenerationConfig(
        temperature: nil,
        topP: nil,
        topK: nil,
        candidateCount: nil,
        maxOutputTokens: maxOutputTokens,
        presencePenalty: nil,
        frequencyPenalty: nil,
        responseModalities: responseModalities,
        speechConfig: speech?.speechConfig,
        thinkingConfig: thinkingConfig,
        translationConfig: translationConfig?.bidiTranslationConfig
      ),
      inputAudioTranscription: inputAudioTranscription?.bidiAudioTranscriptionConfig,
      outputAudioTranscription: outputAudioTranscription?.bidiAudioTranscriptionConfig,
      contextWindowCompression: contextWindowCompression?.bidiContextWindowCompressionConfig,
      realtimeInputConfig: realtimeInputConfig?.bidiRealtimeInputConfig
    )
  }

  init(_ bidiGenerationConfig: BidiGenerationConfig,
       inputAudioTranscription: BidiAudioTranscriptionConfig? = nil,
       outputAudioTranscription: BidiAudioTranscriptionConfig? = nil,
       contextWindowCompression: BidiContextWindowCompressionConfig? = nil,
       realtimeInputConfig: BidiRealtimeInputConfig? = nil) {
    self.bidiGenerationConfig = bidiGenerationConfig
    self.inputAudioTranscription = inputAudioTranscription
    self.outputAudioTranscription = outputAudioTranscription
    self.contextWindowCompression = contextWindowCompression
    self.realtimeInputConfig = realtimeInputConfig
  }
}
