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
//   C++:     Firestore/core/src/core/target.{h,cc}, model/value_util.cc (`CanonicalId`)
//   Android: firebase-firestore/.../core/Target.java
//   Web:     packages/firestore/src/core/target.ts
// Swift divergence: `Target` hashes its canonical ID using raw UTF-8 bytes
// (`FirestoreCompare.hashUTF8`).

import Foundation

/// Immutable normalized query target mirroring
/// `firebase-ios-sdk/Firestore/core/src/core/target.cc`.
public struct Target: Sendable, Equatable, Hashable {
  public let path: ResourcePath
  public let collectionGroup: String?
  public let filters: [Filter]
  public let orderBy: [OrderBy]
  public let limit: Int?
  public let startAt: Bound?
  public let endAt: Bound?

  public init(path: ResourcePath,
              collectionGroup: String? = nil,
              filters: [Filter] = [],
              orderBy: [OrderBy] = [],
              limit: Int? = nil,
              startAt: Bound? = nil,
              endAt: Bound? = nil) {
    self.path = path
    self.collectionGroup = collectionGroup
    self.filters = filters
    self.orderBy = orderBy
    self.limit = limit
    self.startAt = startAt
    self.endAt = endAt
  }

  public var isDocumentQuery: Bool {
    collectionGroup == nil && DocumentKey.isDocumentKey(path) && filters.isEmpty
  }

  public var canonicalID: String {
    var out = path.canonicalString
    if let cg = collectionGroup {
      out += "|cg:\(cg)"
    }
    out += "|f:"
    for f in filters {
      out += f.canonicalID
    }
    out += "|ob:"
    for ob in orderBy {
      out += ob.canonicalID
    }
    if let limit {
      out += "|l:\(limit)"
    }
    if let startAt {
      out += startAt.inclusive ? "|lb:b:" : "|lb:a:"
      out += startAt.positionString
    }
    if let endAt {
      out += endAt.inclusive ? "|ub:a:" : "|ub:b:"
      out += endAt.positionString
    }
    return out
  }

  public static func == (lhs: Target, rhs: Target) -> Bool {
    let cgEqual: Bool
    switch (lhs.collectionGroup, rhs.collectionGroup) {
    case (nil, nil):
      cgEqual = true
    case let (a?, b?):
      cgEqual = FirestoreCompare.utf8Equal(a, b)
    default:
      cgEqual = false
    }
    return cgEqual
      && lhs.path == rhs.path
      && lhs.filters == rhs.filters
      && lhs.orderBy == rhs.orderBy
      && lhs.limit == rhs.limit
      && lhs.startAt == rhs.startAt
      && lhs.endAt == rhs.endAt
  }

  public func hash(into hasher: inout Hasher) {
    FirestoreCompare.hashUTF8(canonicalID, into: &hasher)
  }
}

extension FirestoreValue {
  private static let lowercaseHexDigits: [UInt8] = Array("0123456789abcdef".utf8)

  private static func hexEncode(_ data: Data) -> String {
    guard !data.isEmpty else { return "" }
    var out = [UInt8]()
    out.reserveCapacity(data.count * 2)
    for byte in data {
      out.append(lowercaseHexDigits[Int(byte >> 4)])
      out.append(lowercaseHexDigits[Int(byte & 0x0F)])
    }
    return String(decoding: out, as: UTF8.self)
  }

  private static func canonicalDouble(_ value: Double) -> String {
    if value.isNaN { return "NaN" }
    if value.isInfinite { return value < 0 ? "-Infinity" : "Infinity" }
    let normalized = value == 0.0 ? 0.0 : value
    return String(normalized)
  }

  /// Canonical description string matching C++ `CanonicalId(google_firestore_v1_Value)` in
  /// `value_util.cc`.
  public var canonicalDescription: String {
    switch self {
    case .null: return "null"
    case let .boolean(b): return b ? "true" : "false"
    case let .integer(i): return String(i)
    case let .double(d):
      return Self.canonicalDouble(d)
    case let .timestamp(ts):
      return "time(\(ts.seconds),\(ts.nanoseconds))"
    case let .serverTimestamp(ts, _):
      return "time(\(ts.seconds),\(ts.nanoseconds))"
    case let .string(s): return s
    case let .bytes(b):
      return Self.hexEncode(b)
    case let .reference(r):
      return r.key.canonicalString
    case let .geoPoint(g):
      return "geo(\(Self.canonicalDouble(g.latitude)),\(Self.canonicalDouble(g.longitude)))"
    case let .array(arr):
      return "[\(arr.map(\.canonicalDescription).joined(separator: ","))]"
    case let .vector(v):
      let vals = v.values.map { Self.canonicalDouble($0) }.joined(separator: ",")
      return "{__type__:__vector__,value:[\(vals)]}"
    case let .map(m):
      let inner = m.sorted { $0.key < $1.key }
        .map { "\($0.key.rawValue):\($0.value.canonicalDescription)" }
        .joined(separator: ",")
      return "{\(inner)}"
    }
  }
}
