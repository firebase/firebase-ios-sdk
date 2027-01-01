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

@testable import FirebaseAILogic
import XCTest

final class InternalPartTests: XCTestCase {
  let decoder = JSONDecoder()
  let encoder = JSONEncoder()

  override func setUp() {
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
  }

  func testDecodeTextPartWithThought() throws {
    let json = """
    {
      "text": "This is a thought.",
      "thought": true
    }
    """
    let jsonData = try XCTUnwrap(json.data(using: .utf8))

    let part = try decoder.decode(InternalPart.self, from: jsonData)

    XCTAssertEqual(part.isThought, true)
    guard case let .text(text) = part.data else {
      XCTFail("Decoded part is not a text part.")
      return
    }
    XCTAssertEqual(text, "This is a thought.")
  }

  func testDecodeTextPartWithoutThought() throws {
    let json = """
    {
      "text": "This is not a thought."
    }
    """
    let jsonData = try XCTUnwrap(json.data(using: .utf8))

    let part = try decoder.decode(InternalPart.self, from: jsonData)

    XCTAssertNil(part.isThought)
    guard case let .text(text) = part.data else {
      XCTFail("Decoded part is not a text part.")
      return
    }
    XCTAssertEqual(text, "This is not a thought.")
  }

  func testDecodeInlineDataPartWithThought() throws {
    let imageBase64 =
      "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNk+P+/HgAFhAJ/wlseKgAAAABJRU5ErkJggg=="
    let mimeType = "image/png"
    let json = """
    {
      "inlineData": {
        "mimeType": "\(mimeType)",
        "data": "\(imageBase64)"
      },
      "thought": true
    }
    """
    let jsonData = try XCTUnwrap(json.data(using: .utf8))

    let part = try decoder.decode(InternalPart.self, from: jsonData)

    XCTAssertEqual(part.isThought, true)
    guard case let .inlineData(inlineData) = part.data else {
      XCTFail("Decoded part is not an inlineData part.")
      return
    }
    XCTAssertEqual(inlineData.mimeType, mimeType)
    XCTAssertEqual(inlineData.data, Data(base64Encoded: imageBase64))
  }

  func testDecodeInlineDataPartWithoutThought() throws {
    let imageBase64 = "aGVsbG8="
    let mimeType = "image/png"
    let json = """
    {
      "inlineData": {
        "mimeType": "\(mimeType)",
        "data": "\(imageBase64)"
      }
    }
    """
    let jsonData = try XCTUnwrap(json.data(using: .utf8))

    let part = try decoder.decode(InternalPart.self, from: jsonData)

    XCTAssertNil(part.isThought)
    guard case let .inlineData(inlineData) = part.data else {
      XCTFail("Decoded part is not an inlineData part.")
      return
    }
    XCTAssertEqual(inlineData.mimeType, mimeType)
    XCTAssertEqual(inlineData.data, Data(base64Encoded: imageBase64))
  }

  func testDecodeFileDataPartWithThought() throws {
    let uri = "file:///path/to/file.mp3"
    let mimeType = "audio/mpeg"
    let json = """
    {
      "fileData": {
        "fileUri": "\(uri)",
        "mimeType": "\(mimeType)"
      },
      "thought": true
    }
    """
    let jsonData = try XCTUnwrap(json.data(using: .utf8))

    let part = try decoder.decode(InternalPart.self, from: jsonData)

    XCTAssertEqual(part.isThought, true)
    guard case let .fileData(fileData) = part.data else {
      XCTFail("Decoded part is not a fileData part.")
      return
    }
    XCTAssertEqual(fileData.fileURI, uri)
    XCTAssertEqual(fileData.mimeType, mimeType)
  }

  func testDecodeFileDataPartWithoutThought() throws {
    let uri = "file:///path/to/file.mp3"
    let mimeType = "audio/mpeg"
    let json = """
    {
      "fileData": {
        "fileUri": "\(uri)",
        "mimeType": "\(mimeType)"
      }
    }
    """
    let jsonData = try XCTUnwrap(json.data(using: .utf8))

    let part = try decoder.decode(InternalPart.self, from: jsonData)

    XCTAssertNil(part.isThought)
    guard case let .fileData(fileData) = part.data else {
      XCTFail("Decoded part is not a fileData part.")
      return
    }
    XCTAssertEqual(fileData.fileURI, uri)
    XCTAssertEqual(fileData.mimeType, mimeType)
  }

  func testDecodeFunctionCallPartWithThoughtSignature() throws {
    let functionName = "someFunction"
    let expectedThoughtSignature = "some_signature"
    let json = """
    {
      "functionCall": {
        "name": "\(functionName)",
        "args": {
          "arg1": "value1"
        },
      },
      "thoughtSignature": "\(expectedThoughtSignature)"
    }
    """
    let jsonData = try XCTUnwrap(json.data(using: .utf8))

    let part = try decoder.decode(InternalPart.self, from: jsonData)

    let thoughtSignature = try XCTUnwrap(part.thoughtSignature)
    XCTAssertEqual(thoughtSignature, expectedThoughtSignature)
    XCTAssertNil(part.isThought)
    guard case let .functionCall(functionCall) = part.data else {
      XCTFail("Decoded part is not a functionCall part.")
      return
    }
    XCTAssertEqual(functionCall.name, functionName)
    XCTAssertEqual(functionCall.args, ["arg1": .string("value1")])
  }

  func testDecodeFunctionCallPartWithoutThoughtSignature() throws {
    let functionName = "someFunction"
    let json = """
    {
      "functionCall": {
        "name": "\(functionName)",
        "args": {
          "arg1": "value1"
        }
      }
    }
    """
    let jsonData = try XCTUnwrap(json.data(using: .utf8))

    let part = try decoder.decode(InternalPart.self, from: jsonData)

    XCTAssertNil(part.isThought)
    XCTAssertNil(part.thoughtSignature)
    guard case let .functionCall(functionCall) = part.data else {
      XCTFail("Decoded part is not a functionCall part.")
      return
    }
    XCTAssertEqual(functionCall.name, functionName)
    XCTAssertEqual(functionCall.args, ["arg1": .string("value1")])
  }

  func testDecodeFunctionCallPartWithoutArgs() throws {
    let functionName = "someFunction"
    let json = """
    {
      "functionCall": {
        "name": "\(functionName)"
      }
    }
    """
    let jsonData = try XCTUnwrap(json.data(using: .utf8))

    let part = try decoder.decode(InternalPart.self, from: jsonData)

    XCTAssertNil(part.isThought)
    XCTAssertNil(part.thoughtSignature)
    guard case let .functionCall(functionCall) = part.data else {
      XCTFail("Decoded part is not a functionCall part.")
      return
    }
    XCTAssertEqual(functionCall.name, functionName)
    XCTAssertEqual(functionCall.args, JSONObject())
  }

  func testDecodeFunctionResponsePartWithThought() throws {
    let functionName = "someFunction"
    let json = """
    {
      "functionResponse": {
        "name": "\(functionName)",
        "response": {
          "output": "someValue"
        }
      },
      "thought": true
    }
    """
    let jsonData = try XCTUnwrap(json.data(using: .utf8))

    let part = try decoder.decode(InternalPart.self, from: jsonData)

    XCTAssertEqual(part.isThought, true)
    guard case let .functionResponse(functionResponse) = part.data else {
      XCTFail("Decoded part is not a functionResponse part.")
      return
    }
    XCTAssertEqual(functionResponse.name, functionName)
    XCTAssertEqual(functionResponse.response, ["output": .string("someValue")])
  }

  func testDecodeFunctionResponsePartWithoutThought() throws {
    let functionName = "someFunction"
    let json = """
    {
      "functionResponse": {
        "name": "\(functionName)",
        "response": {
          "output": "someValue"
        }
      }
    }
    """
    let jsonData = try XCTUnwrap(json.data(using: .utf8))

    let part = try decoder.decode(InternalPart.self, from: jsonData)

    XCTAssertNil(part.isThought)
    guard case let .functionResponse(functionResponse) = part.data else {
      XCTFail("Decoded part is not a functionResponse part.")
      return
    }
    XCTAssertEqual(functionResponse.name, functionName)
    XCTAssertEqual(functionResponse.response, ["output": .string("someValue")])
  }

  func testDecodeExecutableCodePartWithThought() throws {
    let json = """
    {
      "executableCode": {
        "language": "PYTHON",
        "code": "print('hello')"
      },
      "thought": true
    }
    """
    let jsonData = try XCTUnwrap(json.data(using: .utf8))

    let part = try decoder.decode(InternalPart.self, from: jsonData)

    XCTAssertEqual(part.isThought, true)
    guard case let .executableCode(executableCode) = part.data else {
      XCTFail("Decoded part is not an executableCode part.")
      return
    }
    XCTAssertEqual(executableCode.language, .init(kind: .python))
    XCTAssertEqual(executableCode.code, "print('hello')")
  }

  func testDecodeExecutableCodePartWithoutThought() throws {
    let json = """
    {
      "executableCode": {
        "language": "PYTHON",
        "code": "print('hello')"
      }
    }
    """
    let jsonData = try XCTUnwrap(json.data(using: .utf8))

    let part = try decoder.decode(InternalPart.self, from: jsonData)

    XCTAssertNil(part.isThought)
    guard case let .executableCode(executableCode) = part.data else {
      XCTFail("Decoded part is not an executableCode part.")
      return
    }
    XCTAssertEqual(executableCode.language, .init(kind: .python))
    XCTAssertEqual(executableCode.code, "print('hello')")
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

    let part = try decoder.decode(InternalPart.self, from: jsonData)

    XCTAssertNil(part.isThought)
    guard case let .executableCode(executableCode) = part.data else {
      XCTFail("Decoded part is not an executableCode part.")
      return
    }
    XCTAssertNil(executableCode.language)
    XCTAssertEqual(executableCode.code, "print('hello')")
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

    let part = try decoder.decode(InternalPart.self, from: jsonData)

    XCTAssertNil(part.isThought)
    guard case let .executableCode(executableCode) = part.data else {
      XCTFail("Decoded part is not an executableCode part.")
      return
    }
    XCTAssertEqual(executableCode.language, .init(kind: .python))
    XCTAssertNil(executableCode.code)
  }

  func testDecodeExecutableCodePart_missingLanguageAndCode() throws {
    let json = """
    {
      "executableCode": {}
    }
    """
    let jsonData = try XCTUnwrap(json.data(using: .utf8))

    let part = try decoder.decode(InternalPart.self, from: jsonData)

    XCTAssertNil(part.isThought)
    guard case let .executableCode(executableCode) = part.data else {
      XCTFail("Decoded part is not an executableCode part.")
      return
    }
    XCTAssertNil(executableCode.language)
    XCTAssertNil(executableCode.code)
  }

  func testDecodeCodeExecutionResultPartWithThought() throws {
    let json = """
    {
      "codeExecutionResult": {
        "outcome": "OUTCOME_OK",
        "output": "hello"
      },
      "thought": true
    }
    """
    let jsonData = try XCTUnwrap(json.data(using: .utf8))

    let part = try decoder.decode(InternalPart.self, from: jsonData)

    XCTAssertEqual(part.isThought, true)
    guard case let .codeExecutionResult(codeExecutionResult) = part.data else {
      XCTFail("Decoded part is not a codeExecutionResult part.")
      return
    }
    XCTAssertEqual(codeExecutionResult.outcome, .init(kind: .ok))
    XCTAssertEqual(codeExecutionResult.output, "hello")
  }

  func testDecodeCodeExecutionResultPartWithoutThought() throws {
    let json = """
    {
      "codeExecutionResult": {
        "outcome": "OUTCOME_OK",
        "output": "hello"
      }
    }
    """
    let jsonData = try XCTUnwrap(json.data(using: .utf8))

    let part = try decoder.decode(InternalPart.self, from: jsonData)

    XCTAssertNil(part.isThought)
    guard case let .codeExecutionResult(codeExecutionResult) = part.data else {
      XCTFail("Decoded part is not a codeExecutionResult part.")
      return
    }
    XCTAssertEqual(codeExecutionResult.outcome, .init(kind: .ok))
    XCTAssertEqual(codeExecutionResult.output, "hello")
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

    let part = try decoder.decode(InternalPart.self, from: jsonData)

    XCTAssertNil(part.isThought)
    guard case let .codeExecutionResult(codeExecutionResult) = part.data else {
      XCTFail("Decoded part is not a codeExecutionResult part.")
      return
    }
    XCTAssertNil(codeExecutionResult.outcome)
    XCTAssertEqual(codeExecutionResult.output, "hello")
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

    let part = try decoder.decode(InternalPart.self, from: jsonData)

    XCTAssertNil(part.isThought)
    guard case let .codeExecutionResult(codeExecutionResult) = part.data else {
      XCTFail("Decoded part is not a codeExecutionResult part.")
      return
    }
    XCTAssertEqual(codeExecutionResult.outcome, .init(kind: .ok))
    XCTAssertNil(codeExecutionResult.output)
  }

  func testDecodeCodeExecutionResultPart_missingOutcomeAndOutput() throws {
    let json = """
    {
      "codeExecutionResult": {}
    }
    """
    let jsonData = try XCTUnwrap(json.data(using: .utf8))

    let part = try decoder.decode(InternalPart.self, from: jsonData)

    XCTAssertNil(part.isThought)
    guard case let .codeExecutionResult(codeExecutionResult) = part.data else {
      XCTFail("Decoded part is not a codeExecutionResult part.")
      return
    }
    XCTAssertNil(codeExecutionResult.outcome)
    XCTAssertNil(codeExecutionResult.output)
  }

  func testDecodeTextPartWithSpeechMetadata() throws {
    let json = """
    {
      "text": "Have a wonderful day!",
      "speechMetadata": {
        "speaker": "Joe",
        "style": "cheerful and friendly"
      }
    }
    """
    let jsonData = try XCTUnwrap(json.data(using: .utf8))

    let part = try decoder.decode(InternalPart.self, from: jsonData)

    XCTAssertNil(part.isThought)
    guard case let .text(text) = part.data else {
      XCTFail("Decoded part is not a text part.")
      return
    }
    XCTAssertEqual(text, "Have a wonderful day!")
    XCTAssertEqual(
      part.speechMetadata,
      SpeechMetadata(speaker: "Joe", style: "cheerful and friendly")
    )
  }

  func testDecodeTextPartWithSpeechMetadata_speakerOnly() throws {
    let json = """
    {
      "text": "How's it going today Jane?",
      "speechMetadata": {
        "speaker": "Joe"
      }
    }
    """
    let jsonData = try XCTUnwrap(json.data(using: .utf8))

    let part = try decoder.decode(InternalPart.self, from: jsonData)

    XCTAssertNil(part.isThought)
    guard case let .text(text) = part.data else {
      XCTFail("Decoded part is not a text part.")
      return
    }
    XCTAssertEqual(text, "How's it going today Jane?")
    XCTAssertEqual(part.speechMetadata, SpeechMetadata(speaker: "Joe"))
  }

  func testDecodeTextPartWithSpeechMetadata_styleOnly() throws {
    let json = """
    {
      "text": "Have a wonderful day!",
      "speechMetadata": {
        "style": "cheerful and friendly"
      }
    }
    """
    let jsonData = try XCTUnwrap(json.data(using: .utf8))

    let part = try decoder.decode(InternalPart.self, from: jsonData)

    XCTAssertNil(part.isThought)
    guard case let .text(text) = part.data else {
      XCTFail("Decoded part is not a text part.")
      return
    }
    XCTAssertEqual(text, "Have a wonderful day!")
    XCTAssertEqual(part.speechMetadata, SpeechMetadata(style: "cheerful and friendly"))
  }

  func testDecodeTextPartWithSpeechMetadata_empty() throws {
    let json = """
    {
      "text": "Have a wonderful day!",
      "speechMetadata": {}
    }
    """
    let jsonData = try XCTUnwrap(json.data(using: .utf8))

    let part = try decoder.decode(InternalPart.self, from: jsonData)

    XCTAssertNil(part.isThought)
    guard case let .text(text) = part.data else {
      XCTFail("Decoded part is not a text part.")
      return
    }
    XCTAssertEqual(text, "Have a wonderful day!")
    XCTAssertEqual(part.speechMetadata, SpeechMetadata())
  }

  func testEncodeTextPartWithSpeechMetadata() throws {
    let part = InternalPart(
      .text("Have a wonderful day!"),
      speechMetadata: SpeechMetadata(speaker: "Joe", style: "cheerful and friendly"),
      isThought: nil,
      thoughtSignature: nil
    )

    let jsonData = try encoder.encode(part)

    let json = try XCTUnwrap(String(data: jsonData, encoding: .utf8))
    XCTAssertEqual(json, """
    {
      "speechMetadata" : {
        "speaker" : "Joe",
        "style" : "cheerful and friendly"
      },
      "text" : "Have a wonderful day!"
    }
    """)
  }

  func testEncodeTextPartWithSpeechMetadata_speakerOnly() throws {
    let part = InternalPart(
      .text("How's it going today Jane?"),
      speechMetadata: SpeechMetadata(speaker: "Joe"),
      isThought: nil,
      thoughtSignature: nil
    )

    let jsonData = try encoder.encode(part)

    let json = try XCTUnwrap(String(data: jsonData, encoding: .utf8))
    XCTAssertEqual(json, """
    {
      "speechMetadata" : {
        "speaker" : "Joe"
      },
      "text" : "How's it going today Jane?"
    }
    """)
  }

  func testEncodeTextPartWithSpeechMetadata_styleOnly() throws {
    let part = InternalPart(
      .text("Have a wonderful day!"),
      speechMetadata: SpeechMetadata(style: "cheerful and friendly"),
      isThought: nil,
      thoughtSignature: nil
    )

    let jsonData = try encoder.encode(part)

    let json = try XCTUnwrap(String(data: jsonData, encoding: .utf8))
    XCTAssertEqual(json, """
    {
      "speechMetadata" : {
        "style" : "cheerful and friendly"
      },
      "text" : "Have a wonderful day!"
    }
    """)
  }

  func testEncodeTextPartWithSpeechMetadata_empty() throws {
    let part = InternalPart(
      .text("Have a wonderful day!"),
      speechMetadata: SpeechMetadata(),
      isThought: nil,
      thoughtSignature: nil
    )

    let jsonData = try encoder.encode(part)

    let json = try XCTUnwrap(String(data: jsonData, encoding: .utf8))
    XCTAssertEqual(json, """
    {
      "speechMetadata" : {

      },
      "text" : "Have a wonderful day!"
    }
    """)
  }

  func testEncodeTextPartWithThoughtSignature() throws {
    let part = InternalPart(.text("hello"), isThought: nil, thoughtSignature: "sig")

    let jsonData = try encoder.encode(part)

    let json = try XCTUnwrap(String(data: jsonData, encoding: .utf8))
    XCTAssertEqual(json, """
    {
      "text" : "hello",
      "thoughtSignature" : "sig"
    }
    """)
  }

  func testEncodeTextPart_nilThoughtSignatureOmitted() throws {
    let part = InternalPart(.text("hello"), isThought: nil, thoughtSignature: nil)

    let jsonData = try encoder.encode(part)

    let json = try XCTUnwrap(String(data: jsonData, encoding: .utf8))
    XCTAssertEqual(json, """
    {
      "text" : "hello"
    }
    """)
  }

  func testDecodeAndEncodeTextPart_nullThoughtSignatureOmitted() throws {
    let json = """
    {
      "text": "hello",
      "thoughtSignature": null
    }
    """
    let jsonData = try XCTUnwrap(json.data(using: .utf8))

    let part = try decoder.decode(InternalPart.self, from: jsonData)
    let encodedData = try encoder.encode(part)

    XCTAssertNil(part.thoughtSignature)
    XCTAssertNil(part.isThought)
    let encodedJSON = try XCTUnwrap(String(data: encodedData, encoding: .utf8))
    XCTAssertEqual(encodedJSON, """
    {
      "text" : "hello"
    }
    """)
  }

  func testEncodeAndDecodeTextPart_emptyThoughtSignaturePreservedVerbatim() throws {
    let part = InternalPart(.text("hello"), isThought: nil, thoughtSignature: "")

    let encodedData = try encoder.encode(part)
    let decoded = try decoder.decode(InternalPart.self, from: encodedData)

    let encodedJSON = try XCTUnwrap(String(data: encodedData, encoding: .utf8))
    XCTAssertEqual(encodedJSON, """
    {
      "text" : "hello",
      "thoughtSignature" : ""
    }
    """)
    XCTAssertEqual(decoded.thoughtSignature, "")
    XCTAssertNil(decoded.isThought)
  }

  func testEncodeCodeExecutionResultPart_nilOutputWithThoughtSignature() throws {
    let part = InternalPart(
      .codeExecutionResult(CodeExecutionResult(outcome: .init(kind: .ok), output: nil)),
      isThought: nil,
      thoughtSignature: "sig"
    )

    let jsonData = try encoder.encode(part)

    let json = try XCTUnwrap(String(data: jsonData, encoding: .utf8))
    XCTAssertEqual(json, """
    {
      "codeExecutionResult" : {
        "outcome" : "OUTCOME_OK"
      },
      "thoughtSignature" : "sig"
    }
    """)
  }

  func testModelContent_functionCallWithThoughtSignature_wireRoundTrip() throws {
    let content = ModelContent(
      role: "model",
      parts: [
        FunctionCallPart(
          name: "someFunction",
          args: ["arg1": .string("value1")],
          id: "call-1",
          thoughtSignature: "some_signature"
        ),
      ]
    )

    let jsonData = try encoder.encode(content)
    let decodedContent = try decoder.decode(ModelContent.self, from: jsonData)

    let json = try XCTUnwrap(String(data: jsonData, encoding: .utf8))
    XCTAssertEqual(json, """
    {
      "parts" : [
        {
          "functionCall" : {
            "args" : {
              "arg1" : "value1"
            },
            "id" : "call-1",
            "name" : "someFunction"
          },
          "thoughtSignature" : "some_signature"
        }
      ],
      "role" : "model"
    }
    """)
    let part = try XCTUnwrap(decodedContent.parts.first as? FunctionCallPart)
    XCTAssertEqual(part.name, "someFunction")
    XCTAssertEqual(part.args, ["arg1": .string("value1")])
    XCTAssertEqual(part.functionId, "call-1")
    XCTAssertEqual(part.thoughtSignature, "some_signature")
    XCTAssertFalse(part.isThought)
  }

  func testEncodeUnsupportedPart_doesNotCrash() throws {
    let json = """
    {
      "futurePartType": {"key": "value"},
      "thought": true,
      "thoughtSignature": "sig"
    }
    """
    let jsonData = try XCTUnwrap(json.data(using: .utf8))
    let part = try decoder.decode(InternalPart.self, from: jsonData)
    XCTAssertNil(part.data)

    // Parts received from the server are sent back as history in chat sessions.
    let encodedData = try JSONEncoder().encode(part)

    let encodedJSON = try XCTUnwrap(
      JSONSerialization.jsonObject(with: encodedData) as? [String: Any]
    )
    XCTAssertEqual(encodedJSON.count, 2)
    XCTAssertEqual(encodedJSON["thought"] as? Bool, true)
    XCTAssertEqual(encodedJSON["thoughtSignature"] as? String, "sig")
  }
}
