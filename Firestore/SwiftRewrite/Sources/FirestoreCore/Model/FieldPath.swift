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
    if dotted == "__name__" {
      self.segments = ["__name__"]
    } else {
      self.segments = dotted.split(separator: ".", omittingEmptySubsequences: false).map(String.init)
    }
  }

  /// Parses Firestore server-format field paths including backtick-quoted segments and `\` escapes
  /// (matching `firebase-ios-sdk/Firestore/core/src/model/field_path.cc:123-200`).
  public static func parseServerFormat(_ path: String) throws -> FieldPath {
    guard !path.isEmpty else {
      throw PathError.invalidFieldPath("Invalid field path: empty")
    }
    var segments: [String] = []
    var current = ""
    var inBackticks = false
    var i = path.startIndex
    while i < path.endIndex {
      let ch = path[i]
      if ch == "\\" {
        let next = path.index(after: i)
        guard next < path.endIndex else {
          throw PathError.invalidFieldPath("Trailing escape in field path: \(path)")
        }
        current.append(path[next])
        i = path.index(after: next)
        continue
      }
      if ch == "." && !inBackticks {
        guard !current.isEmpty else {
          throw PathError.invalidFieldPath("Empty segment in field path: \(path)")
        }
        segments.append(current)
        current = ""
        i = path.index(after: i)
        continue
      }
      if ch == "`" {
        inBackticks.toggle()
        i = path.index(after: i)
        continue
      }
      current.append(ch)
      i = path.index(after: i)
    }
    if inBackticks || current.isEmpty {
      throw PathError.invalidFieldPath("Unterminated backtick or empty trailing segment: \(path)")
    }
    segments.append(current)
    return FieldPath(segments)
  }

  /// Formats this field path in Firestore server format with backtick escaping where required.
  public var serverFormatString: String {
    segments.map { seg in
      if Self.isValidSimpleIdentifier(seg) {
        return seg
      }
      var escaped = "`"
      for ch in seg {
        if ch == "\\" || ch == "`" {
          escaped.append("\\")
        }
        escaped.append(ch)
      }
      escaped.append("`")
      return escaped
    }.joined(separator: ".")
  }

  private static func isValidSimpleIdentifier(_ s: String) -> Bool {
    guard let first = s.utf8.first else { return false }
    let isStart = (first >= 0x41 && first <= 0x5A) || (first >= 0x61 && first <= 0x7A) || first == 0x5F
    guard isStart else { return false }
    for b in s.utf8 {
      let ok = (b >= 0x41 && b <= 0x5A) || (b >= 0x61 && b <= 0x7A) || (b >= 0x30 && b <= 0x39) || b == 0x5F
      if !ok { return false }
    }
    return true
  }

  public var isKeyFieldPath: Bool {
    segments.count == 1 && FirestoreCompare.utf8Equal(segments[0], "__name__")
  }

  public static func == (lhs: FieldPath, rhs: FieldPath) -> Bool {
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

  public static func < (lhs: FieldPath, rhs: FieldPath) -> Bool {
    let count = min(lhs.segments.count, rhs.segments.count)
    for i in 0..<count {
      let cmp = FirestoreCompare.utf8(lhs.segments[i], rhs.segments[i])
      if cmp != .same { return cmp == .ascending }
    }
    return lhs.segments.count < rhs.segments.count
  }
}
