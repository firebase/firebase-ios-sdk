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

/// A discrete piece of data in a media format interpretable by an AI model.
///
/// Within a single value of ``Part``, different data types may not mix.
public protocol Part: PartsRepresentable, Codable, Sendable, Equatable {
  /// Indicates whether this `Part` is a summary of the model's internal thinking process.
  ///
  /// When `includeThoughts` is set to `true` in ``ThinkingConfig``, the model may return one or
  /// more "thought" parts that provide insight into how it reasoned through the prompt to arrive
  /// at the final answer. These parts will have `isThought` set to `true`.
  var isThought: Bool { get }
}

/// A text part containing a string value.
public struct TextPart: Part {
  /// Text value.
  public let text: String

  /// Optional speech metadata configuring the speaker and delivery style for speech synthesis.
  let speechMetadata: SpeechMetadata?

  public var isThought: Bool { _isThought ?? false }

  let thoughtSignature: String?

  let _isThought: Bool?

  /// Creates a text part with a string value.
  ///
  /// - Parameter text: The text string. For speech generation, this represents the verbatim
  ///   transcript to be synthesized.
  public init(_ text: String) {
    self.init(text, speechMetadata: nil, isThought: nil, thoughtSignature: nil)
  }

  /// **[Public Preview]** Creates a text part with a string value and optional speech metadata.
  ///
  /// > Warning: The `speechMetadata` parameter is in public preview and may be subject to change.
  ///
  /// When using a Gemini text-to-speech model, `speechMetadata` controls the delivery style of
  /// this turn and, in multi-speaker requests, which speaker voices it.
  ///
  /// > Important: When using a multi-speaker configuration, `speechMetadata` with a matching
  /// > `speaker` is required on every ``TextPart``. Omitting `speaker` in a multi-speaker request
  /// > causes the request to fail.
  ///
  /// For more details, see the
  /// [Text-to-speech guide](https://firebase.google.com/docs/ai-logic/generate-speech).
  ///
  /// - Parameters:
  ///   - text: The text string. For speech generation, this represents the verbatim transcript
  ///     to be synthesized.
  ///   - speechMetadata: Optional ``SpeechMetadata`` configuring the speaker and delivery style for
  ///     text-to-speech generation. Defaults to `nil`.
  public init(_ text: String, speechMetadata: SpeechMetadata? = nil) {
    self.init(text, speechMetadata: speechMetadata, isThought: nil, thoughtSignature: nil)
  }

  init(_ text: String, speechMetadata: SpeechMetadata? = nil, isThought: Bool?,
       thoughtSignature: String?) {
    self.text = text
    self.speechMetadata = speechMetadata
    _isThought = isThought
    self.thoughtSignature = thoughtSignature
  }
}

/// A data part that is provided inline in requests.
///
/// Data provided as an inline data part is encoded as base64 and included directly (inline) in the
/// request. For large files, see ``FileDataPart`` which references content by URI instead of
/// including the data in the request.
///
/// > Important: Only small files can be sent as inline data because of limits on total request
/// sizes;
///  see [input files and requirements
///  ](https://firebase.google.com/docs/ai-logic/input-file-requirements#provide-file-as-inline-data)
///  for more details and size limits.
public struct InlineDataPart: Part {
  let inlineData: InlineData
  let _isThought: Bool?

  /// The data provided in the inline data part.
  public var data: Data { inlineData.data }

  /// The IANA standard MIME type of the data.
  public var mimeType: String { inlineData.mimeType }

  public var isThought: Bool { _isThought ?? false }

  let thoughtSignature: String?

  /// Creates an inline data part from data and a MIME type.
  ///
  /// > Important: Supported input types depend on the model on the model being used; see [input
  ///  files and requirements](https://firebase.google.com/docs/ai-logic/input-file-requirements)
  ///  for more details.
  ///
  /// - Parameters:
  ///   - data: The data representation of an image, video, audio or document; see [input files and
  ///     requirements](https://firebase.google.com/docs/ai-logic/input-file-requirements) for
  ///     supported media types.
  ///   - mimeType: The IANA standard MIME type of the data, for example, `"image/jpeg"` or
  ///     `"video/mp4"`; see [input files and
  ///     requirements](https://firebase.google.com/docs/ai-logic/input-file-requirements) for
  ///     supported values.
  public init(data: Data, mimeType: String) {
    self.init(InlineData(data: data, mimeType: mimeType), isThought: nil, thoughtSignature: nil)
  }

  init(_ inlineData: InlineData, isThought: Bool?, thoughtSignature: String?) {
    self.inlineData = inlineData
    _isThought = isThought
    self.thoughtSignature = thoughtSignature
  }
}

/// File data stored in Cloud Storage for Firebase, referenced by URI.
public struct FileDataPart: Part {
  let fileData: FileData
  let _isThought: Bool?
  let thoughtSignature: String?

  public var uri: String { fileData.fileURI }
  public var mimeType: String { fileData.mimeType }
  public var isThought: Bool { _isThought ?? false }

  /// Constructs a new file data part.
  ///
  /// - Parameters:
  ///   - uri: The `"gs://"`-prefixed URI of the file in Cloud Storage for Firebase, for example,
  ///     `"gs://bucket-name/path/image.jpg"`.
  ///   - mimeType: The IANA standard MIME type of the uploaded file, for example, `"image/jpeg"`
  ///     or `"video/mp4"`; see [supported input files and
  ///     requirements](https://firebase.google.com/docs/ai-logic/input-file-requirements) for
  ///     supported values.
  public init(uri: String, mimeType: String) {
    self.init(FileData(fileURI: uri, mimeType: mimeType), isThought: nil, thoughtSignature: nil)
  }

  init(_ fileData: FileData, isThought: Bool?, thoughtSignature: String?) {
    self.fileData = fileData
    _isThought = isThought
    self.thoughtSignature = thoughtSignature
  }
}

/// A predicted function call returned from the model.
public struct FunctionCallPart: Part {
  let functionCall: FunctionCall
  let _isThought: Bool?
  let thoughtSignature: String?

  /// The name of the function to call.
  public var name: String { functionCall.name }

  /// The function parameters and values.
  public var args: JSONObject { functionCall.args }

  public var isThought: Bool { _isThought ?? false }

  /// Unique id of the function call.
  ///
  /// If present, the returned ``FunctionResponsePart`` should have a matching `functionId` field.
  public var functionId: String? { functionCall.id }

  /// Constructs a new function call part.
  ///
  /// > Note: A `FunctionCallPart` is typically received from the model, rather than created
  /// manually.
  ///
  /// - Parameters:
  ///   - name: The name of the function to call.
  ///   - args: The function parameters and values.
  public init(name: String, args: JSONObject) {
    self.init(FunctionCall(name: name, args: args, id: nil), isThought: nil, thoughtSignature: nil)
  }

  /// Constructs a new function call part.
  ///
  /// > Note: A `FunctionCallPart` is typically received from the model, rather than created
  /// manually.
  ///
  /// - Parameters:
  ///   - name: The name of the function to call.
  ///   - args: The function parameters and values.
  ///   - id: Unique id of the function call. If present, the returned ``FunctionResponsePart``
  ///     should have a matching ``FunctionResponsePart/functionId`` field.
  public init(name: String, args: JSONObject, id: String? = nil) {
    self.init(FunctionCall(name: name, args: args, id: id), isThought: nil, thoughtSignature: nil)
  }

  init(_ functionCall: FunctionCall, isThought: Bool? = nil, thoughtSignature: String? = nil) {
    self.functionCall = functionCall
    _isThought = isThought
    self.thoughtSignature = thoughtSignature
  }
}

/// Result output from a function call.
///
/// Contains a string representing the `FunctionDeclaration.name` and a structured JSON object
/// containing any output from the function is used as context to the model. This should contain the
/// result of a ``FunctionCallPart`` made based on model prediction.
public struct FunctionResponsePart: Part {
  let functionResponse: FunctionResponse
  let _isThought: Bool?
  let thoughtSignature: String?

  /// Matching ``FunctionCallPart/functionId`` for a ``FunctionCallPart``, if one was provided.
  public var functionId: String? { functionResponse.id }

  /// The name of the function that was called.
  public var name: String { functionResponse.name }

  /// The function's response or return value.
  public var response: JSONObject { functionResponse.response }

  /// **[Public Preview]** Controls when the model incorporates this response in a Live API session,
  /// or `nil` if unset or unrecognized.
  ///
  /// > Warning: Scheduling function responses is a **Public Preview** feature, which means that it
  /// > is not subject to any SLA or deprecation policy and could change in backwards-incompatible
  /// > ways.
  ///
  /// This property applies only to ``LiveFunctionBehavior/nonBlocking`` function calls. When `nil`,
  /// the server defaults to ``FunctionResponseScheduling/whenIdle``.
  @available(watchOS, unavailable)
  public var scheduling: FunctionResponseScheduling? {
    functionResponse.scheduling.map(FunctionResponseScheduling.init(kind:))
  }

  public var isThought: Bool { _isThought ?? false }

  /// Constructs a new `FunctionResponse`.
  ///
  /// - Parameters:
  ///   - name: The name of the function that was called.
  ///   - response: The function's response.
  public init(name: String, response: JSONObject) {
    self.init(
      FunctionResponse(name: name, response: response), isThought: nil, thoughtSignature: nil
    )
  }

  /// Constructs a new `FunctionResponse`.
  ///
  /// - Parameters:
  ///   - name: The name of the function that was called.
  ///   - response: The function's response.
  ///   - functionId: Matching ``FunctionCallPart/functionId`` for a ``FunctionCallPart``, if one
  ///     was provided.
  public init(name: String, response: JSONObject, functionId: String? = nil) {
    self.init(
      FunctionResponse(name: name, response: response, id: functionId),
      isThought: nil,
      thoughtSignature: nil
    )
  }

  /// **[Public Preview]** Constructs a new `FunctionResponse` with optional Live API scheduling.
  ///
  /// > Warning: The `scheduling` parameter is a **Public Preview** feature, which means that it is
  /// > not subject to any SLA or deprecation policy and could change in backwards-incompatible
  /// > ways.
  ///
  /// `scheduling` applies only to ``LiveFunctionBehavior/nonBlocking`` function calls in a Live API
  /// session. When `nil`, `scheduling` is omitted from the request and the server defaults to
  /// ``FunctionResponseScheduling/whenIdle``. If set on a part passed to non-Live
  /// ``GenerativeModel`` requests, it is still encoded and may be rejected by non-Live endpoints.
  ///
  /// > Important: Some Live API models do not support explicit response scheduling and close the
  /// > session if a non-`nil` value is provided; see the
  /// > [Live API docs](https://firebase.google.com/docs/ai-logic/live-api#supported-models) for
  /// > model-specific requirements.
  ///
  /// - Parameters:
  ///   - name: The name of the function that was called.
  ///   - response: The function's response.
  ///   - functionId: Matching ``FunctionCallPart/functionId`` for a ``FunctionCallPart``, if one
  ///     was provided.
  ///   - scheduling: When the model should incorporate the response, or `nil` to omit it and use
  ///     the server default (``FunctionResponseScheduling/whenIdle``).
  @available(watchOS, unavailable)
  public init(name: String, response: JSONObject, functionId: String? = nil,
              scheduling: FunctionResponseScheduling?) {
    self.init(
      FunctionResponse(
        name: name,
        response: response,
        id: functionId,
        scheduling: scheduling.flatMap { FunctionResponse.Scheduling(rawValue: $0.rawValue) }
      ),
      isThought: nil,
      thoughtSignature: nil
    )
  }

  init(_ functionResponse: FunctionResponse, isThought: Bool?, thoughtSignature: String?) {
    self.functionResponse = functionResponse
    _isThought = isThought
    self.thoughtSignature = thoughtSignature
  }
}

/// A part containing code that was executed by the model.
public struct ExecutableCodePart: Part {
  /// The language of the code in an ``ExecutableCodePart``.
  public struct Language: Sendable, Equatable, CustomStringConvertible {
    let internalLanguage: ExecutableCode.Language

    /// The Python programming language.
    public static let python = ExecutableCodePart.Language(ExecutableCode.Language(kind: .python))

    public var description: String { internalLanguage.rawValue }

    init(_ language: ExecutableCode.Language) {
      internalLanguage = language
    }
  }

  let executableCode: ExecutableCode
  let _isThought: Bool?
  let thoughtSignature: String?

  /// The language of the code.
  public var language: ExecutableCodePart.Language {
    ExecutableCodePart.Language(
      // Fallback to "LANGUAGE_UNSPECIFIED" if the value is ever omitted by the backend; this should
      // never happen.
      AILog.safeUnwrap(
        executableCode.language, fallback: ExecutableCode.Language(kind: .unspecified)
      )
    )
  }

  /// The code that was executed.
  public var code: String {
    // Fallback to empty string if `code` is ever omitted by the backend; this should never happen.
    AILog.safeUnwrap(executableCode.code, fallback: "")
  }

  public var isThought: Bool { _isThought ?? false }

  public init(language: ExecutableCodePart.Language, code: String) {
    self.init(
      ExecutableCode(language: language.internalLanguage, code: code),
      isThought: nil,
      thoughtSignature: nil
    )
  }

  init(_ executableCode: ExecutableCode, isThought: Bool?, thoughtSignature: String?) {
    self.executableCode = executableCode
    _isThought = isThought
    self.thoughtSignature = thoughtSignature
  }
}

/// The result of executing code.
public struct CodeExecutionResultPart: Part {
  /// The outcome of a code execution.
  public struct Outcome: Sendable, Equatable, CustomStringConvertible {
    let internalOutcome: CodeExecutionResult.Outcome

    /// The code executed without errors.
    public static let ok = CodeExecutionResultPart.Outcome(CodeExecutionResult.Outcome(kind: .ok))

    /// The code failed to execute.
    public static let failed =
      CodeExecutionResultPart.Outcome(CodeExecutionResult.Outcome(kind: .failed))

    /// The code took too long to execute.
    public static let deadlineExceeded =
      CodeExecutionResultPart.Outcome(CodeExecutionResult.Outcome(kind: .deadlineExceeded))

    public var description: String { internalOutcome.rawValue }

    init(_ outcome: CodeExecutionResult.Outcome) {
      internalOutcome = outcome
    }
  }

  let codeExecutionResult: CodeExecutionResult
  let _isThought: Bool?
  let thoughtSignature: String?

  /// The outcome of the code execution.
  public var outcome: CodeExecutionResultPart.Outcome {
    CodeExecutionResultPart.Outcome(
      // Fallback to "OUTCOME_UNSPECIFIED" if this value is ever omitted by the backend; this should
      // never happen.
      AILog.safeUnwrap(
        codeExecutionResult.outcome, fallback: CodeExecutionResult.Outcome(kind: .unspecified)
      )
    )
  }

  /// The output of the code execution.
  public var output: String? { codeExecutionResult.output }

  public var isThought: Bool { _isThought ?? false }

  public init(outcome: CodeExecutionResultPart.Outcome, output: String) {
    self.init(
      codeExecutionResult: CodeExecutionResult(outcome: outcome.internalOutcome, output: output),
      isThought: nil,
      thoughtSignature: nil
    )
  }

  init(codeExecutionResult: CodeExecutionResult, isThought: Bool?, thoughtSignature: String?) {
    self.codeExecutionResult = codeExecutionResult
    _isThought = isThought
    self.thoughtSignature = thoughtSignature
  }
}

/// **[Public Preview]** A single transcribed word along with its optional timing offsets in the
/// source audio.
///
/// > Warning: Word-level audio transcription timestamps are a **Public Preview** feature, which
/// > means that they are not subject to any SLA or deprecation policy and could change in
/// > backwards-incompatible ways.
public struct WordTimestamp: Sendable, Equatable, Hashable, Codable {
  /// **[Public Preview]** The transcribed word.
  ///
  /// > Warning: Word-level audio transcription timestamps are a **Public Preview** feature, which
  /// > means that they are not subject to any SLA or deprecation policy and could change in
  /// > backwards-incompatible ways.
  public let word: String

  /// **[Public Preview]** The start offset of the word relative to the beginning of the audio, in
  /// seconds, if provided by the server.
  ///
  /// > Warning: Word-level audio transcription timestamps are a **Public Preview** feature, which
  /// > means that they are not subject to any SLA or deprecation policy and could change in
  /// > backwards-incompatible ways.
  public let startOffset: TimeInterval?

  /// **[Public Preview]** The end offset of the word relative to the beginning of the audio, in
  /// seconds, if provided by the server.
  ///
  /// > Warning: Word-level audio transcription timestamps are a **Public Preview** feature, which
  /// > means that they are not subject to any SLA or deprecation policy and could change in
  /// > backwards-incompatible ways.
  public let endOffset: TimeInterval?

  /// **[Public Preview]** Creates a new `WordTimestamp` value.
  ///
  /// > Warning: Word-level audio transcription timestamps are a **Public Preview** feature, which
  /// > means that they are not subject to any SLA or deprecation policy and could change in
  /// > backwards-incompatible ways.
  ///
  /// - Parameters:
  ///   - word: The transcribed word.
  ///   - startOffset: The start offset of the word relative to the beginning of the audio, in
  ///     seconds.
  ///   - endOffset: The end offset of the word relative to the beginning of the audio, in seconds.
  public init(word: String, startOffset: TimeInterval? = nil, endOffset: TimeInterval? = nil) {
    self.word = word
    self.startOffset = startOffset
    self.endOffset = endOffset
  }
}

/// **[Public Preview]** A structured audio transcription part containing transcribed text along
/// with optional speaker diarization and word-level timing metadata.
///
/// > Warning: Structured audio transcription parts are a **Public Preview** feature, which means
/// > that they are not subject to any SLA or deprecation policy and could change in
/// > backwards-incompatible ways.
///
/// Responses with speaker diarization or word timestamps enabled via ``AudioTranscriptionConfig``
/// populate ``GenerateContentResponse/audioTranscriptionParts`` with `AudioTranscriptionPart`
/// segments, and ``GenerateContentResponse/text`` returns `nil` when no plain ``TextPart``s are
/// present.
public struct AudioTranscriptionPart: Part, Sendable, Equatable, Hashable {
  /// The underlying wire representation of the audio transcription payload.
  let audioTranscription: AudioTranscription

  /// Whether this part represents a model thought, or `nil` if unspecified.
  let _isThought: Bool?

  /// The opaque thought signature associated with this part, if present.
  let thoughtSignature: String?

  /// **[Public Preview]** The transcribed text for this segment.
  ///
  /// > Warning: Structured audio transcription parts are a **Public Preview** feature, which means
  /// > that they are not subject to any SLA or deprecation policy and could change in
  /// > backwards-incompatible ways.
  public var text: String { audioTranscription.text }

  /// **[Public Preview]** The speaker label assigned to this segment when speaker diarization is
  /// enabled, if provided by the server.
  ///
  /// > Warning: Structured audio transcription parts are a **Public Preview** feature, which means
  /// > that they are not subject to any SLA or deprecation policy and could change in
  /// > backwards-incompatible ways.
  public var speakerLabel: String? { audioTranscription.speakerLabel }

  /// **[Public Preview]** Per-word timing metadata for this segment when word timestamps are
  /// enabled, or an empty array if unavailable.
  ///
  /// > Warning: Structured audio transcription parts are a **Public Preview** feature, which means
  /// > that they are not subject to any SLA or deprecation policy and could change in
  /// > backwards-incompatible ways.
  public var words: [WordTimestamp] {
    audioTranscription.words.map {
      WordTimestamp(word: $0.word, startOffset: $0.startOffset, endOffset: $0.endOffset)
    }
  }

  public var isThought: Bool { _isThought ?? false }

  /// **[Public Preview]** Creates a new `AudioTranscriptionPart`.
  ///
  /// > Warning: Structured audio transcription parts are a **Public Preview** feature, which means
  /// > that they are not subject to any SLA or deprecation policy and could change in
  /// > backwards-incompatible ways.
  ///
  /// - Parameters:
  ///   - text: The transcribed text for this segment.
  ///   - speakerLabel: An optional speaker label identifying who spoke this segment.
  ///   - words: Optional per-word timing entries for this segment.
  public init(text: String, speakerLabel: String? = nil, words: [WordTimestamp] = []) {
    self.init(
      AudioTranscription(
        text: text,
        speakerLabel: speakerLabel,
        words: words.map {
          WordInfo(word: $0.word, startOffset: $0.startOffset, endOffset: $0.endOffset)
        }
      ),
      isThought: nil,
      thoughtSignature: nil
    )
  }

  /// Creates an `AudioTranscriptionPart` from a decoded wire payload and thought metadata.
  init(_ audioTranscription: AudioTranscription, isThought: Bool?, thoughtSignature: String?) {
    self.audioTranscription = audioTranscription
    _isThought = isThought
    self.thoughtSignature = thoughtSignature
  }
}
