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
import Testing

@testable import FirebaseAILogic

struct CodableProtoEnumTests {
  private struct SampleEnum: InternalEncodableProtoEnum, Hashable {
    enum Kind: String {
      case first = "FIRST"
      case second = "SECOND"
    }

    static let first = SampleEnum(kind: .first)
    static let second = SampleEnum(kind: .second)

    let rawValue: String
  }

  private struct ManualPayload: Encodable {
    let required: SampleEnum
    let optional: SampleEnum?
    let list: [SampleEnum]
    let optionalList: [SampleEnum]?

    enum CodingKeys: String, CodingKey {
      case required
      case optional
      case list
      case optionalList
    }

    func encode(to encoder: any Encoder) throws {
      var container = encoder.container(keyedBy: CodingKeys.self)
      try container.encode(required, forKey: .required)
      try container.encodeIfPresent(optional, forKey: .optional)
      try container.encode(list, forKey: .list)
      try container.encodeIfPresent(optionalList, forKey: .optionalList)
    }
  }

  private struct SynthesizedPayload: Encodable {
    let value: ProtoEnumWireValue?
  }

  private let encoder: JSONEncoder = {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
    return encoder
  }()

  @Test
  func protoEnumWireValue_encodesAsBareJSONString() throws {
    let wireValue = SampleEnum.first.wireValue

    let data = try encoder.encode(wireValue)

    let json = try #require(String(data: data, encoding: .utf8))
    #expect(json == "\"FIRST\"")
    #expect(wireValue == ProtoEnumWireValue(rawValue: "FIRST"))
    #expect(Set([wireValue, ProtoEnumWireValue(rawValue: "SECOND")]).count == 2)
  }

  @Test
  func protoEnumWireValue_encodesAsStringFieldInSynthesizedEncodable() throws {
    let present = SynthesizedPayload(value: SampleEnum.second.wireValue)
    let absent = SynthesizedPayload(value: nil)

    let presentData = try encoder.encode(present)
    let absentData = try encoder.encode(absent)

    #expect(String(data: presentData, encoding: .utf8) == #"{"value":"SECOND"}"#)
    #expect(String(data: absentData, encoding: .utf8) == "{}")
  }

  @Test
  func keyedEncodingContainerHelpers_encodePresentValues() throws {
    let payload = ManualPayload(
      required: .first,
      optional: .second,
      list: [.first, .second],
      optionalList: [.second]
    )

    let data = try encoder.encode(payload)

    let json = try #require(String(data: data, encoding: .utf8))
    let expectedJSON = #"{"list":["FIRST","SECOND"],"optional":"SECOND","# +
      #""optionalList":["SECOND"],"required":"FIRST"}"#
    #expect(json == expectedJSON)
  }

  @Test
  func keyedEncodingContainerHelpers_omitNilOptionalValues() throws {
    let payload = ManualPayload(required: .first, optional: nil, list: [], optionalList: nil)

    let data = try encoder.encode(payload)

    let json = try #require(String(data: data, encoding: .utf8))
    #expect(json == #"{"list":[],"required":"FIRST"}"#)
  }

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
  }

  private func conformsToEncodable<T>(_: T.Type) -> Bool {
    return T.self is any Encodable.Type
  }

  private func conformsToDecodable<T>(_: T.Type) -> Bool {
    return T.self is any Decodable.Type
  }
}
