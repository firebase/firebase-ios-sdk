// Cross-SDK provenance:
//   C++:     Firestore/core/src/core/target.{h,cc}, model/value_util.cc (`CanonicalId`)
//   Android: firebase-firestore/.../core/Target.java
//   Web:     packages/firestore/src/core/target.ts
// Swift divergence: `Target` hashes its canonical ID using raw UTF-8 bytes (`FirestoreCompare.hashUTF8`).

import Foundation

/// Immutable normalized query target mirroring `firebase-ios-sdk/Firestore/core/src/core/target.cc`.
public struct Target: Sendable, Equatable, Hashable {
  public let path: ResourcePath
  public let collectionGroup: String?
  public let filters: [Filter]
  public let orderBy: [OrderBy]
  public let limit: Int?
  public let startAt: Bound?
  public let endAt: Bound?

  public init(
    path: ResourcePath,
    collectionGroup: String? = nil,
    filters: [Filter] = [],
    orderBy: [OrderBy] = [],
    limit: Int? = nil,
    startAt: Bound? = nil,
    endAt: Bound? = nil
  ) {
    self.path = path
    self.collectionGroup = collectionGroup
    self.filters = filters
    self.orderBy = orderBy
    self.limit = limit
    self.startAt = startAt
    self.endAt = endAt
  }

  public var isDocumentQuery: Bool {
    collectionGroup == nil && path.segments.count % 2 == 0 && !path.segments.isEmpty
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

  public func hash(into hasher: inout Hasher) {
    FirestoreCompare.hashUTF8(canonicalID, into: &hasher)
  }
}

extension FirestoreValue {
  /// Canonical description string matching C++ `CanonicalId(google_firestore_v1_Value)` in `value_util.cc`.
  public var canonicalDescription: String {
    switch self {
    case .null: return "null"
    case .boolean(let b): return b ? "true" : "false"
    case .integer(let i): return String(i)
    case .double(let d):
      if d.isNaN { return "NaN" }
      return String(format: "%g", locale: Locale(identifier: "en_US_POSIX"), d)
    case .timestamp(let ts):
      return "time(\(ts.seconds),\(ts.nanoseconds))"
    case .serverTimestamp(let ts, _):
      return "time(\(ts.seconds),\(ts.nanoseconds))"
    case .string(let s): return s
    case .bytes(let b):
      return b.map { String(format: "%02x", $0) }.joined()
    case .reference(let r):
      return r.key.canonicalString
    case .geoPoint(let g):
      let lat = String(format: "%g", locale: Locale(identifier: "en_US_POSIX"), g.latitude)
      let lng = String(format: "%g", locale: Locale(identifier: "en_US_POSIX"), g.longitude)
      return "geo(\(lat),\(lng))"
    case .array(let arr):
      return "[\(arr.map(\.canonicalDescription).joined(separator: ","))]"
    case .vector(let v):
      let vals = v.values.map { String(format: "%g", locale: Locale(identifier: "en_US_POSIX"), $0) }.joined(separator: ",")
      return "{__type__:__vector__,value:[\(vals)]}"
    case .map(let m):
      let keys = m.keys.sorted()
      let inner = keys.map { "\($0.rawValue):\(m[$0]!.canonicalDescription)" }.joined(separator: ",")
      return "{\(inner)}"
    }
  }
}
