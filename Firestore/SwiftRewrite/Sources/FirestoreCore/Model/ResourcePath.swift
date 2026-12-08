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

/// Wrapper around `String` whose `Equatable`, `Hashable`, and `Comparable` conformances
/// operate strictly on raw UTF-8 bytes rather than Swift's canonical Unicode equivalence.
/// Prevents NFD (`"cafe\u{0301}"`) and NFC (`"caf\u{00E9}"`) keys from colliding in
/// `Dictionary` or `Set`.
public struct RawUTF8Key: Sendable, Equatable, Hashable, Comparable, ExpressibleByStringLiteral,
  CustomStringConvertible {
  public let rawValue: String

  public init(_ rawValue: String) {
    self.rawValue = rawValue
  }

  public init(stringLiteral value: String) {
    rawValue = value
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
      segments = []
    } else {
      segments = canonical.unicodeScalars
        .split(separator: "/", omittingEmptySubsequences: true)
        .map { String($0) }
    }
  }

  /// Validating initializer matching `ResourcePath::FromString` (rejects `"//"` empty segments
  /// on Unicode scalar boundaries so combining marks after `'/'` cannot fuse with separators).
  public static func parse(_ path: String) throws -> ResourcePath {
    let slash: UnicodeScalar = "/"
    let scalars = path.unicodeScalars
    var prevWasSlash = false
    for scalar in scalars {
      if scalar == slash {
        if prevWasSlash {
          throw PathError.invalidResourcePath(
            "Invalid path (\(path)). Paths must not contain // in them."
          )
        }
        prevWasSlash = true
      } else {
        prevWasSlash = false
      }
    }
    var start = scalars.startIndex
    while start < scalars.endIndex && scalars[start] == slash {
      start = scalars.index(after: start)
    }
    var end = scalars.endIndex
    while end > start {
      let prev = scalars.index(before: end)
      if scalars[prev] == slash {
        end = prev
      } else {
        break
      }
    }
    if start == end {
      return ResourcePath([])
    }
    let parts = scalars[start ..< end]
      .split(separator: slash, omittingEmptySubsequences: false)
      .map { String($0) }
    return ResourcePath(parts)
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
    for i in 0 ..< lhs.segments.count {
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
    for i in 0 ..< count {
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
