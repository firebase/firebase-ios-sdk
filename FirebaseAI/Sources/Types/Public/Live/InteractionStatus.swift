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

/// **[Public Preview]** The overall state of the current interaction reported by the server in a
/// Live API session.
///
/// > Warning: `InteractionStatus` is a **Public Preview** feature, which means that it is not
/// > subject to any SLA or deprecation policy and could change in backwards-incompatible ways.
///
/// Surfaced via ``LiveServerContent/interactionStatus``. During multi-step asynchronous turns (such
/// as extended thinking or ``LiveFunctionBehavior/nonBlocking`` tool execution), a message may set
/// ``LiveServerContent/isTurnComplete`` to `true` alongside ``inProgress`` before a later message
/// reports ``idle``.
@available(watchOS, unavailable)
@nonexhaustive public enum InteractionStatus: Sendable, Equatable, Hashable {
  /// The interaction status is unspecified, internal-only, or unrecognized by this SDK version.
  case unspecified

  /// The interaction is still in progress and additional asynchronous server updates may follow.
  case inProgress

  /// The server has finished the current interaction and is waiting for further client input.
  case idle
}
