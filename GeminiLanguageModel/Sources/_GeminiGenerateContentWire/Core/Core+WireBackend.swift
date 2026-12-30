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

extension Core {
  /// Identifies the Gemini backend API targeted when encoding or decoding wire types whose JSON
  /// representation differs between backends.
  public enum WireBackend: Sendable, Equatable, Hashable {
    /// The Gemini Developer API (`generativelanguage.googleapis.com`).
    case developerAPI

    /// The Gemini platform API (`aiplatform.googleapis.com`, formerly Gemini Enterprise Agent
    /// Platform and Vertex AI).
    case enterpriseAPI
  }
}

extension CodingUserInfoKey {
  /// Key in `JSONEncoder.userInfo` and `JSONDecoder.userInfo` storing the target
  /// ``Core/WireBackend`` for wire types whose JSON representation differs across backends.
  ///
  /// When omitted from `encoder.userInfo`, backend-dependent wire types default to
  /// ``Core/WireBackend/developerAPI``.
  @_spi(GeminiWireTypes) public static let geminiWireBackend = CodingUserInfoKey(
    rawValue: "com.google.gemini.wireBackend"
  )!
}
