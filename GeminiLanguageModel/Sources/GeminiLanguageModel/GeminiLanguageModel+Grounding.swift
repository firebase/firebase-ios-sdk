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
  public import Foundation
  #if FoundationModelsFake
    public import FoundationModelsFake
  #else
    public import FoundationModels
  #endif
  #if canImport(UniformTypeIdentifiers)
    public import UniformTypeIdentifiers
  #endif
  @_spi(GeminiWireTypes) import _GeminiGenerateContentWire

  // MARK: - LanguageModel Data Entry Support

  @available(iOS 27.0, macOS 27.0, watchOS 27.0, visionOS 27.0, *)
  @available(tvOS, unavailable)
  extension GeminiLanguageModel {
    /// Returns whether this model recognizes `Transcript.DataEntry` values of the given uniform
    /// type identifier.
    ///
    /// Returns `true` for Gemini's grounding (``Grounding/contentType``) and companion server-tool
    /// context data entries.
    ///
    /// - Note: When Google Search runs, this model adds Gemini data entries to the session's
    ///   transcript. When a `LanguageModelSession.DynamicProfile` switches to a model that doesn't
    ///   support those entries, remove `.data` entries in a `historyTransform` (or initialize the
    ///   target session with a pre-filtered `Transcript` if the runtime validates transcript data
    ///   entry types before running `historyTransform`).
    ///
    /// - Parameter type: The uniform type identifier to check.
    /// - Returns: `true` if `type` is a Gemini-owned transcript data entry type; otherwise `false`.
    @available(iOS 27.2, macOS 27.2, watchOS 27.2, visionOS 27.2, *)
    @available(tvOS, unavailable)
    public nonisolated(nonsending) func supportsDataEntryType(
      _ type: UTType
    ) async throws -> Bool {
      GeminiDataEntryKind(contentType: type) != nil
    }
  }

  // MARK: - Grounding

  @available(iOS 27.2, macOS 27.2, watchOS 27.2, visionOS 27.2, *)
  @available(tvOS, unavailable)
  extension GeminiLanguageModel {
    /// **[Public Preview]** Attribution and Search Suggestions returned when Gemini grounds a
    /// response with Google Search.
    ///
    /// > Warning: This API is a public preview and may be subject to change.
    ///
    /// When ``searchSuggestions`` is non-empty, render each widget's
    /// ``SearchSuggestions/renderedHTML`` verbatim—with no style, font, or color edits and no
    /// interspersed content—at the width of the grounded response, opening taps directly on Google
    /// Search with no interstitials or redirects.
    ///
    /// `Grounding` entries remain in the session's `Transcript` as `Transcript.DataEntry` values
    /// until removed or replaced. Your app is responsible for transcript retention and for deleting
    /// interim non-displayed grounded results once a final result is generated.
    public struct Grounding: Sendable, Hashable, Identifiable {
      /// The uniform type identifier for `Grounding` transcript data entries
      /// (`com.google.gemini.language-model.grounding`, conforming to `.json`).
      public static let contentType = GeminiDataEntryKind.grounding.contentType

      /// The identifier of the underlying `Transcript.DataEntry` for a single-turn grounding, or
      /// the identifier of the last contributing entry for a merged multi-turn `Grounding`.
      public let id: String

      /// Search Suggestions widgets that must be displayed verbatim alongside the grounded response
      /// when non-empty.
      public let searchSuggestions: [SearchSuggestions]

      /// Surfaced web search queries. This lists surfaced queries only and is not a count of billed
      /// queries.
      public let webSearchQueries: [String]

      /// Web sources cited or retrieved to ground the response.
      public let sources: [Source]

      /// Text spans in the associated response linked to entries in ``sources``.
      public let citations: [Citation]

      /// Internal link to the `Transcript.Response.id` that `citations` index.
      let responseEntryID: String?

      /// Returns the valid sources referenced by `citation.sourceIndices`, in order.
      ///
      /// - Parameter citation: A citation from ``citations``.
      /// - Returns: The matching elements from ``sources`` for each in-bounds index.
      public func sources(for citation: Citation) -> [Source] {
        citation.sourceIndices.compactMap { index in
          sources.indices.contains(index) ? sources[index] : nil
        }
      }

      /// Merges one or more per-turn `Grounding` values without an asymmetric single-entry fast
      /// path.
      ///
      /// Suggestions, queries, and sources are unioned in first-seen order. Citations are included
      /// strictly from entries whose `responseEntryID` equals the non-nil `responseEntryID`
      /// parameter, with `sourceIndices` remapped into the merged `sources` array and citations
      /// whose remapped indices are empty dropped. The returned `id` is the last included entry's
      /// `id`.
      static func merged(
        _ groundings: [Grounding],
        responseEntryID: String?
      ) -> Grounding? {
        var mergedSuggestions: [SearchSuggestions] = []
        var seenSuggestionHTML: Set<String> = []
        var mergedQueries: [String] = []
        var seenQueries: Set<String> = []
        var mergedSources: [Source] = []
        var sourceIndexBySource: [Source: Int] = [:]
        var mergedCitations: [Citation] = []
        var lastID: String?

        for grounding in groundings {
          guard
            !grounding.searchSuggestions.isEmpty || !grounding.webSearchQueries.isEmpty
              || !grounding.sources.isEmpty || !grounding.citations.isEmpty
          else {
            continue
          }
          lastID = grounding.id

          for suggestion in grounding.searchSuggestions
          where seenSuggestionHTML.insert(suggestion.renderedHTML).inserted {
            mergedSuggestions.append(suggestion)
          }

          for query in grounding.webSearchQueries where seenQueries.insert(query).inserted {
            mergedQueries.append(query)
          }

          var indexMap: [Int: Int] = [:]
          for (localIndex, source) in grounding.sources.enumerated() {
            if let existingIndex = sourceIndexBySource[source] {
              indexMap[localIndex] = existingIndex
            } else {
              let mergedIndex = mergedSources.count
              sourceIndexBySource[source] = mergedIndex
              mergedSources.append(source)
              indexMap[localIndex] = mergedIndex
            }
          }

          if let responseEntryID, grounding.responseEntryID == responseEntryID {
            for citation in grounding.citations {
              var seenIndices: Set<Int> = []
              var remappedIndices: [Int] = []
              for localIndex in citation.sourceIndices {
                if let mergedIndex = indexMap[localIndex],
                  seenIndices.insert(mergedIndex).inserted
                {
                  remappedIndices.append(mergedIndex)
                }
              }
              if !remappedIndices.isEmpty {
                mergedCitations.append(
                  Citation(
                    utf8ByteRange: citation.utf8ByteRange,
                    text: citation.text,
                    sourceIndices: remappedIndices
                  )
                )
              }
            }
          }
        }

        guard let lastID,
          !mergedSuggestions.isEmpty || !mergedQueries.isEmpty || !mergedSources.isEmpty
            || !mergedCitations.isEmpty
        else {
          return nil
        }

        return Grounding(
          id: lastID,
          searchSuggestions: mergedSuggestions,
          webSearchQueries: mergedQueries,
          sources: mergedSources,
          citations: mergedCitations,
          responseEntryID: responseEntryID
        )
      }
    }
  }

  @available(iOS 27.2, macOS 27.2, watchOS 27.2, visionOS 27.2, *)
  @available(tvOS, unavailable)
  extension GeminiLanguageModel.Grounding {
    /// **[Public Preview]** A Google Search Suggestions HTML/CSS widget.
    ///
    /// > Warning: This API is a public preview and may be subject to change.
    ///
    /// Render ``renderedHTML`` verbatim—with no style, font, or color edits and no interspersed
    /// content—matching the width of the grounded response, and navigate taps directly to Google
    /// Search with no interstitials or redirects.
    ///
    /// Note that widgets stored inside `Transcript` remain persisted until removed; delete interim
    /// non-displayed grounded results once a final result is generated.
    public struct SearchSuggestions: Sendable, Hashable {
      /// Unmodified HTML and CSS to render (for example in a `WKWebView`) verbatim—with no style,
      /// font, or color edits and no interspersed content—at the width of the grounded response,
      /// opening taps directly on Google Search with no interstitials or redirects.
      public let renderedHTML: String
    }

    /// **[Public Preview]** A web source used to ground a response.
    ///
    /// > Warning: This API is a public preview and may be subject to change.
    ///
    /// Link directly to ``url`` with no interstitials, redirects, or per-link click tracking.
    public struct Source: Sendable, Hashable {
      /// The URL of the source page, if valid and provided. Link directly to this URL with no
      /// interstitials, redirects, or per-link click tracking.
      public let url: URL?

      /// The title of the source page, if provided.
      public let title: String?

      /// The source domain, if the backend returns one. It may be `nil` depending on the backend.
      public let domain: String?
    }

    /// **[Public Preview]** A cited span within a model's response text.
    ///
    /// > Warning: This API is a public preview and may be subject to change.
    public struct Citation: Sendable, Hashable {
      /// Inclusive-start, exclusive-end UTF-8 byte offsets into the response's raw streamed text
      /// (for `String` responses, `response.content`).
      public let utf8ByteRange: Range<Int>

      /// The cited text snapshot, if returned by the backend.
      public let text: String?

      /// Zero-based indices into the enclosing ``GeminiLanguageModel/Grounding/sources`` array.
      public let sourceIndices: [Int]

      /// Resolves ``utf8ByteRange`` to a `String.Index` range in `text`, or returns `nil` if the
      /// offsets are out of bounds, empty, split a UTF-8 scalar or extended grapheme cluster, or
      /// disagree with ``text``.
      ///
      /// Offsets index the raw streamed response text (`response.content` for `String` responses).
      /// For `@Generable` output, whitespace may differ in `rawContent.jsonString`, so prefer
      /// ``GeminiLanguageModel/Grounding/searchSuggestions``,
      /// ``GeminiLanguageModel/Grounding/sources``,
      /// ``GeminiLanguageModel/Grounding/webSearchQueries``, and ``text``.
      ///
      /// - Parameter text: The response text to index into.
      /// - Returns: The matching range in `text`, or `nil` if resolution fails.
      public func range(in text: String) -> Range<String.Index>? {
        guard utf8ByteRange.lowerBound >= 0, !utf8ByteRange.isEmpty else {
          return nil
        }
        let utf8 = text.utf8
        guard
          let lowerUTF8 = utf8.index(
            utf8.startIndex,
            offsetBy: utf8ByteRange.lowerBound,
            limitedBy: utf8.endIndex
          ),
          let upperUTF8 = utf8.index(
            lowerUTF8,
            offsetBy: utf8ByteRange.count,
            limitedBy: utf8.endIndex
          ),
          let lower = lowerUTF8.samePosition(in: text),
          let upper = upperUTF8.samePosition(in: text)
        else {
          return nil
        }
        if let citedText = self.text, !citedText.isEmpty, text[lower..<upper] != citedText[...] {
          return nil
        }
        return lower..<upper
      }
    }
  }

  // MARK: - DataEntryRepresentable

  @available(iOS 27.2, macOS 27.2, watchOS 27.2, visionOS 27.2, *)
  @available(tvOS, unavailable)
  extension GeminiLanguageModel.Grounding: DataEntryRepresentable {
    private static let currentPayloadVersion = 1

    private struct Payload: Codable {
      var version: Int
      var responseEntryID: String?
      var searchSuggestions: [SearchSuggestionsPayload]
      var webSearchQueries: [String]
      var sources: [SourcePayload]
      var citations: [CitationPayload]
    }

    private struct SearchSuggestionsPayload: Codable {
      var renderedHTML: String
    }

    private struct SourcePayload: Codable {
      var url: String?
      var title: String?
      var domain: String?
    }

    private struct CitationPayload: Codable {
      var startByte: Int
      var endByte: Int
      var text: String?
      var sourceIndices: [Int]
    }

    /// Creates a `Grounding` value from a `Transcript.DataEntry`.
    ///
    /// - Parameter entry: A transcript data entry whose `contentType` matches ``contentType``.
    /// - Throws: `DecodingError` if `entry.contentType` does not match, the payload JSON is
    ///   malformed, the envelope version is unsupported, or any citation byte range is invalid.
    public init(_ entry: Transcript.DataEntry) throws {
      guard GeminiDataEntryKind(contentType: entry.contentType) == .grounding else {
        throw DecodingError.dataCorrupted(
          DecodingError.Context(
            codingPath: [],
            debugDescription: "Unexpected grounding contentType: \(entry.contentType.identifier)."
          )
        )
      }

      let payload = try JSONDecoder().decode(Payload.self, from: entry.content)
      guard payload.version == Self.currentPayloadVersion else {
        throw DecodingError.dataCorrupted(
          DecodingError.Context(
            codingPath: [],
            debugDescription: "Unsupported grounding payload version: \(payload.version)."
          )
        )
      }

      var decodedCitations: [Citation] = []
      decodedCitations.reserveCapacity(payload.citations.count)
      for citation in payload.citations {
        guard citation.startByte >= 0, citation.endByte > citation.startByte else {
          throw DecodingError.dataCorrupted(
            DecodingError.Context(
              codingPath: [],
              debugDescription:
                "Invalid citation byte range: \(citation.startByte)..<\(citation.endByte)."
            )
          )
        }
        decodedCitations.append(
          Citation(
            utf8ByteRange: citation.startByte..<citation.endByte,
            text: citation.text,
            sourceIndices: citation.sourceIndices
          )
        )
      }

      self.init(
        id: entry.id,
        searchSuggestions: payload.searchSuggestions.map {
          SearchSuggestions(renderedHTML: $0.renderedHTML)
        },
        webSearchQueries: payload.webSearchQueries,
        sources: payload.sources.map {
          Source(
            url: $0.url.flatMap(URL.init(string:)),
            title: $0.title,
            domain: $0.domain
          )
        },
        citations: decodedCitations,
        responseEntryID: payload.responseEntryID
      )
    }

    /// The `Transcript.DataEntry` encoding of this grounding payload using sorted JSON keys.
    public var transcriptRepresentation: Transcript.DataEntry {
      let payload = Payload(
        version: Self.currentPayloadVersion,
        responseEntryID: responseEntryID,
        searchSuggestions: searchSuggestions.map {
          SearchSuggestionsPayload(renderedHTML: $0.renderedHTML)
        },
        webSearchQueries: webSearchQueries,
        sources: sources.map {
          SourcePayload(url: $0.url?.absoluteString, title: $0.title, domain: $0.domain)
        },
        citations: citations.map {
          CitationPayload(
            startByte: $0.utf8ByteRange.lowerBound,
            endByte: $0.utf8ByteRange.upperBound,
            text: $0.text,
            sourceIndices: $0.sourceIndices
          )
        }
      )

      let encoder = JSONEncoder()
      encoder.outputFormatting = [.sortedKeys]
      do {
        let data = try encoder.encode(payload)
        return Transcript.DataEntry(id: id, contentType: Self.contentType, content: data)
      } catch {
        preconditionFailure("Failed to encode Grounding payload: \(error)")
      }
    }
  }

  // MARK: - Metadata Namespace Proxies

  @available(iOS 27.2, macOS 27.2, watchOS 27.2, visionOS 27.2, *)
  @available(tvOS, unavailable)
  extension GeminiLanguageModel {
    /// **[Public Preview]** Gemini-specific metadata proxy for a response or streamed snapshot.
    ///
    /// > Warning: This API is a public preview and may be subject to change.
    public struct ResponseMetadata: Sendable {
      /// The response's transcript entries slice.
      let transcriptEntries: ArraySlice<Transcript.Entry>

      /// Combined grounding across the turns of this response, with
      /// ``GeminiLanguageModel/Grounding/citations`` scoped strictly to the final
      /// `Transcript.Response` entry.
      ///
      /// For a single-turn grounding, ``GeminiLanguageModel/Grounding/id`` is the underlying
      /// `Transcript.DataEntry.id`; for a merged multi-turn grounding, it is the identifier of the
      /// last contributing entry.
      ///
      /// - Note: On the Gemini Developer API, structured output (`generating:` or
      ///   `GenerationSchema`) with Google Search currently returns no grounding metadata, so this
      ///   property is `nil`.
      /// - Note: Grounding arrives at the end of a model turn and may be absent from streamed
      ///   `LanguageModelSession.ResponseStream.Snapshot` values; call
      ///   `ResponseStream.collect()` or read `session.transcript` after generation finishes.
      public var grounding: Grounding? {
        var lastResponseID: String?
        for entry in transcriptEntries.reversed() {
          if case .response(let response) = entry {
            lastResponseID = response.id
            break
          }
        }
        return Grounding.merged(
          transcriptEntries.gemini.groundings,
          responseEntryID: lastResponseID
        )
      }
    }

    /// **[Public Preview]** Gemini-specific metadata proxy for a collection of transcript entries.
    ///
    /// > Warning: This API is a public preview and may be subject to change.
    public struct TranscriptMetadata<Entries: BidirectionalCollection>
    where Entries.Element == Transcript.Entry {
      /// The underlying bidirectional collection of transcript entries.
      let entries: Entries

      /// All per-turn ``GeminiLanguageModel/Grounding`` entries in the collection, in order.
      public var groundings: [Grounding] {
        entries.compactMap(\.geminiGrounding)
      }

      /// Returns combined grounding for `response` across the prompt's model turns up through
      /// `response`, with ``GeminiLanguageModel/Grounding/citations`` scoped strictly to
      /// `response.id`.
      ///
      /// For a single-turn grounding, ``GeminiLanguageModel/Grounding/id`` is the underlying
      /// `Transcript.DataEntry.id`; for a merged multi-turn grounding, it is the identifier of the
      /// last contributing entry.
      ///
      /// - Note: On the Gemini Developer API, structured output (`generating:` or
      ///   `GenerationSchema`) with Google Search currently returns no grounding metadata, so this
      ///   method returns `nil`.
      ///
      /// - Parameter response: The response entry to retrieve grounding for.
      /// - Returns: The merged grounding for `response`, or `nil` if `response` is absent or has no
      ///   associated grounding.
      public func grounding(for response: Transcript.Response) -> Grounding? {
        guard
          let targetIndex = entries.lastIndex(where: { entry in
            if case .response(let candidate) = entry {
              return candidate.id == response.id
            }
            return false
          })
        else {
          return nil
        }

        var sliceStart = targetIndex
        while sliceStart > entries.startIndex {
          let previous = entries.index(before: sliceStart)
          switch entries[previous] {
          case .prompt, .instructions:
            break
          default:
            sliceStart = previous
            continue
          }
          break
        }

        var sliceEnd = entries.index(after: targetIndex)
        while sliceEnd < entries.endIndex {
          switch entries[sliceEnd] {
          case .prompt, .toolOutput, .response, .instructions:
            break
          default:
            sliceEnd = entries.index(after: sliceEnd)
            continue
          }
          break
        }

        return Grounding.merged(
          entries[sliceStart..<sliceEnd].compactMap(\.geminiGrounding),
          responseEntryID: response.id
        )
      }
    }
  }

  @available(iOS 27.2, macOS 27.2, watchOS 27.2, visionOS 27.2, *)
  @available(tvOS, unavailable)
  extension GeminiLanguageModel.TranscriptMetadata: Sendable where Entries: Sendable {}

  @available(iOS 27.2, macOS 27.2, watchOS 27.2, visionOS 27.2, *)
  @available(tvOS, unavailable)
  extension LanguageModelSession.Response {
    /// Gemini-specific metadata associated with this response.
    public var gemini: GeminiLanguageModel.ResponseMetadata {
      GeminiLanguageModel.ResponseMetadata(transcriptEntries: transcriptEntries)
    }
  }

  @available(iOS 27.2, macOS 27.2, watchOS 27.2, visionOS 27.2, *)
  @available(tvOS, unavailable)
  extension LanguageModelSession.ResponseStream.Snapshot {
    /// Gemini metadata present in the snapshot so far.
    ///
    /// Grounding arrives at the end of a model turn and may be absent from streamed snapshots; call
    /// `ResponseStream.collect()` or read `session.transcript` after generation finishes to read
    /// final grounding reliably.
    public var gemini: GeminiLanguageModel.ResponseMetadata {
      GeminiLanguageModel.ResponseMetadata(transcriptEntries: transcriptEntries)
    }
  }

  @available(iOS 27.2, macOS 27.2, watchOS 27.2, visionOS 27.2, *)
  @available(tvOS, unavailable)
  extension BidirectionalCollection where Element == Transcript.Entry {
    /// Gemini-specific metadata accessor for this collection of transcript entries.
    public var gemini: GeminiLanguageModel.TranscriptMetadata<Self> {
      GeminiLanguageModel.TranscriptMetadata(entries: self)
    }
  }

  @available(iOS 27.2, macOS 27.2, watchOS 27.2, visionOS 27.2, *)
  @available(tvOS, unavailable)
  extension Transcript.Entry {
    /// The decoded `GeminiLanguageModel.Grounding` if this entry is a valid grounding `.data`
    /// entry; otherwise `nil`.
    var geminiGrounding: GeminiLanguageModel.Grounding? {
      guard case .data(let dataEntry) = self else { return nil }
      return try? GeminiLanguageModel.Grounding(dataEntry)
    }
  }

  // MARK: - Grounding Accumulator

  /// Accumulates grounding metadata and per-turn `GOOGLE_SEARCH_WEB` fallback fields across the
  /// streamed chunks of a single model turn.
  @available(iOS 27.0, macOS 27.0, watchOS 27.0, visionOS 27.0, *)
  @available(tvOS, unavailable)
  struct GeminiGroundingAccumulator: Sendable {
    private var webSearchQueries: [String] = []
    private var seenWebSearchQueries: Set<String> = []
    private var latestSearchEntryPointHTML: String?
    private var wireChunks: [Shared.GroundingChunk] = []
    private var wireSupports: [Shared.GroundingSupport] = []
    private var fallbackQueries: [String] = []
    private var seenFallbackQueries: Set<String> = []
    private var fallbackSearchSuggestionsHTML: [String] = []
    private var seenFallbackSuggestionsHTML: Set<String> = []

    /// Merges a `candidate.groundingMetadata` snapshot from a streamed chunk.
    ///
    /// Queries are unioned in first-seen order; `searchEntryPoint.renderedContent`,
    /// `groundingChunks`, and `groundingSupports` replace earlier values whenever non-empty to
    /// match cumulative SSE snapshot semantics and keep `groundingChunkIndices` aligned.
    ///
    /// - Parameter metadata: The wire grounding metadata snapshot.
    mutating func merge(_ metadata: Shared.GroundingMetadata) {
      if let queries = metadata.webSearchQueries {
        Self.appendUniqueNonEmpty(queries, to: &webSearchQueries, seen: &seenWebSearchQueries)
      }
      if let html = metadata.searchEntryPoint?.renderedContent, !html.isEmpty {
        latestSearchEntryPointHTML = html
      }
      if let chunks = metadata.groundingChunks, !chunks.isEmpty {
        wireChunks = chunks
      }
      if let supports = metadata.groundingSupports, !supports.isEmpty {
        wireSupports = supports
      }
    }

    /// Collects per-turn fallback queries and Search Suggestions HTML from `GOOGLE_SEARCH_WEB`
    /// `toolCall` and `toolResponse` parts.
    ///
    /// - Parameter part: A validated wire part from the first candidate.
    mutating func recordPart(_ part: Shared.Part) {
      switch part.data {
      case .toolCall(let call) where call.toolType == .googleSearchWeb:
        if let queriesValue = call.args?["queries"] {
          Self.appendUniqueNonEmpty(
            Self.extractStrings(from: queriesValue),
            to: &fallbackQueries,
            seen: &seenFallbackQueries
          )
        }
      case .toolResponse(let response) where response.toolType == .googleSearchWeb:
        if let suggestionsValue = response.response?["search_suggestions"] {
          Self.appendUniqueNonEmpty(
            Self.extractStrings(from: suggestionsValue),
            to: &fallbackSearchSuggestionsHTML,
            seen: &seenFallbackSuggestionsHTML
          )
        }
      default:
        break
      }
    }

    /// Builds the final normalized `Grounding` for the completed turn, or returns `nil` when all
    /// fields are empty.
    ///
    /// - Parameters:
    ///   - id: The unique identifier matching the emitted `Transcript.DataEntry.id`.
    ///   - responseEntryID: The `Transcript.Response.id` for this turn when visible response text
    ///     was emitted, or `nil` for tool-only turns.
    ///   - recorder: The `ModelTurnRecorder` that recorded this turn's parts in lockstep.
    /// - Returns: The normalized `Grounding`, or `nil` if no grounding data was collected.
    @available(iOS 27.2, macOS 27.2, watchOS 27.2, visionOS 27.2, *)
    @available(tvOS, unavailable)
    func build(
      id: String,
      responseEntryID: String?,
      recorder: ModelTurnRecorder
    ) -> GeminiLanguageModel.Grounding? {
      let finalQueries = webSearchQueries.isEmpty ? fallbackQueries : webSearchQueries
      let finalSuggestions =
        latestSearchEntryPointHTML.map {
          [GeminiLanguageModel.Grounding.SearchSuggestions(renderedHTML: $0)]
        }
        ?? fallbackSearchSuggestionsHTML.map(
          GeminiLanguageModel.Grounding.SearchSuggestions.init(renderedHTML:)
        )

      var sources: [GeminiLanguageModel.Grounding.Source] = []
      var wireToSourceIndex: [Int: Int] = [:]
      for (wireIndex, chunk) in wireChunks.enumerated() {
        guard let web = chunk.web else { continue }
        let uri = web.uri?.isEmpty == false ? web.uri : nil
        let title = web.title?.isEmpty == false ? web.title : nil
        let domain = web.domain?.isEmpty == false ? web.domain : nil
        let url = uri.flatMap(URL.init(string:))
        guard url != nil || title != nil || domain != nil else { continue }
        wireToSourceIndex[wireIndex] = sources.count
        sources.append(GeminiLanguageModel.Grounding.Source(url: url, title: title, domain: domain))
      }

      var citations: [GeminiLanguageModel.Grounding.Citation] = []
      for support in wireSupports {
        guard let segment = support.segment,
          let wireIndices = support.groundingChunkIndices,
          !wireIndices.isEmpty
        else {
          continue
        }
        var seenSourceIndices: Set<Int> = []
        var remappedIndices: [Int] = []
        for wireIndex in wireIndices {
          if let sourceIndex = wireToSourceIndex[wireIndex],
            seenSourceIndices.insert(sourceIndex).inserted
          {
            remappedIndices.append(sourceIndex)
          }
        }
        guard !remappedIndices.isEmpty,
          let byteRange = Self.resolveUTF8ByteRange(for: segment, recorder: recorder)
        else {
          continue
        }
        citations.append(
          GeminiLanguageModel.Grounding.Citation(
            utf8ByteRange: byteRange,
            text: segment.text,
            sourceIndices: remappedIndices
          )
        )
      }

      guard
        !finalSuggestions.isEmpty || !finalQueries.isEmpty || !sources.isEmpty
          || !citations.isEmpty
      else {
        return nil
      }

      return GeminiLanguageModel.Grounding(
        id: id,
        searchSuggestions: finalSuggestions,
        webSearchQueries: finalQueries,
        sources: sources,
        citations: citations,
        responseEntryID: responseEntryID
      )
    }

    private static func resolveUTF8ByteRange(
      for segment: Shared.Segment,
      recorder: ModelTurnRecorder
    ) -> Range<Int>? {
      let rawStart = segment.startIndex ?? 0
      guard let rawEnd = segment.endIndex, rawStart >= 0, rawEnd > rawStart else {
        return nil
      }
      let utf8 = recorder.responseText.utf8
      let totalBytes = utf8.count
      guard totalBytes > 0 else {
        return nil
      }

      func checkedRange(baseOffset: Int) -> Range<Int>? {
        guard baseOffset >= 0, baseOffset <= Int.max - rawEnd, baseOffset + rawEnd <= totalBytes
        else {
          return nil
        }
        return (baseOffset + rawStart)..<(baseOffset + rawEnd)
      }

      if let citedText = segment.text, !citedText.isEmpty {
        var candidates: [Int] = []
        if let partIndex = segment.partIndex {
          if let partRange = recorder.logicalPartRanges[partIndex] {
            candidates.append(partRange.lowerBound)
          } else if partIndex == 0 {
            candidates.append(0)
          }
        } else {
          candidates.append(0)
        }

        for baseOffset in candidates {
          guard let range = checkedRange(baseOffset: baseOffset) else { continue }
          let lower = utf8.index(utf8.startIndex, offsetBy: range.lowerBound)
          let upper = utf8.index(lower, offsetBy: range.count)
          if utf8[lower..<upper].elementsEqual(citedText.utf8) {
            return range
          }
        }
        return nil
      }

      if let partIndex = segment.partIndex {
        guard let partRange = recorder.logicalPartRanges[partIndex], rawEnd <= partRange.count
        else {
          return nil
        }
        return checkedRange(baseOffset: partRange.lowerBound)
      }

      guard recorder.visibleTextPartCount == 1 else {
        return nil
      }
      return checkedRange(baseOffset: 0)
    }

    private static func extractStrings(from value: Core.JSONValue) -> [String] {
      switch value {
      case .string(let string):
        [string]
      case .array(let values):
        values.compactMap { element in
          if case .string(let string) = element {
            return string
          }
          return nil
        }
      default:
        []
      }
    }

    private static func appendUniqueNonEmpty(
      _ values: [String],
      to destination: inout [String],
      seen: inout Set<String>
    ) {
      for value in values where !value.isEmpty && seen.insert(value).inserted {
        destination.append(value)
      }
    }
  }
#endif  // compiler(>=6.4.2) && (FoundationModelsFake || canImport(FoundationModels))
