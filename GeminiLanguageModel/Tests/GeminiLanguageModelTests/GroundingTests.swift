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

#if compiler(>=6.4.2) && (FoundationModelsFake || canImport(FoundationModels))
  import Foundation
  #if FoundationModelsFake
    import FoundationModelsFake
  #else
    import FoundationModels
  #endif
  import GeminiTestUtilities
  import Testing
  #if canImport(UniformTypeIdentifiers)
    import UniformTypeIdentifiers
  #endif
  @_spi(GeminiWireTypes) import _GeminiGenerateContentWire

  @testable import GeminiLanguageModel

  @Suite(.requireFoundationModels)
  struct GroundingTests {
    struct InvalidEntryCase: Sendable, CustomTestStringConvertible {
      let label: String
      let contentTypeIdentifier: String
      let json: String

      var testDescription: String { label }
    }

    struct ValidCitationCase: Sendable, CustomTestStringConvertible {
      let label: String
      let startByte: Int
      let endByte: Int
      let citedText: String?
      let expectedSubstring: String

      var testDescription: String { label }
    }

    struct InvalidCitationCase: Sendable, CustomTestStringConvertible {
      let label: String
      let startByte: Int
      let endByte: Int
      let citedText: String?

      var testDescription: String { label }
    }

    struct SegmentCase: Sendable, CustomTestStringConvertible {
      let label: String
      let startIndex: Int?
      let endIndex: Int?
      let partIndex: Int?
      let text: String?
      let expectedRange: Range<Int>?

      var testDescription: String { label }
    }

    // MARK: - Persistence

    @Test
    @available(iOS 27.2, macOS 27.2, watchOS 27.2, visionOS 27.2, *)
    func `Grounding round-trips through DataEntryRepresentable and Transcript Codable`() throws {
      let url = try #require(URL(string: "https://example.com/swift"))
      let grounding = GeminiLanguageModel.Grounding(
        id: "grounding-1",
        searchSuggestions: [.init(renderedHTML: "<div>chips</div>")],
        webSearchQueries: ["latest swift release"],
        sources: [.init(url: url, title: "Swift", domain: "example.com")],
        citations: [.init(utf8ByteRange: 0..<5, text: "Swift", sourceIndices: [0])],
        responseEntryID: "resp-1"
      )

      let entry = grounding.transcriptRepresentation
      let directDecoded = try GeminiLanguageModel.Grounding(entry)
      let encoded = try JSONEncoder().encode(Transcript(entries: [.data(entry)]))
      let decodedTranscript = try JSONDecoder().decode(Transcript.self, from: encoded)

      #expect(entry.id == "grounding-1")
      #expect(entry.contentType.identifier == GeminiLanguageModel.Grounding.contentType.identifier)
      #expect(directDecoded == grounding)
      #expect(decodedTranscript.gemini.groundings == [grounding])
    }

    @Test(arguments: [
      InvalidEntryCase(
        label: "wrongUTType",
        contentTypeIdentifier: "com.example.other",
        json:
          #"{"citations":[],"searchSuggestions":[],"sources":[],"version":1,"webSearchQueries":[]}"#
      ),
      InvalidEntryCase(
        label: "unsupportedVersion",
        contentTypeIdentifier: "com.google.gemini.language-model.grounding",
        json:
          #"{"citations":[],"searchSuggestions":[],"sources":[],"version":2,"webSearchQueries":[]}"#
      ),
      InvalidEntryCase(
        label: "negativeStartByte",
        contentTypeIdentifier: "com.google.gemini.language-model.grounding",
        json: """
          {"citations":[{"endByte":3,"sourceIndices":[0],"startByte":-1}],"searchSuggestions":[],\
          "sources":[],"version":1,"webSearchQueries":[]}
          """
      ),
      InvalidEntryCase(
        label: "emptyRange",
        contentTypeIdentifier: "com.google.gemini.language-model.grounding",
        json: """
          {"citations":[{"endByte":2,"sourceIndices":[0],"startByte":2}],"searchSuggestions":[],\
          "sources":[],"version":1,"webSearchQueries":[]}
          """
      ),
      InvalidEntryCase(
        label: "reversedRange",
        contentTypeIdentifier: "com.google.gemini.language-model.grounding",
        json: """
          {"citations":[{"endByte":1,"sourceIndices":[0],"startByte":3}],"searchSuggestions":[],\
          "sources":[],"version":1,"webSearchQueries":[]}
          """
      ),
      InvalidEntryCase(
        label: "malformedJSON",
        contentTypeIdentifier: "com.google.gemini.language-model.grounding",
        json: "{bad"
      ),
    ])
    @available(iOS 27.2, macOS 27.2, watchOS 27.2, visionOS 27.2, *)
    func `Grounding init rejects invalid DataEntry payloads`(testCase: InvalidEntryCase) {
      let entry = Transcript.DataEntry(
        id: testCase.label,
        contentType: UTType(exportedAs: testCase.contentTypeIdentifier, conformingTo: .json),
        content: Data(testCase.json.utf8)
      )

      #expect(throws: DecodingError.self) {
        _ = try GeminiLanguageModel.Grounding(entry)
      }
    }

    // MARK: - Citation UTF-8 Range Resolution

    private static let multiByteSample = "🇺🇸 👩‍💻 Utqiaġvik – café"

    @Test(arguments: [
      ValidCitationCase(
        label: "flagEmoji",
        startByte: 0,
        endByte: 8,
        citedText: "🇺🇸",
        expectedSubstring: "🇺🇸"
      ),
      ValidCitationCase(
        label: "zwjEmoji",
        startByte: 9,
        endByte: 20,
        citedText: "👩‍💻",
        expectedSubstring: "👩‍💻"
      ),
      ValidCitationCase(
        label: "diacritic",
        startByte: 21,
        endByte: 31,
        citedText: "Utqiaġvik",
        expectedSubstring: "Utqiaġvik"
      ),
      ValidCitationCase(
        label: "enDash",
        startByte: 32,
        endByte: 35,
        citedText: "–",
        expectedSubstring: "–"
      ),
      ValidCitationCase(
        label: "accentWithNilText",
        startByte: 36,
        endByte: 41,
        citedText: nil,
        expectedSubstring: "café"
      ),
    ])
    @available(iOS 27.2, macOS 27.2, watchOS 27.2, visionOS 27.2, *)
    func `Citation range resolves valid multi-byte UTF-8 spans`(
      testCase: ValidCitationCase
    ) throws {
      let citation = GeminiLanguageModel.Grounding.Citation(
        utf8ByteRange: testCase.startByte..<testCase.endByte,
        text: testCase.citedText,
        sourceIndices: [0]
      )

      let range = try #require(citation.range(in: Self.multiByteSample))

      #expect(Self.multiByteSample[range] == testCase.expectedSubstring[...])
    }

    @Test(arguments: [
      InvalidCitationCase(label: "midScalar", startByte: 1, endByte: 8, citedText: nil),
      InvalidCitationCase(label: "midGraphemeFlag", startByte: 0, endByte: 4, citedText: nil),
      InvalidCitationCase(label: "midGraphemeZWJ", startByte: 9, endByte: 13, citedText: nil),
      InvalidCitationCase(label: "empty", startByte: 0, endByte: 0, citedText: nil),
      InvalidCitationCase(label: "negative", startByte: -1, endByte: 1, citedText: nil),
      InvalidCitationCase(label: "outOfBounds", startByte: 36, endByte: 42, citedText: nil),
      InvalidCitationCase(label: "mismatchedText", startByte: 21, endByte: 31, citedText: "Paris"),
    ])
    @available(iOS 27.2, macOS 27.2, watchOS 27.2, visionOS 27.2, *)
    func `Citation range returns nil for invalid byte ranges and mismatches`(
      testCase: InvalidCitationCase
    ) {
      let citation = GeminiLanguageModel.Grounding.Citation(
        utf8ByteRange: testCase.startByte..<testCase.endByte,
        text: testCase.citedText,
        sourceIndices: [0]
      )

      let range = citation.range(in: Self.multiByteSample)

      #expect(range == nil)
    }

    // MARK: - Accumulator Segment Resolution & Chunks

    @Test(arguments: [
      SegmentCase(
        label: "proto3OmittedStartAndPartIndex",
        startIndex: nil,
        endIndex: 5,
        partIndex: nil,
        text: "Alpha",
        expectedRange: 0..<5
      ),
      SegmentCase(
        label: "explicitPartIndexZeroAfterToolCall",
        startIndex: nil,
        endIndex: 5,
        partIndex: 0,
        text: "Alpha",
        expectedRange: 0..<5
      ),
      SegmentCase(
        label: "partIndexRebasedWithText",
        startIndex: 0,
        endIndex: 4,
        partIndex: 3,
        text: "Beta",
        expectedRange: 6..<10
      ),
      SegmentCase(
        label: "partIndexRebasedWithNilText",
        startIndex: 0,
        endIndex: 4,
        partIndex: 3,
        text: nil,
        expectedRange: 6..<10
      ),
      SegmentCase(
        label: "ambiguousNilPartIndexAndNilText",
        startIndex: 0,
        endIndex: 4,
        partIndex: nil,
        text: nil,
        expectedRange: nil
      ),
      SegmentCase(
        label: "intMaxOverflow",
        startIndex: 0,
        endIndex: Int.max,
        partIndex: 3,
        text: "Beta",
        expectedRange: nil
      ),
      SegmentCase(
        label: "nilEndIndex",
        startIndex: 0,
        endIndex: nil,
        partIndex: nil,
        text: "Alpha",
        expectedRange: nil
      ),
      SegmentCase(
        label: "zeroLength",
        startIndex: 2,
        endIndex: 2,
        partIndex: nil,
        text: "",
        expectedRange: nil
      ),
      SegmentCase(
        label: "mismatchedSegmentText",
        startIndex: 0,
        endIndex: 5,
        partIndex: nil,
        text: "Beta",
        expectedRange: nil
      ),
      SegmentCase(
        label: "nilTextExceedingPartLength",
        startIndex: 0,
        endIndex: 9,
        partIndex: 2,
        text: nil,
        expectedRange: nil
      ),
    ])
    @available(iOS 27.2, macOS 27.2, watchOS 27.2, visionOS 27.2, *)
    func `accumulator resolves or drops multi-part segments`(testCase: SegmentCase) throws {
      let recorder = Self.makeMultiPartRecorder()
      var accumulator = GeminiGroundingAccumulator()
      accumulator.merge(
        Shared.GroundingMetadata {
          $0.groundingChunks = [
            Shared.GroundingChunk {
              $0.web = Shared.WebChunk {
                $0.uri = "https://example.com"
                $0.title = "Example"
              }
            }
          ]
          $0.groundingSupports = [
            Shared.GroundingSupport {
              $0.segment = Shared.Segment {
                $0.startIndex = testCase.startIndex
                $0.endIndex = testCase.endIndex
                $0.partIndex = testCase.partIndex
                $0.text = testCase.text
              }
              $0.groundingChunkIndices = [0]
            }
          ]
        }
      )

      let grounding = try #require(
        accumulator.build(id: "g-1", responseEntryID: "r-1", recorder: recorder)
      )

      #expect(grounding.citations.first?.utf8ByteRange == testCase.expectedRange)
    }

    @Test
    @available(iOS 27.2, macOS 27.2, watchOS 27.2, visionOS 27.2, *)
    func `accumulator allows nil segment text with nil partIndex for single visible text part`()
      throws
    {
      var recorder = ModelTurnRecorder()
      recorder.record(Shared.Part { $0.data = .text("Hello ") })
      recorder.record(Shared.Part { $0.data = .text("world") })
      var accumulator = GeminiGroundingAccumulator()
      accumulator.merge(
        Shared.GroundingMetadata {
          $0.groundingChunks = [
            Shared.GroundingChunk { $0.web = Shared.WebChunk { $0.uri = "https://example.com" } }
          ]
          $0.groundingSupports = [
            Shared.GroundingSupport {
              $0.segment = Shared.Segment { $0.endIndex = 5 }
              $0.groundingChunkIndices = [0]
            }
          ]
        }
      )

      let grounding = try #require(
        accumulator.build(id: "g-1", responseEntryID: "r-1", recorder: recorder)
      )

      #expect(grounding.citations.map(\.utf8ByteRange) == [0..<5])
    }

    @Test
    @available(iOS 27.2, macOS 27.2, watchOS 27.2, visionOS 27.2, *)
    func `accumulator filters non-web chunks remaps indices and ignores sdkBlob and scores`() throws
    {
      var recorder = ModelTurnRecorder()
      recorder.record(Shared.Part { $0.data = .text("Hello world") })
      var accumulator = GeminiGroundingAccumulator()
      accumulator.merge(
        Shared.GroundingMetadata {
          $0.searchEntryPoint = Shared.SearchEntryPoint {
            $0.renderedContent = "<div>chips</div>"
            $0.sdkBlob = Data("opaque".utf8)
          }
          $0.groundingChunks = [
            Shared.GroundingChunk { $0.image = Shared.ImageChunk() },
            Shared.GroundingChunk {
              $0.web = Shared.WebChunk {
                $0.uri = "https://dev.example"
                $0.title = "Dev"
              }
            },
            Shared.GroundingChunk { $0.maps = Shared.MapsChunk() },
            Shared.GroundingChunk {
              $0.web = Shared.WebChunk {
                $0.uri = ""
                $0.title = ""
                $0.domain = ""
              }
            },
            Shared.GroundingChunk {
              $0.web = Shared.WebChunk {
                $0.uri = "https://ap.example"
                $0.title = "AP"
                $0.domain = "ap.example"
              }
            },
          ]
          $0.groundingSupports = [
            Shared.GroundingSupport {
              $0.segment = Shared.Segment {
                $0.startIndex = 0
                $0.endIndex = 5
                $0.text = "Hello"
              }
              $0.groundingChunkIndices = [0, 1, 1, 2, 4, 99]
              $0.confidenceScores = [0.9, 0.8]
            },
            Shared.GroundingSupport {
              $0.segment = Shared.Segment {
                $0.startIndex = 6
                $0.endIndex = 11
                $0.text = "world"
              }
              $0.groundingChunkIndices = [0, 2, 3]
            },
          ]
        }
      )

      let grounding = try #require(
        accumulator.build(id: "g-1", responseEntryID: "r-1", recorder: recorder)
      )

      #expect(grounding.sources.count == 2)
      #expect(grounding.sources[0].domain == nil)
      #expect(grounding.sources[1].domain == "ap.example")
      #expect(grounding.citations.count == 1)
      #expect(grounding.citations[0].sourceIndices == [0, 1])
    }

    @Test
    @available(iOS 27.2, macOS 27.2, watchOS 27.2, visionOS 27.2, *)
    func `Grounding sources for citation ignores out-of-bounds indices`() {
      let source = GeminiLanguageModel.Grounding.Source(
        url: URL(string: "https://example.com"),
        title: "Example",
        domain: nil
      )
      let citation = GeminiLanguageModel.Grounding.Citation(
        utf8ByteRange: 0..<5,
        text: "Hello",
        sourceIndices: [-1, 0, 5]
      )
      let grounding = GeminiLanguageModel.Grounding(
        id: "g-1",
        searchSuggestions: [],
        webSearchQueries: [],
        sources: [source],
        citations: [citation],
        responseEntryID: "r-1"
      )

      let resolved = grounding.sources(for: citation)

      #expect(resolved == [source])
    }

    @Test
    @available(iOS 27.2, macOS 27.2, watchOS 27.2, visionOS 27.2, *)
    func `accumulator merges cumulative metadata chunks and retains non-empty values`() throws {
      var recorder = ModelTurnRecorder()
      recorder.record(Shared.Part { $0.data = .text("Hello") })
      var accumulator = GeminiGroundingAccumulator()

      accumulator.merge(
        Shared.GroundingMetadata {
          $0.webSearchQueries = ["q1"]
          $0.searchEntryPoint = Shared.SearchEntryPoint { $0.renderedContent = "<div>v1</div>" }
          $0.groundingChunks = [
            Shared.GroundingChunk { $0.web = Shared.WebChunk { $0.uri = "https://v1.example" } }
          ]
        }
      )
      accumulator.merge(
        Shared.GroundingMetadata {
          $0.webSearchQueries = ["q1", "q2"]
          $0.searchEntryPoint = Shared.SearchEntryPoint { $0.renderedContent = "<div>v2</div>" }
          $0.groundingChunks = [
            Shared.GroundingChunk { $0.web = Shared.WebChunk { $0.uri = "https://v2.example" } }
          ]
          $0.groundingSupports = [
            Shared.GroundingSupport {
              $0.segment = Shared.Segment {
                $0.endIndex = 5
                $0.text = "Hello"
              }
              $0.groundingChunkIndices = [0]
            }
          ]
        }
      )
      accumulator.merge(
        Shared.GroundingMetadata {
          $0.searchEntryPoint = Shared.SearchEntryPoint { $0.renderedContent = "" }
          $0.groundingChunks = []
          $0.groundingSupports = []
        }
      )
      let grounding = try #require(
        accumulator.build(id: "g-1", responseEntryID: "r-1", recorder: recorder)
      )

      #expect(grounding.webSearchQueries == ["q1", "q2"])
      #expect(grounding.searchSuggestions.map(\.renderedHTML) == ["<div>v2</div>"])
      #expect(grounding.sources.compactMap { $0.url?.absoluteString } == ["https://v2.example"])
      #expect(grounding.citations.count == 1)
    }

    // MARK: - Accumulator Fallback Precedence

    @Test
    @available(iOS 27.2, macOS 27.2, watchOS 27.2, visionOS 27.2, *)
    func `accumulator collects and deduplicates fallback fields across multiple search pairs`()
      throws
    {
      var accumulator = GeminiGroundingAccumulator()
      for part in [
        Self.searchCallPart(["q1", "q2", ""]),
        Self.searchResponsePart("<div>fallback-1</div>"),
        Self.searchCallPart(["q2", "q3"]),
        Self.searchResponsePart("<div>fallback-2</div>"),
        Self.searchResponsePart("<div>fallback-1</div>"),
      ] {
        accumulator.recordPart(part)
      }

      let grounding = try #require(
        accumulator.build(id: "g-fb", responseEntryID: nil, recorder: ModelTurnRecorder())
      )

      #expect(grounding.webSearchQueries == ["q1", "q2", "q3"])
      #expect(
        grounding.searchSuggestions.map(\.renderedHTML) == [
          "<div>fallback-1</div>",
          "<div>fallback-2</div>",
        ]
      )
    }

    @Test
    @available(iOS 27.2, macOS 27.2, watchOS 27.2, visionOS 27.2, *)
    func `accumulator prefers groundingMetadata over fallback in the same turn`() throws {
      var accumulator = GeminiGroundingAccumulator()
      accumulator.recordPart(Self.searchCallPart(["q1"]))
      accumulator.recordPart(Self.searchResponsePart("<div>fallback</div>"))
      accumulator.merge(
        Shared.GroundingMetadata {
          $0.webSearchQueries = ["meta-q"]
          $0.searchEntryPoint = Shared.SearchEntryPoint { $0.renderedContent = "<div>meta</div>" }
        }
      )

      let grounding = try #require(
        accumulator.build(id: "g-meta", responseEntryID: nil, recorder: ModelTurnRecorder())
      )

      #expect(grounding.webSearchQueries == ["meta-q"])
      #expect(grounding.searchSuggestions.map(\.renderedHTML) == ["<div>meta</div>"])
    }

    @Test
    @available(iOS 27.2, macOS 27.2, watchOS 27.2, visionOS 27.2, *)
    func `accumulator falls back for suggestions when metadata provides only queries`() throws {
      var accumulator = GeminiGroundingAccumulator()
      accumulator.recordPart(Self.searchCallPart(["q1"]))
      accumulator.recordPart(Self.searchResponsePart("<div>fallback</div>"))
      accumulator.merge(Shared.GroundingMetadata { $0.webSearchQueries = ["meta-q"] })

      let grounding = try #require(
        accumulator.build(id: "g-partial", responseEntryID: nil, recorder: ModelTurnRecorder())
      )

      #expect(grounding.webSearchQueries == ["meta-q"])
      #expect(grounding.searchSuggestions.map(\.renderedHTML) == ["<div>fallback</div>"])
    }

    @Test
    @available(iOS 27.2, macOS 27.2, watchOS 27.2, visionOS 27.2, *)
    func `accumulator falls back for queries when metadata provides only suggestions`() throws {
      var accumulator = GeminiGroundingAccumulator()
      accumulator.recordPart(Self.searchCallPart(["q1"]))
      accumulator.recordPart(Self.searchResponsePart("<div>fallback</div>"))
      accumulator.merge(
        Shared.GroundingMetadata {
          $0.searchEntryPoint = Shared.SearchEntryPoint { $0.renderedContent = "<div>meta</div>" }
        }
      )

      let grounding = try #require(
        accumulator.build(id: "g-partial", responseEntryID: nil, recorder: ModelTurnRecorder())
      )

      #expect(grounding.webSearchQueries == ["q1"])
      #expect(grounding.searchSuggestions.map(\.renderedHTML) == ["<div>meta</div>"])
    }

    @Test
    @available(iOS 27.2, macOS 27.2, watchOS 27.2, visionOS 27.2, *)
    func `accumulator returns nil for empty Agent Platform toolResponse`() {
      var accumulator = GeminiGroundingAccumulator()
      accumulator.recordPart(
        Shared.Part {
          $0.data = .toolResponse(
            Shared.ToolResponse {
              $0.toolType = .googleSearchWeb
              $0.response = [:]
            }
          )
        }
      )

      let grounding = accumulator.build(
        id: "g-empty",
        responseEntryID: nil,
        recorder: ModelTurnRecorder()
      )

      #expect(grounding == nil)
    }

    // MARK: - Merging & TranscriptMetadata

    @Test
    @available(iOS 27.2, macOS 27.2, watchOS 27.2, visionOS 27.2, *)
    func `Grounding merged strips mismatched citations even for a single entry`() throws {
      let sourceA = GeminiLanguageModel.Grounding.Source(
        url: URL(string: "https://a.example"),
        title: "A",
        domain: nil
      )
      let entry = GeminiLanguageModel.Grounding(
        id: "g-1",
        searchSuggestions: [.init(renderedHTML: "<div>s1</div>")],
        webSearchQueries: ["q1"],
        sources: [sourceA],
        citations: [.init(utf8ByteRange: 0..<1, text: "A", sourceIndices: [0])],
        responseEntryID: "r-1"
      )

      let merged = try #require(
        GeminiLanguageModel.Grounding.merged([entry], responseEntryID: "other")
      )

      #expect(merged.citations.isEmpty)
      #expect(merged.sources == [sourceA])
    }

    @Test
    @available(iOS 27.2, macOS 27.2, watchOS 27.2, visionOS 27.2, *)
    func `Grounding merged returns nil for single mismatched citation-only entry`() {
      let entry = GeminiLanguageModel.Grounding(
        id: "g-cit",
        searchSuggestions: [],
        webSearchQueries: [],
        sources: [],
        citations: [.init(utf8ByteRange: 0..<1, text: "A", sourceIndices: [0])],
        responseEntryID: "r-1"
      )

      let merged = GeminiLanguageModel.Grounding.merged([entry], responseEntryID: "other")

      #expect(merged == nil)
    }

    @Test
    @available(iOS 27.2, macOS 27.2, watchOS 27.2, visionOS 27.2, *)
    func `Grounding merged deduplicates fields shifts sourceIndices and keeps last id`() throws {
      let sourceA = GeminiLanguageModel.Grounding.Source(
        url: URL(string: "https://a.example"),
        title: "A",
        domain: nil
      )
      let sourceB = GeminiLanguageModel.Grounding.Source(
        url: URL(string: "https://b.example"),
        title: "B",
        domain: nil
      )
      let sourceC = GeminiLanguageModel.Grounding.Source(
        url: URL(string: "https://c.example"),
        title: "C",
        domain: nil
      )
      let g1 = GeminiLanguageModel.Grounding(
        id: "g-1",
        searchSuggestions: [.init(renderedHTML: "<div>s1</div>")],
        webSearchQueries: ["q1"],
        sources: [sourceA, sourceB],
        citations: [.init(utf8ByteRange: 0..<1, text: "A", sourceIndices: [0])],
        responseEntryID: "r-1"
      )
      let g2 = GeminiLanguageModel.Grounding(
        id: "g-2",
        searchSuggestions: [
          .init(renderedHTML: "<div>s1</div>"),
          .init(renderedHTML: "<div>s2</div>"),
        ],
        webSearchQueries: ["q1", "q2"],
        sources: [sourceB, sourceC],
        citations: [.init(utf8ByteRange: 0..<1, text: "B", sourceIndices: [0, 1])],
        responseEntryID: "r-2"
      )

      let merged = try #require(
        GeminiLanguageModel.Grounding.merged([g1, g2], responseEntryID: "r-2")
      )

      #expect(merged.id == "g-2")
      #expect(merged.searchSuggestions.map(\.renderedHTML) == ["<div>s1</div>", "<div>s2</div>"])
      #expect(merged.webSearchQueries == ["q1", "q2"])
      #expect(merged.sources == [sourceA, sourceB, sourceC])
      #expect(merged.citations.count == 1)
      #expect(merged.citations[0].sourceIndices == [1, 2])
    }

    @Test
    @available(iOS 27.2, macOS 27.2, watchOS 27.2, visionOS 27.2, *)
    func `TranscriptMetadata scopes prompt 1 grounding on Transcript`() throws {
      let fixture = Self.makeScopedTranscriptFixture()

      let grounding = try #require(fixture.transcript.gemini.grounding(for: fixture.respP1))

      #expect(fixture.transcript.gemini.groundings.count == 3)
      #expect(grounding.id == "g-p1")
      #expect(grounding.webSearchQueries == ["p1"])
    }

    @Test
    @available(iOS 27.2, macOS 27.2, watchOS 27.2, visionOS 27.2, *)
    func `TranscriptMetadata includes trailing data after toolCalls via HistoryView`() throws {
      let fixture = Self.makeScopedTranscriptFixture()
      let historyView = fixture.transcript.history

      let grounding = try #require(historyView.gemini.grounding(for: fixture.respInterim))

      #expect(historyView.startIndex != historyView.endIndex)
      #expect(grounding.id == "g-interim")
      #expect(grounding.webSearchQueries == ["interim"])
      #expect(grounding.citations.map(\.text) == ["Interim"])
    }

    @Test
    @available(iOS 27.2, macOS 27.2, watchOS 27.2, visionOS 27.2, *)
    func `TranscriptMetadata merges prompt turns via non-zero-based ArraySlice`() throws {
      let fixture = Self.makeScopedTranscriptFixture()
      let slice = fixture.entries[4...]

      let grounding = try #require(slice.gemini.grounding(for: fixture.respFinal))

      #expect(slice.startIndex == 4)
      #expect(grounding.id == "g-final")
      #expect(grounding.webSearchQueries == ["interim", "final"])
      #expect(grounding.sources == [fixture.source1, fixture.source2])
      #expect(grounding.citations.map(\.text) == ["Final"])
      #expect(grounding.citations.first?.sourceIndices == [1])
    }

    @Test
    @available(iOS 27.2, macOS 27.2, watchOS 27.2, visionOS 27.2, *)
    func `TranscriptMetadata returns nil for absent response ID`() {
      let fixture = Self.makeScopedTranscriptFixture()
      let missing = Transcript.Response(
        id: "resp-missing",
        segments: [.text(Transcript.TextSegment(content: "Missing"))]
      )

      let grounding = fixture.transcript.gemini.grounding(for: missing)

      #expect(grounding == nil)
    }

    // MARK: - Helpers

    @available(iOS 27.2, macOS 27.2, watchOS 27.2, visionOS 27.2, *)
    private struct ScopedTranscriptFixture {
      let source1: GeminiLanguageModel.Grounding.Source
      let source2: GeminiLanguageModel.Grounding.Source
      let respP1: Transcript.Response
      let respInterim: Transcript.Response
      let respFinal: Transcript.Response
      let entries: [Transcript.Entry]
      let transcript: Transcript
    }

    @available(iOS 27.2, macOS 27.2, watchOS 27.2, visionOS 27.2, *)
    private static func makeMultiPartRecorder() -> ModelTurnRecorder {
      var recorder = ModelTurnRecorder()
      recorder.record(
        Shared.Part {
          $0.data = .toolCall(
            Shared.ToolCall {
              $0.id = "tc-1"
              $0.toolType = .googleSearchWeb
            }
          )
        }
      )
      recorder.record(
        Shared.Part {
          $0.data = .toolResponse(
            Shared.ToolResponse {
              $0.id = "tc-1"
              $0.toolType = .googleSearchWeb
            }
          )
        }
      )
      recorder.record(
        Shared.Part {
          $0.data = .text("Alpha ")
          $0.thoughtSignature = "sig-a"
        }
      )
      recorder.record(
        Shared.Part {
          $0.data = .text("Beta")
          $0.thoughtSignature = "sig-b"
        }
      )
      return recorder
    }

    private static func searchCallPart(_ queries: [String]) -> Shared.Part {
      Shared.Part {
        $0.data = .toolCall(
          Shared.ToolCall {
            $0.toolType = .googleSearchWeb
            $0.args = ["queries": .array(queries.map(Core.JSONValue.string))]
          }
        )
      }
    }

    private static func searchResponsePart(_ html: String) -> Shared.Part {
      Shared.Part {
        $0.data = .toolResponse(
          Shared.ToolResponse {
            $0.toolType = .googleSearchWeb
            $0.response = ["search_suggestions": .string(html)]
          }
        )
      }
    }

    @available(iOS 27.2, macOS 27.2, watchOS 27.2, visionOS 27.2, *)
    private static func makeScopedTranscriptFixture() -> ScopedTranscriptFixture {
      let source1 = GeminiLanguageModel.Grounding.Source(
        url: URL(string: "https://one.example"),
        title: "One",
        domain: nil
      )
      let source2 = GeminiLanguageModel.Grounding.Source(
        url: URL(string: "https://two.example"),
        title: "Two",
        domain: nil
      )
      let gPrompt1 = GeminiLanguageModel.Grounding(
        id: "g-p1",
        searchSuggestions: [.init(renderedHTML: "<div>p1</div>")],
        webSearchQueries: ["p1"],
        sources: [source1],
        citations: [.init(utf8ByteRange: 0..<3, text: "One", sourceIndices: [0])],
        responseEntryID: "resp-p1"
      )
      let gInterim = GeminiLanguageModel.Grounding(
        id: "g-interim",
        searchSuggestions: [.init(renderedHTML: "<div>interim</div>")],
        webSearchQueries: ["interim"],
        sources: [source1],
        citations: [.init(utf8ByteRange: 0..<7, text: "Interim", sourceIndices: [0])],
        responseEntryID: "resp-interim"
      )
      let gFinal = GeminiLanguageModel.Grounding(
        id: "g-final",
        searchSuggestions: [.init(renderedHTML: "<div>final</div>")],
        webSearchQueries: ["final"],
        sources: [source2],
        citations: [.init(utf8ByteRange: 0..<5, text: "Final", sourceIndices: [0])],
        responseEntryID: "resp-final"
      )
      let respP1 = Transcript.Response(
        id: "resp-p1",
        segments: [.text(Transcript.TextSegment(content: "One"))]
      )
      let respInterim = Transcript.Response(
        id: "resp-interim",
        segments: [.text(Transcript.TextSegment(content: "Interim"))]
      )
      let respFinal = Transcript.Response(
        id: "resp-final",
        segments: [.text(Transcript.TextSegment(content: "Final"))]
      )
      let call = Transcript.ToolCall(
        id: "c-1",
        toolName: "getWeather",
        arguments: GeneratedContent(properties: [:])
      )
      let entries: [Transcript.Entry] = [
        .instructions(
          Transcript.Instructions(
            segments: [.text(Transcript.TextSegment(content: "System"))],
            toolDefinitions: []
          )
        ),
        .prompt(Transcript.Prompt(segments: [.text(Transcript.TextSegment(content: "First"))])),
        .response(respP1),
        .data(gPrompt1.transcriptRepresentation),
        .prompt(Transcript.Prompt(segments: [.text(Transcript.TextSegment(content: "Second"))])),
        .response(respInterim),
        .toolCalls(Transcript.ToolCalls(id: "tc-1", [call])),
        .data(gInterim.transcriptRepresentation),
        .toolOutput(
          Transcript.ToolOutput(
            id: "c-1",
            toolName: "getWeather",
            segments: [.text(Transcript.TextSegment(content: "20C"))]
          )
        ),
        .response(respFinal),
        .data(gFinal.transcriptRepresentation),
      ]
      return ScopedTranscriptFixture(
        source1: source1,
        source2: source2,
        respP1: respP1,
        respInterim: respInterim,
        respFinal: respFinal,
        entries: entries,
        transcript: Transcript(entries: entries)
      )
    }
  }
#endif  // compiler(>=6.4.2) && (FoundationModelsFake || canImport(FoundationModels))
