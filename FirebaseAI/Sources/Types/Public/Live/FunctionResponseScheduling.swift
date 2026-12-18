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

/// **[Public Preview]** Controls when the model incorporates the result of a non-blocking function
/// call in a Live API session.
///
/// > Warning: Scheduling function responses is a **Public Preview** feature, which means that it is
/// > not subject to any SLA or deprecation policy and could change in backwards-incompatible ways.
///
/// Pass a `FunctionResponseScheduling` to
/// ``FunctionResponsePart/init(name:response:functionId:scheduling:)`` when responding to a
/// function declared with ``LiveFunctionBehavior/nonBlocking``. When omitted (`nil`), the server
/// defaults to ``whenIdle``.
///
/// > Important: This setting applies only to ``LiveFunctionBehavior/nonBlocking`` function calls
/// > in Live API sessions. Some Live API models do not support explicit response scheduling and
/// > close the session if a non-`nil` value is provided; omit `scheduling` (`nil`) to use the
/// > server default. See the
/// > [Live API docs](https://firebase.google.com/docs/ai-logic/live-api#supported-models) for
/// > model-specific requirements.
@available(watchOS, unavailable)
public struct FunctionResponseScheduling: InternalEncodableProtoEnum, Hashable, Sendable {
  typealias Kind = FunctionResponse.Scheduling

  /// Adds the result to the conversation context without interrupting or prompting immediate
  /// output.
  public static let silent = FunctionResponseScheduling(kind: .silent)

  /// Adds the result to the conversation context and prompts output once the model finishes its
  /// current utterance.
  public static let whenIdle = FunctionResponseScheduling(kind: .whenIdle)

  /// Adds the result to the conversation context, interrupts ongoing output, and prompts an
  /// immediate response.
  public static let interrupt = FunctionResponseScheduling(kind: .interrupt)

  /// The raw protobuf enum string value.
  let rawValue: String
}
