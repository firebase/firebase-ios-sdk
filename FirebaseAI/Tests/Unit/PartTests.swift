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
import XCTest

@testable import FirebaseAILogic

final class PartTests: XCTestCase {
  let decoder = JSONDecoder()
  let encoder = JSONEncoder()

  override func setUp() {
    encoder.outputFormatting = .init(
      arrayLiteral: .prettyPrinted, .sortedKeys, .withoutEscapingSlashes
    )
  }

  // MARK: - Part Decoding

  func testDecodeTextPart() throws {
    let expectedText = "Hello, world!"
    let json = """
    {
      "text" : "\(expectedText)"
    }
    """
    let jsonData = try XCTUnwrap(json.data(using: .utf8))

    let part = try decoder.decode(TextPart.self, from: jsonData)

    XCTAssertEqual(part.text, expectedText)
    XCTAssertNil(part.speechMetadata)
  }

  func testDecodeTextPart_withSpeechMetadata() throws {
    let expectedText = "Hello, world!"
    let json = """
    {
      "speechMetadata" : {
        "speaker" : "Joe",
        "style" : "cheerful"
      },
      "text" : "\(expectedText)"
    }
    """
    let jsonData = try XCTUnwrap(json.data(using: .utf8))

    let part = try decoder.decode(TextPart.self, from: jsonData)

    XCTAssertEqual(part.text, expectedText)
    XCTAssertEqual(part.speechMetadata, SpeechMetadata(speaker: "Joe", style: "cheerful"))
  }

  func testDecodeTextPart_withEmptySpeechMetadata() throws {
    let expectedText = "Hello, world!"
    let json = """
    {
      "speechMetadata" : {},
      "text" : "\(expectedText)"
    }
    """
    let jsonData = try XCTUnwrap(json.data(using: .utf8))

    let part = try decoder.decode(TextPart.self, from: jsonData)

    XCTAssertEqual(part.text, expectedText)
    XCTAssertEqual(part.speechMetadata, SpeechMetadata())
  }

  func testDecodeInlineDataPart() throws {
    let imageBase64 = try PartTests.blueSquareImage()
    let mimeType = "image/png"
    let json = """
    {
      "inlineData" : {
        "data" : "\(imageBase64)",
        "mimeType" : "\(mimeType)"
      }
    }
    """
    let jsonData = try XCTUnwrap(json.data(using: .utf8))

    let part = try decoder.decode(InlineDataPart.self, from: jsonData)

    XCTAssertEqual(part.data, Data(base64Encoded: imageBase64))
    XCTAssertEqual(part.mimeType, mimeType)
  }

  func testDecodeFunctionResponsePart() throws {
    let functionName = "test-function-name"
    let resultParameter = "test-result-parameter"
    let resultValue = "test-result-value"
    let json = """
    {
      "functionResponse" : {
        "name" : "\(functionName)",
        "response" : {
          "\(resultParameter)" : "\(resultValue)"
        }
      }
    }
    """
    let jsonData = try XCTUnwrap(json.data(using: .utf8))

    let part = try decoder.decode(FunctionResponsePart.self, from: jsonData)

    let functionResponse = part.functionResponse
    XCTAssertEqual(functionResponse.name, functionName)
    XCTAssertEqual(functionResponse.response, [resultParameter: .string(resultValue)])
  }

  func testDecodeExecutableCodePart() throws {
    let json = """
    {
      "executableCode": {
        "language": "PYTHON",
        "code": "print('hello')"
      }
    }
    """
    let jsonData = try XCTUnwrap(json.data(using: .utf8))

    let part = try decoder.decode(ExecutableCodePart.self, from: jsonData)

    XCTAssertEqual(part.language, .python)
    XCTAssertEqual(part.code, "print('hello')")
  }

  func testDecodeExecutableCodePart_missingLanguage() throws {
    let json = """
    {
      "executableCode": {
        "code": "print('hello')"
      }
    }
    """
    let jsonData = try XCTUnwrap(json.data(using: .utf8))

    let part = try decoder.decode(ExecutableCodePart.self, from: jsonData)

    XCTAssertEqual(part.language.description, "LANGUAGE_UNSPECIFIED")
    XCTAssertEqual(part.code, "print('hello')")
  }

  func testDecodeExecutableCodePart_missingCode() throws {
    let json = """
    {
      "executableCode": {
        "language": "PYTHON"
      }
    }
    """
    let jsonData = try XCTUnwrap(json.data(using: .utf8))

    let part = try decoder.decode(ExecutableCodePart.self, from: jsonData)

    XCTAssertEqual(part.language, .python)
    XCTAssertEqual(part.code, "")
  }

  func testDecodeExecutableCodePart_missingLanguageAndCode() throws {
    let json = """
    {
      "executableCode": {}
    }
    """
    let jsonData = try XCTUnwrap(json.data(using: .utf8))

    let part = try decoder.decode(ExecutableCodePart.self, from: jsonData)

    XCTAssertEqual(part.language.description, "LANGUAGE_UNSPECIFIED")
    XCTAssertEqual(part.code, "")
  }

  func testDecodeCodeExecutionResultPart() throws {
    let json = """
    {
      "codeExecutionResult": {
        "outcome": "OUTCOME_OK",
        "output": "hello"
      }
    }
    """
    let jsonData = try XCTUnwrap(json.data(using: .utf8))

    let part = try decoder.decode(CodeExecutionResultPart.self, from: jsonData)

    XCTAssertEqual(part.outcome, .ok)
    XCTAssertEqual(part.output, "hello")
  }

  func testDecodeCodeExecutionResultPart_missingOutcome() throws {
    let json = """
    {
      "codeExecutionResult": {
        "output": "hello"
      }
    }
    """
    let jsonData = try XCTUnwrap(json.data(using: .utf8))

    let part = try decoder.decode(CodeExecutionResultPart.self, from: jsonData)

    XCTAssertEqual(part.outcome.description, "OUTCOME_UNSPECIFIED")
    XCTAssertEqual(part.output, "hello")
  }

  func testDecodeCodeExecutionResultPart_missingOutput() throws {
    let json = """
    {
      "codeExecutionResult": {
        "outcome": "OUTCOME_OK"
      }
    }
    """
    let jsonData = try XCTUnwrap(json.data(using: .utf8))

    let part = try decoder.decode(CodeExecutionResultPart.self, from: jsonData)

    XCTAssertEqual(part.outcome, .ok)
    XCTAssertNil(part.output)
  }

  func testDecodeCodeExecutionResultPart_missingOutcomeAndOutput() throws {
    let json = """
    {
      "codeExecutionResult": {}
    }
    """
    let jsonData = try XCTUnwrap(json.data(using: .utf8))

    let part = try decoder.decode(CodeExecutionResultPart.self, from: jsonData)

    XCTAssertEqual(part.outcome.description, "OUTCOME_UNSPECIFIED")
    XCTAssertNil(part.output)
  }

  // MARK: - Part Encoding

  func testEncodeTextPart() throws {
    let expectedText = "Hello, world!"
    let textPart = TextPart(expectedText)

    let jsonData = try encoder.encode(textPart)

    let json = try XCTUnwrap(String(data: jsonData, encoding: .utf8))
    XCTAssertEqual(json, """
    {
      "text" : "\(expectedText)"
    }
    """)
  }

  func testEncodeTextPart_withSpeechMetadata() throws {
    let expectedText = "Hello, world!"
    let speechMetadata = SpeechMetadata(speaker: "Joe", style: "cheerful")
    let textPart = TextPart(expectedText, speechMetadata: speechMetadata)

    let jsonData = try encoder.encode(textPart)

    let json = try XCTUnwrap(String(data: jsonData, encoding: .utf8))
    XCTAssertEqual(json, """
    {
      "speechMetadata" : {
        "speaker" : "Joe",
        "style" : "cheerful"
      },
      "text" : "\(expectedText)"
    }
    """)
  }

  func testEncodeTextPart_withEmptySpeechMetadata() throws {
    let expectedText = "Hello, world!"
    let textPart = TextPart(expectedText, speechMetadata: SpeechMetadata())

    let jsonData = try encoder.encode(textPart)

    let json = try XCTUnwrap(String(data: jsonData, encoding: .utf8))
    XCTAssertEqual(json, """
    {
      "speechMetadata" : {

      },
      "text" : "\(expectedText)"
    }
    """)
  }

  func testEncodeInlineDataPart() throws {
    let mimeType = "image/png"
    let imageBase64 = try PartTests.blueSquareImage()
    let imageBase64Data = Data(base64Encoded: imageBase64)
    let inlineDataPart = InlineDataPart(data: imageBase64Data!, mimeType: mimeType)

    let jsonData = try encoder.encode(inlineDataPart)

    let json = try XCTUnwrap(String(data: jsonData, encoding: .utf8))
    XCTAssertEqual(json, """
    {
      "inlineData" : {
        "data" : "\(imageBase64)",
        "mimeType" : "\(mimeType)"
      }
    }
    """)
  }

  func testEncodeFileDataPart() throws {
    let mimeType = "image/jpeg"
    let fileURI = "gs://test-bucket/image.jpg"
    let fileDataPart = FileDataPart(uri: fileURI, mimeType: mimeType)

    let jsonData = try encoder.encode(fileDataPart)

    let json = try XCTUnwrap(String(data: jsonData, encoding: .utf8))
    XCTAssertEqual(json, """
    {
      "fileData" : {
        "fileUri" : "\(fileURI)",
        "mimeType" : "\(mimeType)"
      }
    }
    """)
  }

  func testEncodeExecutableCodePart() throws {
    let executableCodePart = ExecutableCodePart(language: .python, code: "print('hello')")

    let jsonData = try encoder.encode(executableCodePart)

    let json = try XCTUnwrap(String(data: jsonData, encoding: .utf8))
    XCTAssertEqual(json, """
    {
      "executableCode" : {
        "code" : "print('hello')",
        "language" : "PYTHON"
      }
    }
    """)
  }

  func testEncodeCodeExecutionResultPart() throws {
    let codeExecutionResultPart = CodeExecutionResultPart(outcome: .ok, output: "hello")

    let jsonData = try encoder.encode(codeExecutionResultPart)

    let json = try XCTUnwrap(String(data: jsonData, encoding: .utf8))
    XCTAssertEqual(json, """
    {
      "codeExecutionResult" : {
        "outcome" : "OUTCOME_OK",
        "output" : "hello"
      }
    }
    """)
  }

  // MARK: - ModelContent Conversion

  func testModelContent_unsupportedPartType_isSkippedAndLogged() throws {
    var loggedCodes: [AILog.MessageCode] = []
    AILog.logInterceptor = { _, code, _ in
      loggedCodes.append(code)
    }
    defer { AILog.logInterceptor = nil }

    let content = ModelContent(parts: [TextPart("Hello"), CustomPart(), TextPart("world")])

    XCTAssertEqual(content.parts.count, 2)
    XCTAssertEqual(content.parts.compactMap { ($0 as? TextPart)?.text }, ["Hello", "world"])
    XCTAssertEqual(loggedCodes, [.modelContentUnsupportedPartType])
  }

  func testModelContent_errorPart_isKeptAndThrowIfErrorThrows() throws {
    let content = ModelContent(parts: [
      TextPart("Hello"),
      ErrorPart(ImageConversionError.couldNotConvertToJPEG),
    ])
    // `Chat` and `countTokens` may rebuild content from its `parts`; the error must survive that.
    let rebuiltContent = ModelContent(role: nil, parts: content.parts)

    XCTAssertEqual(content.parts.count, 2)
    XCTAssertTrue(content.parts.last is ErrorPart)
    for contents in [[content], [rebuiltContent]] {
      XCTAssertThrowsError(try contents.throwIfError()) { error in
        guard case let GenerateContentError.internalError(underlying) = error else {
          XCTFail("Expected an internal error, got \(error) instead.")
          return
        }
        XCTAssertEqual(underlying as? ImageConversionError, .couldNotConvertToJPEG)
      }
    }
  }

  func testModelContent_errorPart_encodingThrows() throws {
    let content = ModelContent(parts: [ErrorPart(ImageConversionError.couldNotConvertToJPEG)])

    XCTAssertThrowsError(try encoder.encode(content)) { error in
      guard case EncodingError.invalidValue = error else {
        XCTFail("Expected an invalid value error, got \(error) instead.")
        return
      }
    }
  }

  func testModelContent_errorPart_equality() throws {
    let content = ModelContent(parts: [ErrorPart(ImageConversionError.couldNotConvertToJPEG)])

    XCTAssertEqual(
      content,
      ModelContent(parts: [ErrorPart(ImageConversionError.couldNotConvertToJPEG)])
    )
    XCTAssertNotEqual(
      content,
      ModelContent(parts: [ErrorPart(ImageConversionError.invalidUnderlyingImage)])
    )
    XCTAssertNotEqual(content, ModelContent(parts: [TextPart("Hello")]))
  }

  func testErrorPart_encodingAndDecodingThrow() throws {
    XCTAssertThrowsError(
      try encoder.encode(ErrorPart(ImageConversionError.couldNotConvertToJPEG))
    )
    XCTAssertThrowsError(try decoder.decode(ErrorPart.self, from: Data("{}".utf8)))
  }

  // MARK: - Thought Signature

  func testExistingInitializers_defaultThoughtSignatureAndIsThought() {
    let data = Data([0x01, 0x02])

    let text = TextPart("a")
    let textSpeech = TextPart("a", speechMetadata: SpeechMetadata(speaker: "Joe"))
    let textNilSpeech = TextPart("a", speechMetadata: nil)
    let inline = InlineDataPart(data: data, mimeType: "image/png")
    let file = FileDataPart(uri: "gs://bucket/file", mimeType: "image/jpeg")
    let call = FunctionCallPart(name: "f", args: [:])
    let callWithID = FunctionCallPart(name: "f", args: [:], id: "1")
    let code = ExecutableCodePart(language: .python, code: "print(1)")
    let result = CodeExecutionResultPart(outcome: .ok, output: "out")
    let resultNilOutput = CodeExecutionResultPart(outcome: .ok, output: nil)
    let functionResponse = FunctionResponsePart(name: "f", response: [:])

    XCTAssertNil(text.thoughtSignature)
    XCTAssertFalse(text.isThought)
    XCTAssertNil(textSpeech.thoughtSignature)
    XCTAssertFalse(textSpeech.isThought)
    XCTAssertNil(textNilSpeech.speechMetadata)
    XCTAssertNil(textNilSpeech.thoughtSignature)
    XCTAssertFalse(textNilSpeech.isThought)
    XCTAssertNil(inline.thoughtSignature)
    XCTAssertFalse(inline.isThought)
    XCTAssertNil(file.thoughtSignature)
    XCTAssertFalse(file.isThought)
    XCTAssertNil(call.thoughtSignature)
    XCTAssertFalse(call.isThought)
    XCTAssertNil(callWithID.thoughtSignature)
    XCTAssertFalse(callWithID.isThought)
    XCTAssertNil(code.thoughtSignature)
    XCTAssertFalse(code.isThought)
    XCTAssertNil(result.thoughtSignature)
    XCTAssertFalse(result.isThought)
    XCTAssertNil(resultNilOutput.output)
    XCTAssertNil(resultNilOutput.thoughtSignature)
    XCTAssertFalse(resultNilOutput.isThought)
    XCTAssertNil(functionResponse.thoughtSignature)
    XCTAssertFalse(functionResponse.isThought)
  }

  func testCodable_thoughtSignature_roundTripAllSignedTypes() throws {
    let data = Data([0x01, 0x02])
    let text = TextPart("hello", thoughtSignature: "sig-text")
    let inline = InlineDataPart(data: data, mimeType: "image/png", thoughtSignature: "sig-inline")
    let file = FileDataPart(
      uri: "gs://bucket/file",
      mimeType: "image/jpeg",
      thoughtSignature: "sig-file"
    )
    let callWithoutID = FunctionCallPart(name: "f", args: [:], thoughtSignature: "sig-call")
    let callWithID = FunctionCallPart(
      name: "f",
      args: ["k": .string("v")],
      id: "id-1",
      thoughtSignature: "sig-call-id"
    )
    let code = ExecutableCodePart(language: .python, code: "1 + 1", thoughtSignature: "sig-code")
    let result = CodeExecutionResultPart(outcome: .ok, output: "2", thoughtSignature: "sig-res")

    try assertDirectRoundTrip(text, expectedSignature: "sig-text")
    try assertDirectRoundTrip(inline, expectedSignature: "sig-inline")
    try assertDirectRoundTrip(file, expectedSignature: "sig-file")
    let decodedCallWithoutID = try assertDirectRoundTrip(
      callWithoutID,
      expectedSignature: "sig-call"
    )
    let decodedCallWithID = try assertDirectRoundTrip(callWithID, expectedSignature: "sig-call-id")
    try assertDirectRoundTrip(code, expectedSignature: "sig-code")
    try assertDirectRoundTrip(result, expectedSignature: "sig-res")

    XCTAssertNil(decodedCallWithoutID.functionId)
    XCTAssertEqual(decodedCallWithID.functionId, "id-1")
  }

  func testCodable_thoughtSignature_nilOmittedAllSignedTypes() throws {
    let data = Data([0x01, 0x02])
    let text = TextPart("hello", thoughtSignature: nil)
    let inline = InlineDataPart(data: data, mimeType: "image/png", thoughtSignature: nil)
    let file = FileDataPart(uri: "gs://bucket/file", mimeType: "image/jpeg", thoughtSignature: nil)
    let call = FunctionCallPart(name: "f", args: [:], thoughtSignature: nil)
    let code = ExecutableCodePart(language: .python, code: "1 + 1", thoughtSignature: nil)
    let result = CodeExecutionResultPart(outcome: .ok, output: "2", thoughtSignature: nil)

    try assertDirectRoundTrip(text, expectedSignature: nil)
    try assertDirectRoundTrip(inline, expectedSignature: nil)
    try assertDirectRoundTrip(file, expectedSignature: nil)
    try assertDirectRoundTrip(call, expectedSignature: nil)
    try assertDirectRoundTrip(code, expectedSignature: nil)
    try assertDirectRoundTrip(result, expectedSignature: nil)
  }

  func testCodable_thoughtSignature_nullDecodesNilAndReencodesOmitted() throws {
    let json = """
    {
      "text": "hello",
      "thoughtSignature": null
    }
    """
    let jsonData = try XCTUnwrap(json.data(using: .utf8))

    let decoded = try decoder.decode(TextPart.self, from: jsonData)
    let reencodedData = try encoder.encode(decoded)

    XCTAssertNil(decoded.thoughtSignature)
    XCTAssertFalse(decoded.isThought)
    let reencodedObject = try XCTUnwrap(
      JSONSerialization.jsonObject(with: reencodedData) as? [String: Any]
    )
    XCTAssertNil(reencodedObject["thoughtSignature"])
    XCTAssertEqual(reencodedObject["text"] as? String, "hello")
  }

  func testCodable_thoughtSignature_emptyAndOpaqueStringsPreservedVerbatim() throws {
    let emptyPart = TextPart("hello", thoughtSignature: "")
    let opaquePart = TextPart("hello", thoughtSignature: "not!base64?sig=")

    let decodedEmpty = try assertDirectRoundTrip(emptyPart, expectedSignature: "")
    let decodedOpaque = try assertDirectRoundTrip(opaquePart, expectedSignature: "not!base64?sig=")

    XCTAssertEqual(decodedEmpty.thoughtSignature, "")
    XCTAssertEqual(decodedOpaque.thoughtSignature, "not!base64?sig=")
  }

  func testCodable_textPart_speechMetadataWithThoughtSignature() throws {
    let speechMetadata = SpeechMetadata(speaker: "Joe", style: "cheerful")
    let part = TextPart("hello", speechMetadata: speechMetadata, thoughtSignature: "sig")
    let nilSpeechPart = TextPart("hello", speechMetadata: nil, thoughtSignature: "sig-nil-speech")
    let content = ModelContent(role: "model", parts: [part])

    let decodedPart = try assertDirectRoundTrip(part, expectedSignature: "sig")
    let decodedNilSpeechPart = try assertDirectRoundTrip(
      nilSpeechPart,
      expectedSignature: "sig-nil-speech"
    )
    let wireData = try encoder.encode(content)
    let decodedContent = try decoder.decode(ModelContent.self, from: wireData)

    XCTAssertEqual(decodedPart.speechMetadata, speechMetadata)
    XCTAssertNil(decodedNilSpeechPart.speechMetadata)
    XCTAssertEqual(decodedContent, content)
    let decodedWirePart = try XCTUnwrap(decodedContent.parts.first as? TextPart)
    XCTAssertEqual(decodedWirePart.speechMetadata, speechMetadata)
    XCTAssertEqual(decodedWirePart.thoughtSignature, "sig")
    XCTAssertFalse(decodedWirePart.isThought)
  }

  func testCodable_codeExecutionResultPart_nilOutputWithThoughtSignature() throws {
    let part = CodeExecutionResultPart(outcome: .ok, output: nil, thoughtSignature: "sig")

    let encodedData = try encoder.encode(part)
    let decoded = try decoder.decode(CodeExecutionResultPart.self, from: encodedData)

    let json = try XCTUnwrap(String(data: encodedData, encoding: .utf8))
    XCTAssertEqual(json, """
    {
      "codeExecutionResult" : {
        "outcome" : "OUTCOME_OK"
      },
      "thoughtSignature" : "sig"
    }
    """)
    XCTAssertEqual(decoded, part)
    XCTAssertEqual(decoded.outcome, .ok)
    XCTAssertNil(decoded.output)
    XCTAssertEqual(decoded.thoughtSignature, "sig")
    XCTAssertFalse(decoded.isThought)
  }

  func testModelContent_thoughtSignature_wireRoundTrip() throws {
    let data = Data([0x01, 0x02])
    let textContent = ModelContent(
      role: "model",
      parts: [
        TextPart("hello", thoughtSignature: "sig-text"),
        TextPart("empty", thoughtSignature: ""),
        TextPart("unsigned", thoughtSignature: nil),
      ]
    )
    let functionCallContent = ModelContent(
      role: "model",
      parts: [
        FunctionCallPart(
          name: "getWeather",
          args: ["city": .string("Toronto")],
          id: "call-1",
          thoughtSignature: "sig-fn"
        ),
      ]
    )
    let allSignedContent = ModelContent(
      role: "model",
      parts: [
        TextPart("t", thoughtSignature: "s1"),
        InlineDataPart(data: data, mimeType: "image/png", thoughtSignature: "s2"),
        FileDataPart(uri: "gs://bucket/file", mimeType: "image/jpeg", thoughtSignature: "s3"),
        FunctionCallPart(name: "f", args: [:], thoughtSignature: "s4"),
        ExecutableCodePart(language: .python, code: "1", thoughtSignature: "s5"),
        CodeExecutionResultPart(outcome: .ok, output: nil, thoughtSignature: "s6"),
      ]
    )

    let textData = try encoder.encode(textContent)
    let decodedTextContent = try decoder.decode(ModelContent.self, from: textData)
    let functionCallData = try encoder.encode(functionCallContent)
    let decodedFunctionCallContent = try decoder.decode(ModelContent.self, from: functionCallData)
    let allSignedData = try encoder.encode(allSignedContent)
    let decodedAllSignedContent = try decoder.decode(ModelContent.self, from: allSignedData)

    let textJSON = try XCTUnwrap(String(data: textData, encoding: .utf8))
    XCTAssertEqual(textJSON, """
    {
      "parts" : [
        {
          "text" : "hello",
          "thoughtSignature" : "sig-text"
        },
        {
          "text" : "empty",
          "thoughtSignature" : ""
        },
        {
          "text" : "unsigned"
        }
      ],
      "role" : "model"
    }
    """)
    XCTAssertEqual(decodedTextContent, textContent)
    let functionCallJSON = try XCTUnwrap(String(data: functionCallData, encoding: .utf8))
    XCTAssertEqual(functionCallJSON, """
    {
      "parts" : [
        {
          "functionCall" : {
            "args" : {
              "city" : "Toronto"
            },
            "id" : "call-1",
            "name" : "getWeather"
          },
          "thoughtSignature" : "sig-fn"
        }
      ],
      "role" : "model"
    }
    """)
    let decodedCall = try XCTUnwrap(decodedFunctionCallContent.parts.first as? FunctionCallPart)
    XCTAssertEqual(decodedCall.name, "getWeather")
    XCTAssertEqual(decodedCall.args, ["city": .string("Toronto")])
    XCTAssertEqual(decodedCall.functionId, "call-1")
    XCTAssertEqual(decodedCall.thoughtSignature, "sig-fn")
    XCTAssertFalse(decodedCall.isThought)
    XCTAssertEqual(decodedAllSignedContent, allSignedContent)
    XCTAssertEqual(
      decodedAllSignedContent.parts.map(\.thoughtSignature),
      ["s1", "s2", "s3", "s4", "s5", "s6"]
    )
    XCTAssertEqual((decodedAllSignedContent.parts[0] as? TextPart)?.thoughtSignature, "s1")
    XCTAssertEqual((decodedAllSignedContent.parts[1] as? InlineDataPart)?.thoughtSignature, "s2")
    XCTAssertEqual((decodedAllSignedContent.parts[2] as? FileDataPart)?.thoughtSignature, "s3")
    XCTAssertEqual((decodedAllSignedContent.parts[3] as? FunctionCallPart)?.thoughtSignature, "s4")
    XCTAssertEqual(
      (decodedAllSignedContent.parts[4] as? ExecutableCodePart)?.thoughtSignature,
      "s5"
    )
    let decodedResult = try XCTUnwrap(
      decodedAllSignedContent.parts[5] as? CodeExecutionResultPart
    )
    XCTAssertEqual(decodedResult.thoughtSignature, "s6")
    XCTAssertNil(decodedResult.output)
    let allSignedObject = try XCTUnwrap(
      JSONSerialization.jsonObject(with: allSignedData) as? [String: Any]
    )
    let allSignedParts = try XCTUnwrap(allSignedObject["parts"] as? [[String: Any]])
    let codeExecResultObject = try XCTUnwrap(
      allSignedParts[5]["codeExecutionResult"] as? [String: Any]
    )
    XCTAssertNil(codeExecResultObject["output"])
  }

  func testEquatable_thoughtSignature() {
    let data = Data([0x01, 0x02])

    assertThoughtSignatureEquality { TextPart("a", thoughtSignature: $0) }
    assertThoughtSignatureEquality {
      InlineDataPart(data: data, mimeType: "image/png", thoughtSignature: $0)
    }
    assertThoughtSignatureEquality {
      FileDataPart(uri: "gs://bucket/file", mimeType: "image/jpeg", thoughtSignature: $0)
    }
    assertThoughtSignatureEquality {
      FunctionCallPart(name: "f", args: [:], id: "1", thoughtSignature: $0)
    }
    assertThoughtSignatureEquality {
      ExecutableCodePart(language: .python, code: "1", thoughtSignature: $0)
    }
    assertThoughtSignatureEquality {
      CodeExecutionResultPart(outcome: .ok, output: "out", thoughtSignature: $0)
    }
  }

  // MARK: - Helpers

  /// Encodes and decodes a part directly, asserting its signature and omitted `_isThought` key.
  @discardableResult
  private func assertDirectRoundTrip<T: Part>(_ part: T, expectedSignature: String?,
                                              file: StaticString = #filePath,
                                              line: UInt = #line) throws -> T {
    let encodedData = try encoder.encode(part)
    let encodedObject = try XCTUnwrap(
      JSONSerialization.jsonObject(with: encodedData) as? [String: Any],
      file: file,
      line: line
    )
    if let expectedSignature {
      XCTAssertEqual(
        encodedObject["thoughtSignature"] as? String,
        expectedSignature,
        file: file,
        line: line
      )
    } else {
      XCTAssertNil(encodedObject["thoughtSignature"], file: file, line: line)
    }
    XCTAssertNil(encodedObject["_isThought"], file: file, line: line)
    let decoded = try decoder.decode(T.self, from: encodedData)
    XCTAssertEqual(decoded, part, file: file, line: line)
    XCTAssertFalse(decoded.isThought, file: file, line: line)
    return decoded
  }

  /// Asserts that `Equatable` distinguishes parts built with `make` by `thoughtSignature`.
  private func assertThoughtSignatureEquality<T: Equatable>(make: (String?) -> T,
                                                            file: StaticString = #filePath,
                                                            line: UInt = #line) {
    XCTAssertEqual(make("sig-1"), make("sig-1"), file: file, line: line)
    XCTAssertEqual(make(nil), make(nil), file: file, line: line)
    XCTAssertEqual(make(""), make(""), file: file, line: line)
    XCTAssertNotEqual(make("sig-1"), make("sig-2"), file: file, line: line)
    XCTAssertNotEqual(make("sig-1"), make(nil), file: file, line: line)
    XCTAssertNotEqual(make(""), make(nil), file: file, line: line)
  }

  /// A `Part` conformance defined outside of the SDK.
  private struct CustomPart: Part {
    var isThought: Bool { false }
    var thoughtSignature: String? { nil }
  }

  private static func bundle() -> Bundle {
    #if SWIFT_PACKAGE
      return Bundle.module
    #else // SWIFT_PACKAGE
      return Bundle(for: Self.self)
    #endif // SWIFT_PACKAGE
  }

  private static func blueSquareImage() throws -> String {
    let imageURL = bundle().url(forResource: "blue", withExtension: "png")!
    let imageData = try Data(contentsOf: imageURL)
    return imageData.base64EncodedString()
  }
}
