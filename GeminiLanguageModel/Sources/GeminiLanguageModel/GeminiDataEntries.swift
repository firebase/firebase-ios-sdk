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
  #if canImport(UniformTypeIdentifiers)
    import UniformTypeIdentifiers
  #endif
  @_spi(GeminiWireTypes) import _GeminiGenerateContentWire

  /// Identifiers for `Transcript.DataEntry` payloads owned by `GeminiLanguageModel`.
  @available(iOS 27.0, macOS 27.0, watchOS 27.0, visionOS 27.0, *)
  @available(tvOS, unavailable)
  enum GeminiDataEntryKind: CaseIterable, Sendable, Equatable {
    /// Public Google Search grounding attribution payload.
    case grounding

    /// Internal opaque turn-context payload for circulating server-side tool parts.
    case serverToolContext

    /// The lowercase reverse-DNS uniform type identifier string.
    var identifier: String {
      switch self {
      case .grounding:
        "com.google.gemini.language-model.grounding"
      case .serverToolContext:
        "com.google.gemini.language-model.server-tool-context"
      }
    }

    /// The exported uniform type identifier conforming to `.json`.
    ///
    /// Uses `UTType(exportedAs:conformingTo:)` because SwiftPM targets do not ship an `Info.plist`,
    /// where `UTType(_:)` would return `nil` for undeclared custom identifiers on Apple platforms.
    var contentType: UTType {
      UTType(exportedAs: identifier, conformingTo: .json)
    }

    /// Matches a uniform type identifier using exact ASCII case-insensitive comparison.
    ///
    /// - Parameter contentType: The uniform type identifier to match.
    init?(contentType: UTType) {
      let normalized = contentType.identifier.lowercased()
      guard let match = Self.allCases.first(where: { $0.identifier == normalized }) else {
        return nil
      }
      self = match
    }
  }

  /// Opaque, versioned payload preserving a model turn's verbatim wire `Shared.Part` sequence when
  /// the turn contains server-side tool parts.
  @available(iOS 27.0, macOS 27.0, watchOS 27.0, visionOS 27.0, *)
  @available(tvOS, unavailable)
  struct ServerToolContext: Codable, Sendable, Equatable {
    /// The current envelope schema version.
    static let currentVersion = 1

    /// The backend tag for Generate Content wire payloads.
    static let generateContentBackend = "generateContent"

    /// The envelope schema version.
    var version = Self.currentVersion

    /// The wire backend tag (`"generateContent"`).
    var backend = Self.generateContentBackend

    /// The canonical `ModelResource.payloadResourceName` that produced `parts`.
    var model: String

    /// The verbatim model-turn parts recorded from the stream.
    var parts: [Shared.Part]

    /// Encodes this context deterministically with sorted JSON keys.
    ///
    /// - Returns: The UTF-8 JSON bytes representing this context.
    /// - Throws: An encoding error if serialization fails.
    func encoded() throws -> Data {
      let encoder = JSONEncoder()
      encoder.outputFormatting = [.sortedKeys]
      return try encoder.encode(self)
    }

    /// Decodes a `ServerToolContext` payload, failing closed on unsupported versions, unknown
    /// backends, empty model identifiers, or malformed JSON.
    ///
    /// - Parameter data: The raw JSON payload from a `Transcript.DataEntry`.
    /// - Returns: A validated `ServerToolContext`, or `nil` if decoding or validation fails.
    static func decoded(from data: Data) -> ServerToolContext? {
      guard let context = try? JSONDecoder().decode(ServerToolContext.self, from: data),
        context.version == currentVersion,
        context.backend == generateContentBackend,
        !context.model.isEmpty
      else {
        return nil
      }
      return context
    }

    /// Returns whether `part` represents a server-side tool invocation or output.
    ///
    /// Shared by `ModelTurnRecorder` (to decide whether to emit a `ServerToolContext` entry) and
    /// `GeminiLanguageModel.Executor` (to avoid forwarding server-tool signatures onto
    /// `.reasoning` entries).
    ///
    /// - Parameter part: The wire part to inspect.
    /// - Returns: `true` for `.toolCall`, `.toolResponse`, `.executableCode`, and
    ///   `.codeExecutionResult`; otherwise `false`.
    static func isServerToolPart(_ part: Shared.Part) -> Bool {
      switch part.data {
      case .toolCall, .toolResponse, .executableCode, .codeExecutionResult:
        true
      default:
        false
      }
    }
  }

  /// Records a single streamed model turn's wire parts while preserving `thoughtSignature` and
  /// auxiliary-field isolation and tracking visible-text UTF-8 byte ranges for citation resolution.
  @available(iOS 27.0, macOS 27.0, watchOS 27.0, visionOS 27.0, *)
  @available(tvOS, unavailable)
  struct ModelTurnRecorder: Sendable {
    /// The recorded wire parts for the turn.
    private(set) var parts: [Shared.Part] = []

    /// The concatenated visible (non-thought) response text for the turn.
    private(set) var responseText = ""

    /// Maps each non-empty, non-thought `.text` part's index in `parts` to its UTF-8 byte range in
    /// `responseText`.
    private(set) var logicalPartRanges: [Int: Range<Int>] = [:]

    /// The count of non-empty, non-thought `.text` parts in `parts`.
    private(set) var visibleTextPartCount = 0

    /// Whether at least one recorded part satisfied `ServerToolContext.isServerToolPart(_:)`.
    private(set) var containsServerToolParts = false

    /// Records a validated wire part from the first candidate of a streamed response chunk.
    ///
    /// - Parameters:
    ///   - rawPart: The incoming wire part.
    ///   - functionCallID: For `.functionCall` parts, the exact call identifier emitted on the
    ///     `.toolCalls` channel event so replayed `functionCall.id` matches
    ///     `Transcript.ToolOutput.id`.
    mutating func record(_ rawPart: Shared.Part, functionCallID: String? = nil) {
      var part = rawPart
      if part.thoughtSignature?.isEmpty == true {
        part.thoughtSignature = nil
      }

      if ServerToolContext.isServerToolPart(part) {
        containsServerToolParts = true
      }

      if case .functionCall(var call) = part.data, let functionCallID {
        call.id = functionCallID
        part.data = .functionCall(call)
      }

      switch part.data {
      case .none where Self.hasOnlyTextAndThoughtFields(part, allowingSignature: true):
        if let signature = part.thoughtSignature {
          if let lastIndex = parts.indices.last,
            case .text = parts[lastIndex].data,
            parts[lastIndex].thoughtSignature == nil
          {
            parts[lastIndex].thoughtSignature = signature
          } else {
            parts.append(
              Shared.Part {
                $0.data = .text("")
                $0.thought = true
                $0.thoughtSignature = signature
              }
            )
          }
        }

      case .text("") where Self.hasOnlyTextAndThoughtFields(part, allowingSignature: true):
        if let signature = part.thoughtSignature {
          let isThought = part.thought == true
          if let lastIndex = parts.indices.last,
            case .text = parts[lastIndex].data,
            parts[lastIndex].thoughtSignature == nil,
            (parts[lastIndex].thought == true) == isThought
          {
            parts[lastIndex].thoughtSignature = signature
          } else {
            parts.append(part)
          }
        }

      case .text(let text) where !text.isEmpty:
        let isThought = part.thought == true
        if let lastIndex = parts.indices.last,
          case .text(let previousText) = parts[lastIndex].data,
          (parts[lastIndex].thought == true) == isThought,
          Self.hasOnlyTextAndThoughtFields(parts[lastIndex], allowingSignature: false),
          Self.hasOnlyTextAndThoughtFields(part, allowingSignature: false)
        {
          parts[lastIndex].data = .text(previousText + text)
          if !isThought {
            let startOffset = logicalPartRanges[lastIndex]?.lowerBound ?? responseText.utf8.count
            responseText.append(text)
            logicalPartRanges[lastIndex] = startOffset..<responseText.utf8.count
          }
        } else {
          let newIndex = parts.count
          let startOffset = responseText.utf8.count
          parts.append(part)
          if !isThought {
            responseText.append(text)
            logicalPartRanges[newIndex] = startOffset..<responseText.utf8.count
            visibleTextPartCount += 1
          }
        }

      default:
        parts.append(part)
      }
    }

    /// Returns whether `part` has no populated generated fields other than `data`, `thought`, and
    /// optionally `thoughtSignature`.
    ///
    /// Uses `Shared.Part`'s `Equatable` conformance structurally so future fields added by wire
    /// typegen prevent silent merging or dropping.
    private static func hasOnlyTextAndThoughtFields(
      _ part: Shared.Part,
      allowingSignature: Bool = false
    ) -> Bool {
      var stripped = part
      stripped.data = nil
      stripped.thought = nil
      if allowingSignature {
        stripped.thoughtSignature = nil
      }
      return stripped == Shared.Part()
    }
  }

  /// Plans verbatim replay of validated `ServerToolContext` entries over maximal contiguous model
  /// runs in a `Transcript`.
  @available(iOS 27.0, macOS 27.0, watchOS 27.0, visionOS 27.0, *)
  @available(tvOS, unavailable)
  struct ServerToolContextReplay: Sendable {
    /// Replacement wire parts keyed by the starting index of each matched model run.
    let replacementParts: [Int: [Shared.Part]]

    /// Every entry index covered by a matched model run.
    let replacedIndices: Set<Int>

    /// Computes a replay plan for `entries` against `modelResourceName`.
    ///
    /// - Parameters:
    ///   - entries: The transcript entries in order.
    ///   - modelResourceName: The target model's canonical `payloadResourceName`. Pass `nil` to
    ///     fail closed (never replay).
    init(entries: [Transcript.Entry], modelResourceName: String?) {
      var replacementParts: [Int: [Shared.Part]] = [:]
      var replacedIndices: Set<Int> = []

      var index = entries.startIndex
      while index < entries.endIndex {
        guard Self.isModelRunEntry(entries[index]) else {
          index = entries.index(after: index)
          continue
        }
        let runStart = index
        while index < entries.endIndex, Self.isModelRunEntry(entries[index]) {
          index = entries.index(after: index)
        }
        if let parts = Self.matchingParts(
          for: entries[runStart..<index],
          modelResourceName: modelResourceName
        ) {
          replacementParts[runStart] = parts
          for replacedIndex in runStart..<index {
            replacedIndices.insert(replacedIndex)
          }
        }
      }

      self.replacementParts = replacementParts
      self.replacedIndices = replacedIndices
    }

    /// Returns whether `entry` belongs to a model run (rather than closing one).
    private static func isModelRunEntry(_ entry: Transcript.Entry) -> Bool {
      switch entry {
      case .reasoning, .response, .toolCalls:
        return true
      case .data(let dataEntry):
        if #available(iOS 27.2, macOS 27.2, watchOS 27.2, visionOS 27.2, *) {
          return GeminiDataEntryKind(contentType: dataEntry.contentType) != nil
        }
        return false
      case .prompt, .toolOutput, .instructions:
        return false
      @unknown default:
        return false
      }
    }

    /// Validates all seven replay invariants for a single maximal model run.
    private static func matchingParts(
      for run: ArraySlice<Transcript.Entry>,
      modelResourceName: String?
    ) -> [Shared.Part]? {
      guard let modelResourceName else {
        return nil
      }

      var rawContextCount = 0
      var contextContent: Data?
      var responseText = ""
      var reasoningText = ""
      var runToolCalls: [(id: String, toolName: String)] = []

      for entry in run {
        switch entry {
        case .data(let dataEntry):
          if #available(iOS 27.2, macOS 27.2, watchOS 27.2, visionOS 27.2, *) {
            if GeminiDataEntryKind(contentType: dataEntry.contentType) == .serverToolContext {
              rawContextCount += 1
              contextContent = dataEntry.content
            }
          }

        case .response(let response):
          for segment in response.segments {
            guard case .text(let textSegment) = segment else {
              return nil
            }
            responseText.append(textSegment.content)
          }

        case .reasoning(let reasoning):
          for segment in reasoning.segments {
            guard case .text(let textSegment) = segment else {
              return nil
            }
            reasoningText.append(textSegment.content)
          }

        case .toolCalls(let toolCalls):
          for call in toolCalls {
            runToolCalls.append((id: call.id, toolName: call.toolName))
          }

        default:
          return nil
        }
      }

      guard rawContextCount == 1,
        let contextContent,
        let context = ServerToolContext.decoded(from: contextContent),
        context.model == modelResourceName
      else {
        return nil
      }

      var recordedFunctionCalls: [(id: String?, name: String?)] = []
      var recordedResponseText = ""
      var recordedReasoningText = ""

      for part in context.parts {
        switch part.data {
        case .functionCall(let call):
          recordedFunctionCalls.append((id: call.id, name: call.name))
        case .text(let text):
          if part.thought == true {
            recordedReasoningText.append(text)
          } else {
            recordedResponseText.append(text)
          }
        default:
          break
        }
      }

      guard recordedFunctionCalls.count == runToolCalls.count else {
        return nil
      }
      for (recorded, transcriptCall) in zip(recordedFunctionCalls, runToolCalls) {
        guard recorded.id == transcriptCall.id, recorded.name == transcriptCall.toolName else {
          return nil
        }
      }
      guard responseText == recordedResponseText, reasoningText == recordedReasoningText else {
        return nil
      }

      return context.parts
    }
  }
#endif  // compiler(>=6.4.2) && (FoundationModelsFake || canImport(FoundationModels))
