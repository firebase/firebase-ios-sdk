// Cross-SDK provenance:
//   C++:     Firestore/core/src/model/resource_path.{h,cc}, timestamp_internal.{h,cc}, geo_point.{h,cc}
//   Android: firebase-firestore/.../model/ResourcePath.java, SnapshotVersion.java
//   Web:     packages/firestore/src/model/path.ts, snapshot_version.ts
// Swift divergence: `RawUTF8Key` wraps `String` with raw UTF-8 byte equality/ordering so NFD and
// NFC sibling map keys never collapse under Swift's canonical Unicode `String` equality.

import Foundation

/// Wrapper around `String` whose `Equatable`, `Hashable`, and `Comparable` conformances
/// operate strictly on raw UTF-8 bytes rather than Swift's canonical Unicode equivalence.
/// Prevents NFD (`"cafe\u{0301}"`) and NFC (`"caf\u{00E9}"`) keys from colliding in
/// `Dictionary` or `Set`.
public struct RawUTF8Key: Sendable, Equatable, Hashable, Comparable, ExpressibleByStringLiteral, CustomStringConvertible {
  public let rawValue: String

  public init(_ rawValue: String) {
    self.rawValue = rawValue
  }

  public init(stringLiteral value: String) {
    self.rawValue = value
  }

  public var description: String { rawValue }

  public static func == (lhs: RawUTF8Key, rhs: RawUTF8Key) -> Bool {
    FirestoreCompare.utf8Equal(lhs.rawValue, rhs.rawValue)
  }

  public func hash(into hasher: inout Hasher) {
    FirestoreCompare.hashUTF8(rawValue, into: &hasher)
  }

  public static func < (lhs: RawUTF8Key, rhs: RawUTF8Key) -> Bool {
    FirestoreCompare.utf8Less(lhs.rawValue, rhs.rawValue)
  }
}

public struct Timestamp: Sendable, Equatable, Hashable, Comparable {
  public let seconds: Int64
  public let nanoseconds: Int32

  public static let zero = Timestamp(seconds: 0, nanoseconds: 0)

  public init(seconds: Int64, nanoseconds: Int32) {
    self.seconds = seconds
    self.nanoseconds = nanoseconds
  }

  public static func < (lhs: Timestamp, rhs: Timestamp) -> Bool {
    if lhs.seconds != rhs.seconds { return lhs.seconds < rhs.seconds }
    return lhs.nanoseconds < rhs.nanoseconds
  }
}

public typealias SnapshotVersion = Timestamp

public struct GeoPoint: Sendable, Equatable, Hashable, Comparable {
  public let latitude: Double
  public let longitude: Double

  public init(latitude: Double, longitude: Double) {
    self.latitude = latitude
    self.longitude = longitude
  }

  public static func == (lhs: GeoPoint, rhs: GeoPoint) -> Bool {
    FirestoreCompare.doubleBitwiseEqual(lhs.latitude, rhs.latitude)
      && FirestoreCompare.doubleBitwiseEqual(lhs.longitude, rhs.longitude)
  }

  public func hash(into hasher: inout Hasher) {
    FirestoreCompare.hashDoubleBitwise(latitude, into: &hasher)
    FirestoreCompare.hashDoubleBitwise(longitude, into: &hasher)
  }

  public static func < (lhs: GeoPoint, rhs: GeoPoint) -> Bool {
    let lat = FirestoreCompare.double(lhs.latitude, rhs.latitude)
    if lat != .same { return lat == .ascending }
    return FirestoreCompare.double(lhs.longitude, rhs.longitude) == .ascending
  }
}

public struct VectorValue: Sendable, Equatable, Hashable {
  public let values: [Double]

  public init(_ values: [Double]) {
    self.values = values
  }

  public static func == (lhs: VectorValue, rhs: VectorValue) -> Bool {
    guard lhs.values.count == rhs.values.count else { return false }
    for i in 0..<lhs.values.count {
      if !FirestoreCompare.doubleBitwiseEqual(lhs.values[i], rhs.values[i]) {
        return false
      }
    }
    return true
  }

  public func hash(into hasher: inout Hasher) {
    hasher.combine(values.count)
    for v in values {
      FirestoreCompare.hashDoubleBitwise(v, into: &hasher)
    }
  }
}

public enum PathError: Error, Sendable, Equatable {
  case invalidResourcePath(String)
  case invalidFieldPath(String)
}

public struct ResourcePath: Sendable, Equatable, Hashable, Comparable {
  public let segments: [String]

  public init(_ segments: [String]) {
    self.segments = segments
  }

  public init(canonical: String) {
    if canonical.isEmpty {
      self.segments = []
    } else {
      self.segments = canonical.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
    }
  }

  /// Validating initializer matching `ResourcePath::FromString` (rejects `"//"` empty segments).
  public static func parse(_ path: String) throws -> ResourcePath {
    if path.contains("//") {
      throw PathError.invalidResourcePath("Invalid path (\(path)). Paths must not contain // in them.")
    }
    let trimmed = path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
    if trimmed.isEmpty {
      return ResourcePath([])
    }
    return ResourcePath(trimmed.split(separator: "/", omittingEmptySubsequences: false).map(String.init))
  }

  public var canonicalString: String {
    segments.joined(separator: "/")
  }

  public var parent: ResourcePath {
    guard !segments.isEmpty else { return self }
    return ResourcePath(Array(segments.dropLast()))
  }

  public var lastSegment: String? { segments.last }

  public static func == (lhs: ResourcePath, rhs: ResourcePath) -> Bool {
    guard lhs.segments.count == rhs.segments.count else { return false }
    for i in 0..<lhs.segments.count {
      if !FirestoreCompare.utf8Equal(lhs.segments[i], rhs.segments[i]) {
        return false
      }
    }
    return true
  }

  public func hash(into hasher: inout Hasher) {
    hasher.combine(segments.count)
    for seg in segments {
      FirestoreCompare.hashUTF8(seg, into: &hasher)
    }
  }

  /// Matches `BasePath::CompareTo`: every segment uses `pathSegment` (numeric `__id<int64>__`
  /// ordering before UTF-8 string segments).
  public static func compare(_ lhs: ResourcePath, _ rhs: ResourcePath) -> FirestoreCompare.Result {
    let count = min(lhs.segments.count, rhs.segments.count)
    for i in 0..<count {
      let cmp = FirestoreCompare.pathSegment(lhs.segments[i], rhs.segments[i])
      if cmp != .same { return cmp }
    }
    if lhs.segments.count < rhs.segments.count { return .ascending }
    if lhs.segments.count > rhs.segments.count { return .descending }
    return .same
  }

  public static func < (lhs: ResourcePath, rhs: ResourcePath) -> Bool {
    compare(lhs, rhs) == .ascending
  }
}
