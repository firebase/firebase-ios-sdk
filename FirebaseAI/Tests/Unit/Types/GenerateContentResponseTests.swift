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

@testable import FirebaseAILogic
import XCTest

final class GenerateContentResponseTests: XCTestCase {
  let jsonDecoder = JSONDecoder()

  // MARK: - GenerateContentResponse Computed Properties

  func testGenerateContentResponse_inlineDataParts_success() throws {
    let imageData = Data("sample image data".utf8)
    let inlineDataPart = InlineDataPart(data: imageData, mimeType: "image/png")
    let textPart = TextPart("This is the text part.")
    let modelContent = ModelContent(parts: [textPart, inlineDataPart])
    let candidate = Candidate(
      content: modelContent,
      safetyRatings: [],
      finishReason: nil,
      citationMetadata: nil
    )
    let response = GenerateContentResponse(candidates: [candidate])

    let inlineParts = response.inlineDataParts

    XCTAssertFalse(inlineParts.isEmpty, "inlineDataParts should not be empty.")
    XCTAssertEqual(inlineParts.count, 1, "There should be exactly one InlineDataPart.")
    let firstInlinePart = try XCTUnwrap(inlineParts.first, "Could not get the first inline part.")
    XCTAssertEqual(firstInlinePart.mimeType, inlineDataPart.mimeType, "MimeType should match.")
    XCTAssertEqual(firstInlinePart.data, imageData)
    XCTAssertEqual(response.text, textPart.text)
    XCTAssertTrue(response.functionCalls.isEmpty, "functionCalls should be empty.")
  }

  func testGenerateContentResponse_inlineDataParts_multipleInlineDataParts_success() throws {
    let imageData1 = Data("sample image data 1".utf8)
    let inlineDataPart1 = InlineDataPart(data: imageData1, mimeType: "image/png")
    let imageData2 = Data("sample image data 2".utf8)
    let inlineDataPart2 = InlineDataPart(data: imageData2, mimeType: "image/jpeg")
    let modelContent = ModelContent(parts: [inlineDataPart1, inlineDataPart2])
    let candidate = Candidate(
      content: modelContent,
      safetyRatings: [],
      finishReason: nil,
      citationMetadata: nil
    )
    let response = GenerateContentResponse(candidates: [candidate])

    let inlineParts = response.inlineDataParts

    XCTAssertFalse(inlineParts.isEmpty, "inlineDataParts should not be empty.")
    XCTAssertEqual(inlineParts.count, 2, "There should be exactly two InlineDataParts.")
    let firstInlinePart = try XCTUnwrap(inlineParts.first, "Could not get the first inline part.")
    XCTAssertEqual(firstInlinePart.mimeType, inlineDataPart1.mimeType, "MimeType should match.")
    XCTAssertEqual(firstInlinePart.data, imageData1)
    let secondInlinePart = try XCTUnwrap(inlineParts.last, "Could not get the second inline part.")
    XCTAssertEqual(secondInlinePart.mimeType, inlineDataPart2.mimeType, "MimeType should match.")
    XCTAssertEqual(secondInlinePart.data, imageData2)
    XCTAssertNil(response.text)
    XCTAssertTrue(response.functionCalls.isEmpty, "functionCalls should be empty.")
  }

  func testGenerateContentResponse_inlineDataParts_noInlineData() throws {
    let textPart = TextPart("This is the text part.")
    let functionCallPart = FunctionCallPart(name: "testFunc", args: [:])
    let modelContent = ModelContent(parts: [textPart, functionCallPart])
    let candidate = Candidate(
      content: modelContent,
      safetyRatings: [],
      finishReason: nil,
      citationMetadata: nil
    )
    let response = GenerateContentResponse(candidates: [candidate])

    let inlineParts = response.inlineDataParts

    XCTAssertTrue(inlineParts.isEmpty, "inlineDataParts should be empty.")
    XCTAssertEqual(response.text, "This is the text part.")
    XCTAssertEqual(response.functionCalls.count, 1)
    XCTAssertEqual(response.functionCalls.first?.name, "testFunc")
  }

  func testGenerateContentResponse_inlineDataParts_noCandidates() throws {
    let response = GenerateContentResponse(candidates: [])

    let inlineParts = response.inlineDataParts

    XCTAssertTrue(
      inlineParts.isEmpty,
      "inlineDataParts should be empty when there are no candidates."
    )
    XCTAssertNil(response.text, "Text should be nil when there are no candidates.")
    XCTAssertTrue(
      response.functionCalls.isEmpty,
      "functionCalls should be empty when there are no candidates."
    )
  }

  func testGenerateContentResponse_audioTranscriptionParts_excludesThoughtsAndTextStaysNil() {
    let thoughtTranscription = AudioTranscriptionPart(
      AudioTranscription(text: "Internal reasoning", speakerLabel: "Speaker 1"),
      isThought: true,
      thoughtSignature: nil
    )
    let transcriptPart = AudioTranscriptionPart(
      text: "Hello there.",
      speakerLabel: "Speaker 1",
      words: [WordTimestamp(word: "Hello", startOffset: 0.16, endOffset: 0.48)]
    )
    let secondCandidatePart = AudioTranscriptionPart(text: "Second candidate", speakerLabel: "S2")
    let firstCandidate = Candidate(
      content: ModelContent(parts: [thoughtTranscription, transcriptPart]),
      safetyRatings: [],
      finishReason: .stop,
      citationMetadata: nil
    )
    let secondCandidate = Candidate(
      content: ModelContent(parts: [secondCandidatePart]),
      safetyRatings: [],
      finishReason: .stop,
      citationMetadata: nil
    )
    let response = GenerateContentResponse(candidates: [firstCandidate, secondCandidate])
    var loggedCodes: [AILog.MessageCode] = []
    AILog.logInterceptor = { _, code, _ in
      loggedCodes.append(code)
    }
    defer { AILog.logInterceptor = nil }

    let transcriptionParts = response.audioTranscriptionParts
    let text = response.text

    XCTAssertEqual(transcriptionParts, [transcriptPart])
    XCTAssertNil(text)
    XCTAssertEqual(loggedCodes, [.generateContentResponseNoText])
  }

  func testGenerateContentResponse_audioTranscriptionParts_noCandidatesLogsError() {
    var loggedCodes: [AILog.MessageCode] = []
    AILog.logInterceptor = { _, code, _ in
      loggedCodes.append(code)
    }
    defer { AILog.logInterceptor = nil }
    let response = GenerateContentResponse(candidates: [])

    let transcriptionParts = response.audioTranscriptionParts

    XCTAssertTrue(transcriptionParts.isEmpty)
    XCTAssertEqual(loggedCodes, [.generateContentResponseNoCandidates])
  }

  func testGenerateContentResponse_noCandidates_logging() throws {
    var loggedCodes: [AILog.MessageCode] = []
    AILog.logInterceptor = { level, code, message in
      loggedCodes.append(code)
    }

    let response = GenerateContentResponse(candidates: [])

    _ = response.text
    XCTAssertTrue(loggedCodes.contains(.generateContentResponseNoCandidates))

    loggedCodes.removeAll()
    _ = response.thoughtSummary
    XCTAssertTrue(loggedCodes.contains(.generateContentResponseNoCandidates))
  }

  func testGenerateContentResponse_textIsThought_logging() throws {
    var loggedCodes: [AILog.MessageCode] = []
    AILog.logInterceptor = { level, code, message in
      loggedCodes.append(code)
    }

    let imageData = Data("sample image data".utf8)
    let inlineDataPart = InlineDataPart(data: imageData, mimeType: "image/png")
    let candidate = Candidate(
      content: ModelContent(parts: [inlineDataPart]),
      safetyRatings: [],
      finishReason: nil,
      citationMetadata: nil
    )
    let response = GenerateContentResponse(candidates: [candidate])

    _ = response.text
    XCTAssertTrue(loggedCodes.contains(.generateContentResponseNoText))

    loggedCodes.removeAll()
    _ = response.thoughtSummary
    XCTAssertTrue(loggedCodes.contains(.generateContentResponseNoText))
  }

  func testGenerateContentResponse_thoughtSummary_success() throws {
    let thoughtPart = TextPart("This is a thought.", isThought: true, thoughtSignature: nil)
    let modelContent = ModelContent(parts: [thoughtPart])
    let candidate = Candidate(
      content: modelContent,
      safetyRatings: [],
      finishReason: nil,
      citationMetadata: nil
    )
    let response = GenerateContentResponse(candidates: [candidate])

    XCTAssertEqual(response.thoughtSummary, "This is a thought.")
  }

  func testGenerateContentResponse_text_success() throws {
    let textPart = TextPart("This is text.", isThought: false, thoughtSignature: nil)
    let modelContent = ModelContent(parts: [textPart])
    let candidate = Candidate(
      content: modelContent,
      safetyRatings: [],
      finishReason: nil,
      citationMetadata: nil
    )
    let response = GenerateContentResponse(candidates: [candidate])

    XCTAssertEqual(response.text, "This is text.")
  }

  func testGenerateContentResponse_internalAccessor_doesNotLog() throws {
    var loggedCodes: [AILog.MessageCode] = []
    AILog.logInterceptor = { level, code, message in
      loggedCodes.append(code)
    }

    // Case 1: No candidates
    let noCandidatesResponse = GenerateContentResponse(candidates: [])
    _ = noCandidatesResponse.text(isThought: false)
    _ = noCandidatesResponse.text(isThought: true)
    XCTAssertTrue(loggedCodes.isEmpty)

    // Case 2: No text parts
    let imageData = Data("sample image data".utf8)
    let inlineDataPart = InlineDataPart(data: imageData, mimeType: "image/png")
    let candidate = Candidate(
      content: ModelContent(parts: [inlineDataPart]),
      safetyRatings: [],
      finishReason: nil,
      citationMetadata: nil
    )
    let noTextResponse = GenerateContentResponse(candidates: [candidate])
    _ = noTextResponse.text(isThought: false)
    _ = noTextResponse.text(isThought: true)
    XCTAssertTrue(loggedCodes.isEmpty)
  }

  // MARK: - Decoding Tests

  func testDecodeCandidate_emptyURLMetadata_urlContextMetadataIsNil() throws {
    let json = """
    {
      "content": { "role": "model", "parts": [ { "text": "Some text." } ] },
      "finishReason": "STOP",
      "urlContextMetadata": { "urlMetadata": [] }
    }
    """
    let jsonData = try XCTUnwrap(json.data(using: .utf8))

    let candidate = try jsonDecoder.decode(Candidate.self, from: jsonData)

    XCTAssertNil(
      candidate.urlContextMetadata,
      "urlContextMetadata should be nil if the `urlMetadata` array is empty in the candidate."
    )
    XCTAssertEqual(candidate.content.role, "model")
    let part = try XCTUnwrap(candidate.content.parts.first)
    let textPart = try XCTUnwrap(part as? TextPart)
    XCTAssertEqual(textPart.text, "Some text.")
    XCTAssertFalse(textPart.isThought)
    XCTAssertEqual(candidate.finishReason, .stop)
  }

  func testDecodeCandidate_missingURLMetadata_urlContextMetadataIsNil() throws {
    let json = """
    {
      "content": { "role": "model", "parts": [ { "text": "Some text." } ] },
      "finishReason": "STOP"
    }
    """
    let jsonData = try XCTUnwrap(json.data(using: .utf8))

    let candidate = try jsonDecoder.decode(Candidate.self, from: jsonData)

    XCTAssertNil(
      candidate.urlContextMetadata,
      "urlContextMetadata should be nil if `urlMetadata` is not provided in the candidate."
    )
    XCTAssertEqual(candidate.content.role, "model")
    let part = try XCTUnwrap(candidate.content.parts.first)
    let textPart = try XCTUnwrap(part as? TextPart)
    XCTAssertEqual(textPart.text, "Some text.")
    XCTAssertFalse(textPart.isThought)
    XCTAssertEqual(candidate.finishReason, .stop)
  }

  func testDecodeCandidate_withFinishMessage() throws {
    let json = """
    {
      "content": { "role": "model", "parts": [ { "text": "Some text." } ] },
      "finishReason": "STOP",
      "finishMessage": "Stopped due to something."
    }
    """
    let jsonData = try XCTUnwrap(json.data(using: .utf8))

    let candidate = try jsonDecoder.decode(Candidate.self, from: jsonData)

    XCTAssertEqual(candidate.finishMessage, "Stopped due to something.")
    XCTAssertEqual(candidate.finishReason, .stop)
  }

  func testDecodeGenerateContentResponse_withModelVersion() throws {
    let json = """
    {
      "candidates": [],
      "modelVersion": "gemini-2.5-flash"
    }
    """
    let jsonData = try XCTUnwrap(json.data(using: .utf8))

    let response = try jsonDecoder.decode(GenerateContentResponse.self, from: jsonData)

    XCTAssertEqual(response.modelVersion, "gemini-2.5-flash")
  }

  func testDecodeGenerateContentResponse_withoutModelVersion() throws {
    let json = """
    {
      "candidates": []
    }
    """
    let jsonData = try XCTUnwrap(json.data(using: .utf8))

    let response = try jsonDecoder.decode(GenerateContentResponse.self, from: jsonData)

    XCTAssertEqual(response.modelVersion, GenerateContentResponse.unknownModelVersion)
  }

  func testDecodeGenerateContentResponse_withOnlyUsageMetadata() throws {
    let json = """
    {
      "usageMetadata": {
        "promptTokenCount": 10,
        "candidatesTokenCount": 20,
        "totalTokenCount": 30
      },
      "modelVersion": "gemini-2.5-flash"
    }
    """
    let jsonData = try XCTUnwrap(json.data(using: .utf8))

    let response = try jsonDecoder.decode(GenerateContentResponse.self, from: jsonData)

    XCTAssertEqual(response.modelVersion, "gemini-2.5-flash")
    XCTAssertEqual(response.usageMetadata?.promptTokenCount, 10)
    XCTAssertEqual(response.usageMetadata?.candidatesTokenCount, 20)
    XCTAssertEqual(response.usageMetadata?.totalTokenCount, 30)
    XCTAssertTrue(response.candidates.isEmpty)
  }

  func testDecodeGenerateContentResponse_missingRequiredKeys_throwsError() throws {
    let json = """
    {
      "responseId": "test-response-id",
      "modelVersion": "gemini-2.5-flash"
    }
    """
    let jsonData = try XCTUnwrap(json.data(using: .utf8))

    XCTAssertThrowsError(try jsonDecoder.decode(
      GenerateContentResponse.self,
      from: jsonData
    )) { error in
      guard case let DecodingError.dataCorrupted(context) = error else {
        XCTFail("Expected DecodingError.dataCorrupted, got \(error)")
        return
      }
      XCTAssertEqual(context.codingPath.count, 0)
      XCTAssertTrue(context.debugDescription.contains("Failed to decode GenerateContentResponse"))
      XCTAssertTrue(context.debugDescription.contains(
        "missing keys 'candidates', 'promptFeedback' or 'usageMetadata'"
      ))
      XCTAssertTrue(context.debugDescription.contains("Found keys: modelVersion, responseId"))
    }
  }

  func testDecodeGenerateContentResponse_missingCitationEndIndex_success() throws {
    let json = """
    {
      "candidates": [
        {
          "content": { "role": "model", "parts": [ { "text": "Some text." } ] },
          "finishReason": "STOP",
          "citationMetadata": {
            "citations": [
              {
                "uri": "https://example.com/source"
              }
            ]
          }
        }
      ]
    }
    """
    let jsonData = try XCTUnwrap(json.data(using: .utf8))

    let response = try jsonDecoder.decode(GenerateContentResponse.self, from: jsonData)

    XCTAssertEqual(response.candidates.count, 1)
    let candidate = try XCTUnwrap(response.candidates.first)
    let citation = try XCTUnwrap(candidate.citationMetadata?.citations.first)
    XCTAssertEqual(citation.uri, "https://example.com/source")
    XCTAssertEqual(citation.endIndex, 0)
    XCTAssertEqual(citation.startIndex, 0)
  }

  func testDecodeGenerateContentResponse_emptyCitation_success() throws {
    let json = """
    {
      "candidates": [
        {
          "content": { "role": "model", "parts": [ { "text": "Some text." } ] },
          "finishReason": "STOP",
          "citationMetadata": {
            "citations": [
              {}
            ]
          }
        }
      ]
    }
    """
    let jsonData = try XCTUnwrap(json.data(using: .utf8))

    let response = try jsonDecoder.decode(GenerateContentResponse.self, from: jsonData)

    XCTAssertEqual(response.candidates.count, 1)
    let candidate = try XCTUnwrap(response.candidates.first)
    let citations = try XCTUnwrap(candidate.citationMetadata?.citations)
    XCTAssertTrue(citations.isEmpty)
  }

  // MARK: - Candidate.isEmpty

  func testCandidateIsEmpty_allEmpty_isTrue() throws {
    let candidate = Candidate(
      content: ModelContent(parts: []),
      safetyRatings: [],
      finishReason: nil,
      citationMetadata: nil,
      groundingMetadata: nil,
      urlContextMetadata: nil
    )

    XCTAssertTrue(candidate.isEmpty, "A candidate with no content should be empty.")
  }

  func testCandidateIsEmpty_withURLContextMetadata_isFalse() throws {
    let urlMetadata = try URLMetadata(
      retrievedURL: XCTUnwrap(URL(string: "https://google.com")),
      retrievalStatus: .success
    )
    let urlContextMetadata = URLContextMetadata(urlMetadata: [urlMetadata])
    let candidate = Candidate(
      content: ModelContent(parts: []),
      safetyRatings: [],
      finishReason: nil,
      citationMetadata: nil,
      groundingMetadata: nil,
      urlContextMetadata: urlContextMetadata
    )

    XCTAssertFalse(
      candidate.isEmpty,
      "A candidate with only `urlContextMetadata` should not be empty."
    )
  }

  func testCandidateIsEmpty_withFinishMessage_isFalse() throws {
    let candidate = Candidate(
      content: ModelContent(parts: []),
      safetyRatings: [],
      finishReason: nil,
      citationMetadata: nil,
      groundingMetadata: nil,
      urlContextMetadata: nil,
      finishMessage: "Stopped"
    )

    XCTAssertFalse(
      candidate.isEmpty,
      "A candidate with only `finishMessage` should not be empty."
    )
  }
}
