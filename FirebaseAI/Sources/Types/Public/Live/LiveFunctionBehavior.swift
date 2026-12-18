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

/// **[Public Preview]** The execution behavior for a ``FunctionDeclaration`` in a Live API session.
///
/// > Warning: Configuring function declaration behavior is a **Public Preview** feature, which
/// > means that it is not subject to any SLA or deprecation policy and could change in
/// > backwards-incompatible ways.
///
/// Pass a `LiveFunctionBehavior` to
/// ``FunctionDeclaration/init(name:description:parameters:optionalParameters:behavior:)`` to
/// control whether the model pauses generation while waiting for a function response or continues
/// interacting asynchronously.
///
/// > Important: This setting applies only to Live API sessions. Some Live API models only
/// > support ``nonBlocking`` function calls and close the session if ``blocking`` is explicitly
/// > specified; omit `behavior` (`nil`) to use the server's default behavior (blocking on most
/// > models). See the
/// > [Live API docs](https://firebase.google.com/docs/ai-logic/live-api#supported-models) for
/// > model-specific requirements.
@available(watchOS, unavailable)
public struct LiveFunctionBehavior: ProtoEnum, Hashable, Sendable {
  typealias Kind = FunctionDeclaration.Behavior

  /// Pauses model generation until the client returns a matching function response.
  public static let blocking = LiveFunctionBehavior(kind: .blocking)

  /// Allows the model to continue interacting while the client executes the function
  /// asynchronously.
  ///
  /// When returning the result, specify ``FunctionResponseScheduling`` via
  /// ``FunctionResponsePart/init(name:response:functionId:scheduling:)`` if supported by the
  /// model.
  public static let nonBlocking = LiveFunctionBehavior(kind: .nonBlocking)

  /// The raw protobuf enum string value.
  let rawValue: String
}
