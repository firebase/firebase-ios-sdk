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

extension GenerateContent.CountTokensRequest {
  /// Creates a `CountTokensRequest` structured for the given backend from a
  /// `GenerateContent.Request`.
  ///
  /// - ``Core/WireBackend/developerAPI`` wraps the request under `generateContentRequest` (with
  ///   `model` populated on the nested request).
  /// - ``Core/WireBackend/enterpriseAPI`` places `contents`, `systemInstruction`, `tools`, and
  ///   `generationConfig` at the top level of the request.
  ///
  /// - Parameters:
  ///   - request: The generation request whose tokens should be counted.
  ///   - backend: The target backend API.
  public init(request: GenerateContent.Request, for backend: Core.WireBackend) {
    self.init()
    switch backend {
    case .developerAPI:
      self.generateContentRequest = request
    case .enterpriseAPI:
      self.contents = request.contents
      self.systemInstruction = request.systemInstruction
      self.tools = request.tools
      self.generationConfig = request.generationConfig
    }
  }
}
