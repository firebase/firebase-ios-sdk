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

// Cross-SDK provenance:
//   C++:     Firestore/core/src/local/local_serializer.{h,cc}
//   Android: firebase-firestore/.../local/LocalSerializer.java
//   Web:     packages/firestore/src/local/local_serializer.ts
// Swift divergence: TargetSpec, Filter, OrderBy, and Bound protobuf helpers for `LocalSerializer`.

import Foundation

extension LocalSerializer {
  // MARK: - TargetSpec Protobuf Helpers

  func writeTargetSpec(_ target: Target, to w: inout ProtobufWriter) throws {
    for segment in target.path.segments {
      w.writeString(fieldNumber: 1, value: segment, emitDefault: true)
    }
    if let cg = target.collectionGroup {
      w.writeString(fieldNumber: 2, value: cg, emitDefault: true)
    }
    for filter in target.filters {
      try w.writeMessage(fieldNumber: 3) { try writeFilter(filter, to: &$0) }
    }
    for ob in target.orderBy {
      w.writeMessage(fieldNumber: 4) { ow in
        ow.writeString(fieldNumber: 1, value: ob.field.serverFormatString)
        ow.writeEnum(fieldNumber: 2, rawValue: ob.direction == .descending ? 2 : 1)
      }
    }
    if let limit = target.limit {
      w.writeMessage(fieldNumber: 5) { lw in
        lw.writeInt64(fieldNumber: 1, value: Int64(limit), emitDefault: true)
      }
    }
    if let startAt = target.startAt {
      try w.writeMessage(fieldNumber: 6) { try writeBound(startAt, to: &$0) }
    }
    if let endAt = target.endAt {
      try w.writeMessage(fieldNumber: 7) { try writeBound(endAt, to: &$0) }
    }
  }

  func readTargetSpec(from r: inout ProtobufReader) throws -> Target {
    var segments: [String] = []
    var collectionGroup: String? = nil
    var filters: [Filter] = []
    var orderBy: [OrderBy] = []
    var limit: Int? = nil
    var startAt: Bound? = nil
    var endAt: Bound? = nil

    while let (fn, wt) = try r.nextTag() {
      switch fn {
      case 1:
        try r.expectWireType(wt, .lengthDelimited)
        try segments.append(r.readString())
      case 2:
        try r.expectWireType(wt, .lengthDelimited)
        collectionGroup = try r.readString()
      case 3:
        try r.expectWireType(wt, .lengthDelimited)
        var sub = try r.readSubmessage()
        try filters.append(readFilter(from: &sub))
      case 4:
        try r.expectWireType(wt, .lengthDelimited)
        var sub = try r.readSubmessage()
        try orderBy.append(readOrderBy(from: &sub))
      case 5:
        try r.expectWireType(wt, .lengthDelimited)
        var sub = try r.readSubmessage()
        limit = try readInt64Wrapper(from: &sub)
      case 6:
        try r.expectWireType(wt, .lengthDelimited)
        var sub = try r.readSubmessage()
        startAt = try readBound(from: &sub)
      case 7:
        try r.expectWireType(wt, .lengthDelimited)
        var sub = try r.readSubmessage()
        endAt = try readBound(from: &sub)
      default:
        try r.skip(wireType: wt)
      }
    }

    return Target(
      path: ResourcePath(segments),
      collectionGroup: collectionGroup,
      filters: filters,
      orderBy: orderBy,
      limit: limit,
      startAt: startAt,
      endAt: endAt
    )
  }

  private func readOrderBy(from r: inout ProtobufReader) throws -> OrderBy {
    var fieldStr = ""
    var dir: OrderBy.Direction = .ascending
    while let (fn, wt) = try r.nextTag() {
      switch fn {
      case 1:
        try r.expectWireType(wt, .lengthDelimited)
        fieldStr = try r.readString()
      case 2:
        try r.expectWireType(wt, .varint)
        let dirRaw = try r.readInt32()
        guard dirRaw == 1 || dirRaw == 2 else {
          throw SerializerError.invalidProto("Unknown OrderBy direction: \(dirRaw)")
        }
        dir = (dirRaw == 2) ? .descending : .ascending
      default:
        try r.skip(wireType: wt)
      }
    }
    return try OrderBy(field: FieldPath.parseServerFormat(fieldStr), direction: dir)
  }

  private func readInt64Wrapper(from r: inout ProtobufReader) throws -> Int {
    var value: Int64 = 0
    while let (fn, wt) = try r.nextTag() {
      if fn == 1 {
        try r.expectWireType(wt, .varint)
        value = try r.readInt64()
      } else {
        try r.skip(wireType: wt)
      }
    }
    guard let converted = Int(exactly: value) else {
      throw SerializerError.invalidProto("Int64 wrapper out of Int range: \(value)")
    }
    return converted
  }

  private func writeBound(_ bound: Bound, to w: inout ProtobufWriter) throws {
    for value in bound.position {
      try w.writeMessage(fieldNumber: 1) { try remoteSerializer.writeValue(value, to: &$0) }
    }
    w.writeBool(fieldNumber: 2, value: bound.inclusive)
  }

  private func readBound(from r: inout ProtobufReader) throws -> Bound {
    var position: [FirestoreValue] = []
    var inclusive = false
    while let (fn, wt) = try r.nextTag() {
      switch fn {
      case 1:
        try r.expectWireType(wt, .lengthDelimited)
        var sub = try r.readSubmessage()
        try position.append(remoteSerializer.readValue(from: &sub))
      case 2:
        try r.expectWireType(wt, .varint)
        inclusive = try r.readBool()
      default:
        try r.skip(wireType: wt)
      }
    }
    return Bound(position: position, inclusive: inclusive)
  }

  private func writeFilter(_ filter: Filter, to w: inout ProtobufWriter) throws {
    switch filter {
    case let .and(sub):
      try w.writeMessage(fieldNumber: 1) { cw in
        cw.writeEnum(fieldNumber: 1, rawValue: 1)
        for child in sub {
          try cw.writeMessage(fieldNumber: 2) { try writeFilter(child, to: &$0) }
        }
      }
    case let .or(sub):
      try w.writeMessage(fieldNumber: 1) { cw in
        cw.writeEnum(fieldNumber: 1, rawValue: 2)
        for child in sub {
          try cw.writeMessage(fieldNumber: 2) { try writeFilter(child, to: &$0) }
        }
      }
    case let .field(fp, op, value):
      try w.writeMessage(fieldNumber: 2) { fw in
        fw.writeString(fieldNumber: 1, value: fp.serverFormatString)
        fw.writeString(fieldNumber: 2, value: op.rawValue)
        try fw.writeMessage(fieldNumber: 3) { try remoteSerializer.writeValue(value, to: &$0) }
      }
    }
  }

  private func readFilter(from r: inout ProtobufReader) throws -> Filter {
    var result: Filter? = nil
    while let (fn, wt) = try r.nextTag() {
      switch fn {
      case 1:
        try r.expectWireType(wt, .lengthDelimited)
        var sub = try r.readSubmessage()
        result = try readCompositeFilter(from: &sub)
      case 2:
        try r.expectWireType(wt, .lengthDelimited)
        var sub = try r.readSubmessage()
        result = try readFieldFilter(from: &sub)
      default:
        try r.skip(wireType: wt)
      }
    }
    guard let result else {
      throw SerializerError.invalidProto("Empty Filter message")
    }
    return result
  }

  private func readCompositeFilter(from r: inout ProtobufReader) throws -> Filter {
    var opCode: Int32 = 1
    var children: [Filter] = []
    while let (fn, wt) = try r.nextTag() {
      switch fn {
      case 1:
        try r.expectWireType(wt, .varint)
        opCode = try r.readInt32()
      case 2:
        try r.expectWireType(wt, .lengthDelimited)
        var sub = try r.readSubmessage()
        try children.append(readFilter(from: &sub))
      default:
        try r.skip(wireType: wt)
      }
    }
    guard opCode == 1 || opCode == 2 else {
      throw SerializerError.invalidProto("Unknown CompositeFilter operator: \(opCode)")
    }
    return opCode == 2 ? .or(children) : .and(children)
  }

  private func readFieldFilter(from r: inout ProtobufReader) throws -> Filter {
    var fieldStr = ""
    var opStr = ""
    var value: FirestoreValue = .null
    while let (fn, wt) = try r.nextTag() {
      switch fn {
      case 1:
        try r.expectWireType(wt, .lengthDelimited)
        fieldStr = try r.readString()
      case 2:
        try r.expectWireType(wt, .lengthDelimited)
        opStr = try r.readString()
      case 3:
        try r.expectWireType(wt, .lengthDelimited)
        var sub = try r.readSubmessage()
        value = try remoteSerializer.readValue(from: &sub)
      default:
        try r.skip(wireType: wt)
      }
    }
    guard let op = FilterOperator(rawValue: opStr) else {
      throw SerializerError.invalidProto("Unknown FilterOperator: \(opStr)")
    }
    return try .field(FieldPath.parseServerFormat(fieldStr), op, value)
  }
}
