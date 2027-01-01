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

import Testing

@testable import FirebaseAILogic

struct LiveEnumTests {
  @available(watchOS, unavailable)
  @Test
  func liveEnums_doNotConformToCodableAndHaveDistinctCases() {
    let behaviors: Set<LiveFunctionBehavior> = [.blocking, .nonBlocking]
    let schedulings: Set<FunctionResponseScheduling> = [.silent, .whenIdle, .interrupt]
    let statuses: Set<InteractionStatus> = [.unspecified, .inProgress, .idle]

    #expect(behaviors.count == 2)
    #expect(LiveFunctionBehavior.blocking != .nonBlocking)
    #expect(schedulings.count == 3)
    #expect(statuses.count == 3)
    #expect(!conformsToEncodable(LiveFunctionBehavior.self))
    #expect(!conformsToDecodable(LiveFunctionBehavior.self))
    #expect(!conformsToEncodable(FunctionResponseScheduling.self))
    #expect(!conformsToDecodable(FunctionResponseScheduling.self))
    #expect(!conformsToEncodable(InteractionStatus.self))
    #expect(!conformsToDecodable(InteractionStatus.self))
    #expect(!conformsToEncodable(LiveAudioTranscription.self))
    #expect(!conformsToDecodable(LiveAudioTranscription.self))
  }

  @Test
  func `transcription and translation public types do not conform to Codable`() {
    let modes: Set<TranscriptionMode> = [.verbatim, .smart]

    #expect(modes.count == 2)
    #expect(TranscriptionMode.verbatim != .smart)
    #expect(!conformsToEncodable(TranscriptionMode.self))
    #expect(!conformsToDecodable(TranscriptionMode.self))
    #expect(!conformsToEncodable(AudioTranscriptionConfig.self))
    #expect(!conformsToDecodable(AudioTranscriptionConfig.self))
    #expect(!conformsToEncodable(TranslationConfig.self))
    #expect(!conformsToDecodable(TranslationConfig.self))
  }

  private func conformsToEncodable<T>(_: T.Type) -> Bool {
    return T.self is any Encodable.Type
  }

  private func conformsToDecodable<T>(_: T.Type) -> Bool {
    return T.self is any Decodable.Type
  }
}
