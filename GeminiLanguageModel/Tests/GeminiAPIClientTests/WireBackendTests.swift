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
import Testing
@_spi(GeminiWireTypes) import _GeminiGenerateContentWire

@Suite("WireBackend Tests")
struct WireBackendTests {
  // MARK: - CitationMetadata

  @Test
  func decodeCitationMetadataDeveloperAPI() throws {
    let json = """
      {
        "citationSources": [
          {
            "startIndex": 10,
            "endIndex": 20,
            "uri": "https://example.com/dev"
          }
        ]
      }
      """

    let metadata = try JSONDecoder().decode(
      GenerateContent.CitationMetadata.self, from: Data(json.utf8)
    )

    let citation = try #require(metadata.citations?.first)
    #expect(metadata.citations?.count == 1)
    #expect(citation.startIndex == 10)
    #expect(citation.endIndex == 20)
    #expect(citation.uri == "https://example.com/dev")
  }

  @Test
  func decodeCitationMetadataEnterpriseAPI() throws {
    let json = """
      {
        "citations": [
          {
            "startIndex": 1,
            "endIndex": 5,
            "title": "Example Title"
          }
        ]
      }
      """

    let metadata = try JSONDecoder().decode(
      GenerateContent.CitationMetadata.self, from: Data(json.utf8)
    )

    let citation = try #require(metadata.citations?.first)
    #expect(metadata.citations?.count == 1)
    #expect(citation.startIndex == 1)
    #expect(citation.endIndex == 5)
    #expect(citation.title == "Example Title")
  }

  @Test(
    arguments: [
      (nil as Core.WireBackend?, "https://example.com/dev"),
      (Core.WireBackend.developerAPI, "https://example.com/dev"),
      (Core.WireBackend.enterpriseAPI, "https://example.com/ent"),
    ]
  )
  func decodeCitationMetadataRespectsBackendUserInfoWhenBothKeysPresent(
    backend: Core.WireBackend?,
    expectedURI: String
  ) throws {
    let json = """
      {
        "citationSources": [{"uri": "https://example.com/dev"}],
        "citations": [{"uri": "https://example.com/ent"}]
      }
      """
    let decoder = JSONDecoder()
    if let backend {
      decoder.userInfo[.geminiWireBackend] = backend
    }

    let metadata = try decoder.decode(GenerateContent.CitationMetadata.self, from: Data(json.utf8))

    #expect(metadata.citations?.first?.uri == expectedURI)
  }

  @Test(
    arguments: [
      (nil as Core.WireBackend?, "citationSources", "citations"),
      (Core.WireBackend.developerAPI, "citationSources", "citations"),
      (Core.WireBackend.enterpriseAPI, "citations", "citationSources"),
    ]
  )
  func encodeCitationMetadataUsesBackendKey(
    backend: Core.WireBackend?,
    expectedKey: String,
    absentKey: String
  ) throws {
    let citation = GenerateContent.Citation {
      $0.startIndex = 0
      $0.endIndex = 12
      $0.uri = "https://example.com"
    }
    let metadata = GenerateContent.CitationMetadata {
      $0.citations = [citation]
    }
    let encoder = JSONEncoder()
    if let backend {
      encoder.userInfo[.geminiWireBackend] = backend
    }

    let data = try encoder.encode(metadata)
    let jsonObject = try JSONDecoder().decode([String: Core.JSONValue].self, from: data)

    #expect(jsonObject[expectedKey] != nil)
    #expect(jsonObject[absentKey] == nil)
  }

  // MARK: - BidiGenerateContent.UsageMetadata

  @Test
  func decodeBidiUsageMetadataDeveloperAPI() throws {
    let json = """
      {
        "promptTokenCount": 12,
        "responseTokenCount": 31,
        "totalTokenCount": 43,
        "responseTokensDetails": [
          {
            "modality": "AUDIO",
            "tokenCount": 31
          }
        ]
      }
      """

    let metadata = try JSONDecoder().decode(
      BidiGenerateContent.UsageMetadata.self, from: Data(json.utf8)
    )

    #expect(metadata.promptTokenCount == 12)
    #expect(metadata.responseTokenCount == 31)
    #expect(metadata.totalTokenCount == 43)
    #expect(metadata.responseTokensDetails?.count == 1)
    #expect(metadata.responseTokensDetails?.first?.modality == .audio)
    #expect(metadata.responseTokensDetails?.first?.tokenCount == 31)
  }

  @Test
  func decodeBidiUsageMetadataEnterpriseAPI() throws {
    let json = """
      {
        "promptTokenCount": 8,
        "candidatesTokenCount": 19,
        "totalTokenCount": 27,
        "candidatesTokensDetails": [
          {
            "modality": "TEXT",
            "tokenCount": 19
          }
        ],
        "trafficType": "ON_DEMAND"
      }
      """

    let metadata = try JSONDecoder().decode(
      BidiGenerateContent.UsageMetadata.self, from: Data(json.utf8)
    )

    #expect(metadata.promptTokenCount == 8)
    #expect(metadata.responseTokenCount == 19)
    #expect(metadata.totalTokenCount == 27)
    #expect(metadata.responseTokensDetails?.count == 1)
    #expect(metadata.responseTokensDetails?.first?.modality == .text)
    #expect(metadata.responseTokensDetails?.first?.tokenCount == 19)
    #expect(metadata.trafficType == .onDemand)
  }

  @Test(
    arguments: [
      (nil as Core.WireBackend?, 31, Shared.Modality.audio),
      (Core.WireBackend.developerAPI, 31, Shared.Modality.audio),
      (Core.WireBackend.enterpriseAPI, 19, Shared.Modality.text),
    ]
  )
  func decodeBidiUsageMetadataRespectsBackendUserInfoWhenBothKeysPresent(
    backend: Core.WireBackend?,
    expectedCount: Int,
    expectedModality: Shared.Modality
  ) throws {
    let json = """
      {
        "responseTokenCount": 31,
        "candidatesTokenCount": 19,
        "responseTokensDetails": [{"modality": "AUDIO", "tokenCount": 31}],
        "candidatesTokensDetails": [{"modality": "TEXT", "tokenCount": 19}]
      }
      """
    let decoder = JSONDecoder()
    if let backend {
      decoder.userInfo[.geminiWireBackend] = backend
    }

    let metadata = try decoder.decode(
      BidiGenerateContent.UsageMetadata.self, from: Data(json.utf8)
    )

    #expect(metadata.responseTokenCount == expectedCount)
    #expect(metadata.responseTokensDetails?.first?.modality == expectedModality)
    #expect(metadata.responseTokensDetails?.first?.tokenCount == expectedCount)
  }

  @Test(
    arguments: [
      (
        nil as Core.WireBackend?,
        "responseTokenCount",
        "candidatesTokenCount",
        "responseTokensDetails",
        "candidatesTokensDetails"
      ),
      (
        Core.WireBackend.developerAPI,
        "responseTokenCount",
        "candidatesTokenCount",
        "responseTokensDetails",
        "candidatesTokensDetails"
      ),
      (
        Core.WireBackend.enterpriseAPI,
        "candidatesTokenCount",
        "responseTokenCount",
        "candidatesTokensDetails",
        "responseTokensDetails"
      ),
    ]
  )
  func encodeBidiUsageMetadataUsesBackendKeys(
    backend: Core.WireBackend?,
    expectedCountKey: String,
    absentCountKey: String,
    expectedDetailsKey: String,
    absentDetailsKey: String
  ) throws {
    let detail = Shared.ModalityTokenCount {
      $0.modality = .audio
      $0.tokenCount = 42
    }
    let metadata = BidiGenerateContent.UsageMetadata {
      $0.responseTokenCount = 42
      $0.responseTokensDetails = [detail]
    }
    let encoder = JSONEncoder()
    if let backend {
      encoder.userInfo[.geminiWireBackend] = backend
    }

    let data = try encoder.encode(metadata)
    let jsonObject = try JSONDecoder().decode([String: Core.JSONValue].self, from: data)

    #expect(jsonObject[expectedCountKey] != nil)
    #expect(jsonObject[absentCountKey] == nil)
    #expect(jsonObject[expectedDetailsKey] != nil)
    #expect(jsonObject[absentDetailsKey] == nil)
  }

  // MARK: - ResponseFormatConfig

  @Test(
    arguments: [
      nil as Core.WireBackend?,
      Core.WireBackend.developerAPI,
    ]
  )
  func encodeResponseFormatConfigAsFlatObjectForDeveloperAPI(backend: Core.WireBackend?) throws {
    let textFormat = Shared.TextResponseFormat {
      $0.mimeType = .applicationJSON
    }
    let config = Shared.ResponseFormatConfig(text: textFormat)
    let encoder = JSONEncoder()
    if let backend {
      encoder.userInfo[.geminiWireBackend] = backend
    }

    let data = try encoder.encode(config)
    let root = try JSONDecoder().decode(Core.JSONValue.self, from: data)
    guard case .object(let object) = root else {
      Issue.record("Expected JSON object, got \(root)")
      return
    }
    #expect(object["text"] != nil)

    let decoded = try JSONDecoder().decode(Shared.ResponseFormatConfig.self, from: data)
    #expect(decoded == config)
  }

  @Test
  func encodeResponseFormatConfigAsArrayForEnterpriseAPI() throws {
    let textFormat = Shared.TextResponseFormat {
      $0.mimeType = .applicationJSON
    }
    let config = Shared.ResponseFormatConfig(text: textFormat)
    let encoder = JSONEncoder()
    encoder.userInfo[.geminiWireBackend] = Core.WireBackend.enterpriseAPI

    let data = try encoder.encode(config)
    let root = try JSONDecoder().decode(Core.JSONValue.self, from: data)
    guard case .array(let elements) = root else {
      Issue.record("Expected JSON array, got \(root)")
      return
    }
    #expect(elements.count == 1)

    let decoded = try JSONDecoder().decode(Shared.ResponseFormatConfig.self, from: data)
    #expect(decoded == config)
  }

  // MARK: - CountTokensRequest

  @Test
  func countTokensRequestForDeveloperAPIWrapsGenerateContentRequest() throws {
    let generateRequest = makeSampleGenerateContentRequest()

    let countRequest = GenerateContent.CountTokensRequest(
      request: generateRequest,
      for: .developerAPI
    )

    #expect(countRequest.generateContentRequest == generateRequest)
    #expect(countRequest.contents == nil)
    #expect(countRequest.systemInstruction == nil)
    #expect(countRequest.tools == nil)
    #expect(countRequest.generationConfig == nil)

    let data = try JSONEncoder().encode(countRequest)
    let jsonObject = try JSONDecoder().decode([String: Core.JSONValue].self, from: data)
    #expect(Set(jsonObject.keys) == ["generateContentRequest"])
  }

  @Test
  func countTokensRequestForEnterpriseAPIUsesTopLevelFields() throws {
    let generateRequest = makeSampleGenerateContentRequest()

    let countRequest = GenerateContent.CountTokensRequest(
      request: generateRequest,
      for: .enterpriseAPI
    )

    #expect(countRequest.generateContentRequest == nil)
    #expect(countRequest.contents == generateRequest.contents)
    #expect(countRequest.systemInstruction == generateRequest.systemInstruction)
    #expect(countRequest.tools == generateRequest.tools)
    #expect(countRequest.generationConfig == generateRequest.generationConfig)

    let data = try JSONEncoder().encode(countRequest)
    let jsonObject = try JSONDecoder().decode([String: Core.JSONValue].self, from: data)
    #expect(jsonObject["generateContentRequest"] == nil)
    #expect(
      Set(jsonObject.keys) == ["contents", "generationConfig", "systemInstruction", "tools"]
    )
  }

  private func makeSampleGenerateContentRequest() -> GenerateContent.Request {
    let declaration = Shared.FunctionDeclaration {
      $0.name = "sum"
      $0.description = "Adds two numbers"
    }
    let safety = Shared.SafetySetting {
      $0.category = .harassment
      $0.threshold = .blockLowAndAbove
    }
    let toolConfig = Shared.ToolConfig {
      $0.functionCallingConfig = Shared.FunctionCallingConfig {
        $0.mode = .auto
      }
    }
    return GenerateContent.Request {
      $0.model = "models/gemini-3.8-flash"
      $0.contents = [.text("Hello", role: "user")]
      $0.systemInstruction = .text("Be concise")
      $0.tools = [Shared.Tool { $0.functionDeclarations = [declaration] }]
      $0.generationConfig = Shared.GenerationConfig { $0.maxOutputTokens = 100 }
      $0.safetySettings = [safety]
      $0.toolConfig = toolConfig
    }
  }
}
