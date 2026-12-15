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

  /// Opaque signature from the model. Send it back unchanged in later turns.
  ///
  /// Gemini 3 and later models may attach a thought signature to generated parts, especially
  /// ``FunctionCallPart`` and other multi-turn outputs. When reconstructing ``ModelContent`` or
  /// ``Chat`` history outside the SDK, preserve and replay this value verbatim on the same part to
  /// maintain reasoning continuity and avoid HTTP 400 errors.
  var thoughtSignature: String? { get }
}

/// A text part containing a string value.
public struct TextPart: Part {
  /// Text value.
  public let text: String

  /// Optional speech metadata configuring the speaker and delivery style for speech synthesis.
  let speechMetadata: SpeechMetadata?

  public var isThought: Bool { _isThought ?? false }

  /// Opaque signature from the model. Send it back unchanged in later turns.
  ///
  /// Gemini 3 and later models may attach a thought signature to generated parts, especially
  /// ``FunctionCallPart`` and other multi-turn outputs. When reconstructing ``ModelContent`` or
  /// ``Chat`` history outside the SDK, preserve and replay this value verbatim on the same part to
  /// maintain reasoning continuity and avoid HTTP 400 errors.
  public let thoughtSignature: String?

  let _isThought: Bool?

  /// Creates a text part with a string value and optional thought signature.
  ///
  /// When reconstructing ``ModelContent`` or ``Chat`` history outside the SDK from a previous
  /// response produced by Gemini 3 or later models, pass the model's ``thoughtSignature`` back
  /// verbatim on the same part to maintain reasoning continuity and avoid HTTP 400 errors.
  ///
  /// > Note: Parts created with this initializer are never marked as thought summaries
  /// > (``isThought`` is `false`). To replay a thought summary returned by the model, reuse the
  /// > original ``TextPart`` from the response instead.
  ///
  /// - Parameters:
  ///   - text: The text string. For speech generation, this represents the verbatim transcript
  ///     to be synthesized.
  ///   - thoughtSignature: Opaque signature from the model. Send it back unchanged in later turns.
  ///     Defaults to `nil`.
  public init(_ text: String, thoughtSignature: String? = nil) {
    self.init(text, speechMetadata: nil, isThought: nil, thoughtSignature: thoughtSignature)
  }

  /// **[Public Preview]** Creates a text part with a string value, speech metadata, and optional
  /// thought signature.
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
  /// > Note: Parts created with this initializer are never marked as thought summaries
  /// > (``isThought`` is `false`).
  ///
  /// For more details, see the
  /// [Text-to-speech guide](https://firebase.google.com/docs/ai-logic/generate-speech).
  ///
  /// - Parameters:
  ///   - text: The text string. For speech generation, this represents the verbatim transcript
  ///     to be synthesized.
  ///   - speechMetadata: Optional ``SpeechMetadata`` configuring the speaker and delivery style for
  ///     text-to-speech generation.
  ///   - thoughtSignature: Opaque signature from the model. Send it back unchanged in later turns.
  ///     Defaults to `nil`.
  public init(_ text: String,
              speechMetadata: SpeechMetadata?,
              thoughtSignature: String? = nil) {
    self.init(
      text,
      speechMetadata: speechMetadata,
      isThought: nil,
      thoughtSignature: thoughtSignature
    )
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

  /// Opaque signature from the model. Send it back unchanged in later turns.
  ///
  /// Gemini 3 and later models may attach a thought signature to generated parts, especially
  /// ``FunctionCallPart`` and other multi-turn outputs. When reconstructing ``ModelContent`` or
  /// ``Chat`` history outside the SDK, preserve and replay this value verbatim on the same part to
  /// maintain reasoning continuity and avoid HTTP 400 errors.
  public let thoughtSignature: String?

  /// Creates an inline data part from data, a MIME type, and an optional thought signature.
  ///
  /// > Important: Supported input types depend on the model being used; see [input files and
  /// > requirements](https://firebase.google.com/docs/ai-logic/input-file-requirements) for more
  /// > details.
  ///
  /// - Parameters:
  ///   - data: The data representation of an image, video, audio or document; see [input files and
  ///     requirements](https://firebase.google.com/docs/ai-logic/input-file-requirements) for
  ///     supported media types.
  ///   - mimeType: The IANA standard MIME type of the data, for example, `"image/jpeg"` or
  ///     `"video/mp4"`; see [input files and
  ///     requirements](https://firebase.google.com/docs/ai-logic/input-file-requirements) for
  ///     supported values.
  ///   - thoughtSignature: Opaque signature from the model. Send it back unchanged in later turns.
  ///     Defaults to `nil`.
  public init(data: Data, mimeType: String, thoughtSignature: String? = nil) {
    self.init(
      InlineData(data: data, mimeType: mimeType),
      isThought: nil,
      thoughtSignature: thoughtSignature
    )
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

  /// Opaque signature from the model. Send it back unchanged in later turns.
  ///
  /// Gemini 3 and later models may attach a thought signature to generated parts, especially
  /// ``FunctionCallPart`` and other multi-turn outputs. When reconstructing ``ModelContent`` or
  /// ``Chat`` history outside the SDK, preserve and replay this value verbatim on the same part to
  /// maintain reasoning continuity and avoid HTTP 400 errors.
  public let thoughtSignature: String?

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
  ///   - thoughtSignature: Opaque signature from the model. Send it back unchanged in later turns.
  ///     Defaults to `nil`.
  public init(uri: String, mimeType: String, thoughtSignature: String? = nil) {
    self.init(
      FileData(fileURI: uri, mimeType: mimeType),
      isThought: nil,
      thoughtSignature: thoughtSignature
    )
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

  /// Opaque signature from the model. Send it back unchanged in later turns.
  ///
  /// Gemini 3 and later models may attach a thought signature to generated parts, especially
  /// ``FunctionCallPart`` and other multi-turn outputs. When reconstructing ``ModelContent`` or
  /// ``Chat`` history outside the SDK, preserve and replay this value verbatim on the same part
  /// (passing ``functionId`` to the `id:` initializer parameter) to maintain reasoning continuity
  /// and avoid HTTP 400 errors.
  public let thoughtSignature: String?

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
  /// > manually.
  ///
  /// When reconstructing ``ModelContent`` or ``Chat`` history outside the SDK from a previous
  /// response produced by Gemini 3 or later models, pass the model's ``thoughtSignature`` back
  /// verbatim on the same part (and pass ``functionId`` to the `id:` parameter) to maintain
  /// reasoning continuity and avoid HTTP 400 errors.
  ///
  /// - Parameters:
  ///   - name: The name of the function to call.
  ///   - args: The function parameters and values.
  ///   - id: Unique id of the function call (exposed as ``functionId``). If present, the returned
  ///     ``FunctionResponsePart`` should have a matching ``FunctionResponsePart/functionId``
  ///     field. Defaults to `nil`.
  ///   - thoughtSignature: Opaque signature from the model. Send it back unchanged in later turns.
  ///     Defaults to `nil`.
  public init(name: String,
              args: JSONObject,
              id: String? = nil,
              thoughtSignature: String? = nil) {
    self.init(
      FunctionCall(name: name, args: args, id: id),
      isThought: nil,
      thoughtSignature: thoughtSignature
    )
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

  /// Opaque signature from the model, if any.
  ///
  /// Models do not typically attach thought signatures to function responses, so this value is
  /// usually `nil`.
  public let thoughtSignature: String?

  /// Matching ``FunctionCallPart/functionId`` for a ``FunctionCallPart``, if one was provided.
  public var functionId: String? { functionResponse.id }

  /// The name of the function that was called.
  public var name: String { functionResponse.name }

  /// The function's response or return value.
  public var response: JSONObject { functionResponse.response }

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

  /// Opaque signature from the model. Send it back unchanged in later turns.
  ///
  /// Gemini 3 and later models may attach a thought signature to generated parts, especially
  /// ``FunctionCallPart`` and other multi-turn outputs. When reconstructing ``ModelContent`` or
  /// ``Chat`` history outside the SDK, preserve and replay this value verbatim on the same part to
  /// maintain reasoning continuity and avoid HTTP 400 errors.
  public let thoughtSignature: String?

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

  /// Constructs a new executable code part.
  ///
  /// - Parameters:
  ///   - language: The language of the code.
  ///   - code: The code that was executed.
  ///   - thoughtSignature: Opaque signature from the model. Send it back unchanged in later turns.
  ///     Defaults to `nil`.
  public init(language: ExecutableCodePart.Language,
              code: String,
              thoughtSignature: String? = nil) {
    self.init(
      ExecutableCode(language: language.internalLanguage, code: code),
      isThought: nil,
      thoughtSignature: thoughtSignature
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

  /// Opaque signature from the model. Send it back unchanged in later turns.
  ///
  /// Gemini 3 and later models may attach a thought signature to generated parts, especially
  /// ``FunctionCallPart`` and other multi-turn outputs. When reconstructing ``ModelContent`` or
  /// ``Chat`` history outside the SDK, preserve and replay this value verbatim on the same part to
  /// maintain reasoning continuity and avoid HTTP 400 errors.
  public let thoughtSignature: String?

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

  /// Constructs a new code execution result part.
  ///
  /// - Parameters:
  ///   - outcome: The outcome of the code execution.
  ///   - output: The output of the code execution, or `nil` if no output was produced.
  ///   - thoughtSignature: Opaque signature from the model. Send it back unchanged in later turns.
  ///     Defaults to `nil`.
  public init(outcome: CodeExecutionResultPart.Outcome,
              output: String?,
              thoughtSignature: String? = nil) {
    self.init(
      codeExecutionResult: CodeExecutionResult(outcome: outcome.internalOutcome, output: output),
      isThought: nil,
      thoughtSignature: thoughtSignature
    )
  }

  init(codeExecutionResult: CodeExecutionResult, isThought: Bool?, thoughtSignature: String?) {
    self.codeExecutionResult = codeExecutionResult
    _isThought = isThought
    self.thoughtSignature = thoughtSignature
  }
}
