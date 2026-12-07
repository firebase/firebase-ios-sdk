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
//   C++:     Firestore/core/src/model/field_path.{h,cc}
//   Android: firebase-firestore/.../model/FieldPath.java
//   Web:     packages/firestore/src/model/path.ts
// Swift divergence: value-type `struct FieldPath` using raw UTF-8 byte equality and ordering via
// `FirestoreCompare`.

import Foundation

public struct FieldPath: Sendable, Equatable, Hashable, Comparable {
  public static let keyFieldPath = FieldPath(["__name__"])

  public let segments: [String]

  public init(_ segments: [String]) {
    self.segments = segments
  }

  public init(dotted: String) {
    if FirestoreCompare.utf8Equal(dotted, "__name__") {
      segments = ["__name__"]
    } else {
      segments = dotted.unicodeScalars
        .split(separator: ".", omittingEmptySubsequences: false)
        .map { String($0) }
    }
  }

  /// Validating parser for user-provided dot-separated field paths matching
  /// `FieldPath::FromDotSeparatedStringView` (`field_path.cc:97-117`).
  public static func parseDotted(_ path: String) throws -> FieldPath {
    guard !path.isEmpty else {
      throw PathError.invalidFieldPath("Invalid field path: empty")
    }
    let forbidden: Set<UnicodeScalar> = ["~", "*", "/", "[", "]"]
    for scalar in path.unicodeScalars where forbidden.contains(scalar) {
      throw PathError.invalidFieldPath(
        "Invalid field path (\(path)). Paths must not contain '~', '*', '/', '[', or ']'."
      )
    }
    let parts = path.unicodeScalars
      .split(separator: ".", omittingEmptySubsequences: false)
      .map { String($0) }
    if parts.contains(where: \.isEmpty) {
      throw PathError.invalidFieldPath(
        "Invalid field path (\(path)). Paths must not contain empty segments."
      )
    }
    return FieldPath(parts)
  }

  /// Parses Firestore server-format field paths including backtick-quoted segments and `\` escapes
  /// on Unicode scalar boundaries (matching `field_path.cc:123-200`).
  public static func parseServerFormat(_ path: String) throws -> FieldPath {
    let scalars = path.unicodeScalars
    guard !scalars.isEmpty else {
      throw PathError.invalidFieldPath("Invalid field path: empty")
    }
    let backslash: UnicodeScalar = "\\"
    let dot: UnicodeScalar = "."
    let backtick: UnicodeScalar = "`"
    var segments: [String] = []
    var current = String.UnicodeScalarView()
    var inBackticks = false
    var i = scalars.startIndex
    while i < scalars.endIndex {
      let sc = scalars[i]
      if sc == backslash {
        let next = scalars.index(after: i)
        guard next < scalars.endIndex else {
          throw PathError.invalidFieldPath("Trailing escape in field path: \(path)")
        }
        current.append(scalars[next])
        i = scalars.index(after: next)
        continue
      }
      if sc == dot && !inBackticks {
        guard !current.isEmpty else {
          throw PathError.invalidFieldPath("Empty segment in field path: \(path)")
        }
        segments.append(String(current))
        current = String.UnicodeScalarView()
        i = scalars.index(after: i)
        continue
      }
      if sc == backtick {
        inBackticks.toggle()
        i = scalars.index(after: i)
        continue
      }
      current.append(sc)
      i = scalars.index(after: i)
    }
    if inBackticks || current.isEmpty {
      throw PathError.invalidFieldPath("Unterminated backtick or empty trailing segment: \(path)")
    }
    segments.append(String(current))
    return FieldPath(segments)
  }

  /// Formats this field path in Firestore server format with backtick escaping on Unicode scalar
  /// boundaries where required.
  public var serverFormatString: String {
    let backslash: UnicodeScalar = "\\"
    let backtick: UnicodeScalar = "`"
    return segments.map { seg in
      if Self.isValidSimpleIdentifier(seg) {
        return seg
      }
      var escaped = String.UnicodeScalarView()
      escaped.append(backtick)
      for sc in seg.unicodeScalars {
        if sc == backslash || sc == backtick {
          escaped.append(backslash)
        }
        escaped.append(sc)
      }
      escaped.append(backtick)
      return String(escaped)
    }.joined(separator: ".")
  }

  private static func isValidSimpleIdentifier(_ s: String) -> Bool {
    guard let first = s.utf8.first else { return false }
    let isStart = (first >= 0x41 && first <= 0x5A) || (first >= 0x61 && first <= 0x7A) || first ==
      0x5F
    guard isStart else { return false }
    for b in s.utf8 {
      let ok = (b >= 0x41 && b <= 0x5A) || (b >= 0x61 && b <= 0x7A) || (b >= 0x30 && b <= 0x39) ||
        b == 0x5F
      if !ok { return false }
    }
    return true
  }

  public var isKeyFieldPath: Bool {
    segments.count == 1 && FirestoreCompare.utf8Equal(segments[0], "__name__")
  }

  public static func == (lhs: FieldPath, rhs: FieldPath) -> Bool {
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

  public static func < (lhs: FieldPath, rhs: FieldPath) -> Bool {
    let count = min(lhs.segments.count, rhs.segments.count)
    for i in 0 ..< count {
      let cmp = FirestoreCompare.utf8(lhs.segments[i], rhs.segments[i])
      if cmp != .same { return cmp == .ascending }
    }
    return lhs.segments.count < rhs.segments.count
  }
}
