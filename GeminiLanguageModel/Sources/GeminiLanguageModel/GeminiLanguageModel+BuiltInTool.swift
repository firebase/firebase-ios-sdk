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

#if compiler(>=6.4) && (FoundationModelsFake || canImport(FoundationModels))
  @_spi(GeminiWireTypes) import _GeminiGenerateContentWire

  /// Internal 27.0-available storage backing ``GeminiLanguageModel/BuiltInTool``.
  ///
  /// Kept internal and separate from `BuiltInTool` so `GeminiLanguageModel` stays available on OS
  /// 27.0 while keeping all public built-in tool APIs gated at OS 27.2+ (where
  /// `Transcript.DataEntry` is available to deliver mandatory Search Suggestions). Always empty on
  /// OS 27.0 and 27.1.
  @available(iOS 27.0, macOS 27.0, watchOS 27.0, visionOS 27.0, *)
  @available(tvOS, unavailable)
  enum GeminiBuiltInToolStorage: Sendable, Hashable {
    /// Grounding with Google Search.
    case googleSearch

    /// Whether this tool executes on Gemini servers rather than the client.
    var isServerSide: Bool {
      switch self {
      case .googleSearch:
        true
      }
    }

    /// The wire-format `Shared.Tool` containing only this built-in tool.
    var wireTool: Shared.Tool {
      switch self {
      case .googleSearch:
        Shared.Tool { $0.googleSearch = Shared.GoogleSearch() }
      }
    }

    /// Returns `tools` deduplicated while preserving first-seen order.
    ///
    /// - Parameter tools: The built-in tools to deduplicate.
    /// - Returns: The deduplicated built-in tools in first-seen order.
    static func canonicalized(
      _ tools: [GeminiBuiltInToolStorage]
    ) -> [GeminiBuiltInToolStorage] {
      var seen: Set<GeminiBuiltInToolStorage> = []
      return tools.filter { seen.insert($0).inserted }
    }
  }

  #if compiler(>=6.4.2)
    @available(iOS 27.2, macOS 27.2, watchOS 27.2, visionOS 27.2, *)
    @available(tvOS, unavailable)
    extension GeminiLanguageModel {
      /// **[Public Preview]** A Gemini server-side or built-in tool executed alongside model
      /// generation.
      ///
      /// > Warning: This API is a public preview and may be subject to change.
      public struct BuiltInTool: Sendable, Hashable {
        /// The underlying storage value.
        let storage: GeminiBuiltInToolStorage

        /// Enables Grounding with Google Search.
        ///
        /// When Google Search grounds a response, display any returned
        /// ``GeminiLanguageModel/Grounding/searchSuggestions`` verbatim and follow the link and
        /// retention rules documented on ``GeminiLanguageModel/Grounding`` and its nested types to
        /// comply with Google Search Terms of Service.
        ///
        /// - Note: On the Gemini Developer API, structured output (`generating:` or
        ///   `GenerationSchema`) with Google Search currently returns no grounding metadata, so
        ///   `response.gemini.grounding` is `nil`.
        /// - Note: Setting `GenerationOptions.ToolCallingMode.disallowed` disables only client-side
        ///   `Tool` declarations; Google Search stays enabled unless removed from
        ///   ``GeminiLanguageModel/builtInTools``.
        /// - Note: When Google Search runs, this model adds Gemini data entries to the session's
        ///   transcript. When a `DynamicProfile` switches to a model that doesn't support those
        ///   entries, remove `.data` entries in a `historyTransform` (or initialize the target
        ///   session with a pre-filtered `Transcript` if the runtime validates transcript data
        ///   entry types before running `historyTransform`).
        public static let googleSearch = BuiltInTool(storage: .googleSearch)
      }

      /// The Gemini built-in tools configured for requests made with this model.
      public var builtInTools: [BuiltInTool] {
        builtInToolsStorage.map(BuiltInTool.init(storage:))
      }

      /// Returns a copy of this model configured with `tools`, replacing any previously configured
      /// built-in tools.
      ///
      /// Each call to `FirebaseAI.geminiLanguageModel(name:builtInTools:)` returns a model with a
      /// new executor configuration, so the session creates a new executor for it. To reuse the
      /// session's cached ``Executor`` when toggling tools inside `DynamicProfile.body`, create a
      /// base model once and derive toggled variants with this method.
      ///
      /// Setting `GenerationOptions.ToolCallingMode.disallowed` disables only client-side `Tool`
      /// functions; configured built-in tools remain enabled until replaced via this method. When
      /// enabling ``BuiltInTool/googleSearch``, follow the Terms of Service requirements documented
      /// on ``Grounding``.
      ///
      /// - Parameter tools: The built-in tools to enable. Duplicate entries are removed while
      ///   preserving first-seen order.
      /// - Returns: A copy of this model using `tools`.
      public func builtInTools(_ tools: [BuiltInTool]) -> GeminiLanguageModel {
        var copy = self
        copy.builtInToolsStorage = GeminiBuiltInToolStorage.canonicalized(
          tools.map(\.storage)
        )
        return copy
      }
    }
  #endif  // compiler(>=6.4.2)
#endif  // compiler(>=6.4) && (FoundationModelsFake || canImport(FoundationModels))
