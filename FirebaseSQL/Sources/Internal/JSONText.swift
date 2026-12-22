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

/// Reads the JSON text that an encoder wrote, without converting it to Foundation objects.
///
/// Numbers keep the digits that the encoder wrote, which `JSONSerialization` would round, and a
/// large body is scanned once instead of being parsed into objects. The text comes from a
/// `JSONEncoder`, so it is valid JSON; anything else gives `nil`.
enum JSONText {
  /// A JSON value, with each number as the encoder wrote it.
  indirect enum Value: Equatable, Sendable {
    case null
    case bool(Bool)
    /// A number, as the encoder wrote it, for example `0.30000000000000004`.
    case number(String)
    /// A string, without its quotes and escapes.
    case string(String)
    case array([Value])
    /// An object, with its members in the order of the text.
    case object([Member])
  }

  /// A member of a JSON object.
  struct Member: Equatable, Sendable {
    let name: String
    let value: Value
  }

  /// Returns the first byte of `data` that isn't JSON whitespace, or `nil` when there is none.
  static func firstByte(of data: Data) -> UInt8? {
    data.first { !isWhitespace($0) }
  }

  /// Returns the JSON value that `data` holds, or `nil` when `data` isn't one JSON value.
  static func value(of data: Data) -> Value? {
    data.withUnsafeBytes { bytes in
      var reader = Reader(bytes)
      guard let value = reader.readValue(), reader.isAtEnd() else { return nil }
      return value
    }
  }

  /// Returns the names of the members of the objects of the JSON array `data`, or `nil` when
  /// `data` isn't an array of objects. The values of the members are skipped, not read.
  static func memberNames(ofObjectsInArray data: Data) -> Set<String>? {
    data.withUnsafeBytes { bytes in
      var reader = Reader(bytes)
      guard let names = reader.readMemberNamesOfObjectsInArray(), reader.isAtEnd() else {
        return nil
      }
      return names
    }
  }

  /// Returns the JSON text of `value`, with the members of each object sorted by name, the last
  /// member winning among members with the same name, and slashes unescaped, like
  /// `JSONSerialization` with `.sortedKeys` and `.withoutEscapingSlashes`. Numbers keep their text.
  static func sortedText(of value: Value) -> String {
    var text = ""
    appendSortedText(of: value, to: &text)
    return text
  }

  // MARK: - Private

  private static func appendSortedText(of value: Value, to text: inout String) {
    switch value {
    case .null:
      text += "null"
    case let .bool(flag):
      text += flag ? "true" : "false"
    case let .number(digits):
      text += digits
    case let .string(string):
      appendQuoted(string, to: &text)
    case let .array(elements):
      text += "["
      for (index, element) in elements.enumerated() {
        if index > 0 { text += "," }
        appendSortedText(of: element, to: &text)
      }
      text += "]"
    case let .object(members):
      var lastByName: [String: Value] = [:]
      for member in members {
        lastByName[member.name] = member.value
      }
      text += "{"
      for (index, name) in lastByName.keys.sorted().enumerated() {
        if index > 0 { text += "," }
        appendQuoted(name, to: &text)
        text += ":"
        appendSortedText(of: lastByName[name]!, to: &text)
      }
      text += "}"
    }
  }

  private static func appendQuoted(_ string: String, to text: inout String) {
    text += "\""
    for scalar in string.unicodeScalars {
      switch scalar {
      case "\"": text += "\\\""
      case "\\": text += "\\\\"
      case "\n": text += "\\n"
      case "\r": text += "\\r"
      case "\t": text += "\\t"
      case "\u{08}": text += "\\b"
      case "\u{0C}": text += "\\f"
      case _ where scalar.value < 0x20:
        text += String(format: "\\u%04x", scalar.value)
      default:
        text.unicodeScalars.append(scalar)
      }
    }
    text += "\""
  }

  fileprivate static func isWhitespace(_ byte: UInt8) -> Bool {
    byte == 0x20 || byte == 0x09 || byte == 0x0A || byte == 0x0D
  }
}

/// Reads JSON text byte by byte.
private struct Reader {
  private static let quote = UInt8(ascii: "\"")
  private static let backslash = UInt8(ascii: "\\")
  private static let comma = UInt8(ascii: ",")
  private static let colon = UInt8(ascii: ":")
  private static let openBrace = UInt8(ascii: "{")
  private static let closeBrace = UInt8(ascii: "}")
  private static let openBracket = UInt8(ascii: "[")
  private static let closeBracket = UInt8(ascii: "]")

  private let bytes: UnsafeRawBufferPointer
  private var index = 0

  init(_ bytes: UnsafeRawBufferPointer) {
    self.bytes = bytes
  }

  /// Whether only whitespace is left.
  mutating func isAtEnd() -> Bool {
    peek() == nil
  }

  mutating func readValue() -> JSONText.Value? {
    switch peek() {
    case nil:
      return nil
    case Self.quote:
      return readString().map { .string($0) }
    case Self.openBrace:
      return readObject().map { .object($0) }
    case Self.openBracket:
      return readArray().map { .array($0) }
    default:
      guard let literal = readLiteral() else { return nil }
      switch literal {
      case "null": return .null
      case "true": return .bool(true)
      case "false": return .bool(false)
      default:
        let isNumber = literal.utf8.allSatisfy {
          (UInt8(ascii: "0") ... UInt8(ascii: "9")).contains($0) || $0 == UInt8(ascii: "-")
            || $0 == UInt8(ascii: "+") || $0 == UInt8(ascii: ".") || $0 == UInt8(ascii: "e")
            || $0 == UInt8(ascii: "E")
        }
        return isNumber ? .number(literal) : nil
      }
    }
  }

  mutating func readMemberNamesOfObjectsInArray() -> Set<String>? {
    guard consume(Self.openBracket) else { return nil }
    var names = Set<String>()
    if consume(Self.closeBracket) { return names }
    repeat {
      guard consume(Self.openBrace) else { return nil }
      if !consume(Self.closeBrace) {
        repeat {
          guard peek() == Self.quote, let name = readString(), consume(Self.colon), skipValue()
          else { return nil }
          names.insert(name)
        } while consume(Self.comma)
        guard consume(Self.closeBrace) else {
          return nil
        }
      }
    } while consume(Self.comma)
    return consume(Self.closeBracket) ? names : nil
  }

  // MARK: - Private

  private mutating func peek() -> UInt8? {
    while index < bytes.count, JSONText.isWhitespace(bytes[index]) {
      index += 1
    }
    return index < bytes.count ? bytes[index] : nil
  }

  private mutating func consume(_ byte: UInt8) -> Bool {
    guard peek() == byte else { return false }
    index += 1
    return true
  }

  private mutating func readObject() -> [JSONText.Member]? {
    guard consume(Self.openBrace) else { return nil }
    var members: [JSONText.Member] = []
    if consume(Self.closeBrace) { return members }
    repeat {
      guard peek() == Self.quote, let name = readString(), consume(Self.colon),
            let value = readValue() else { return nil }
      members.append(JSONText.Member(name: name, value: value))
    } while consume(Self.comma)
    return consume(Self.closeBrace) ? members : nil
  }

  private mutating func readArray() -> [JSONText.Value]? {
    guard consume(Self.openBracket) else { return nil }
    var elements: [JSONText.Value] = []
    if consume(Self.closeBracket) { return elements }
    repeat {
      guard let element = readValue() else { return nil }
      elements.append(element)
    } while consume(Self.comma)
    return consume(Self.closeBracket) ? elements : nil
  }

  /// Reads a string, and returns it without its quotes and escapes.
  private mutating func readString() -> String? {
    guard let range = skipString() else { return nil }
    let content = UnsafeRawBufferPointer(rebasing: bytes[(range.lowerBound + 1) ..<
        (range.upperBound - 1)])
    if !content.contains(Self.backslash) {
      return String(decoding: content, as: UTF8.self)
    }
    // A string with escapes is rare, so Foundation unescapes it.
    let quoted = Data(UnsafeRawBufferPointer(rebasing: bytes[range]))
    return (try? JSONSerialization.jsonObject(with: quoted, options: .fragmentsAllowed)) as? String
  }

  /// Skips a string, and returns its range, quotes included.
  private mutating func skipString() -> Range<Int>? {
    guard peek() == Self.quote else { return nil }
    let start = index
    index += 1
    while index < bytes.count {
      switch bytes[index] {
      case Self.backslash:
        index += 2
      case Self.quote:
        index += 1
        return start ..< index
      default:
        index += 1
      }
    }
    return nil
  }

  /// Reads `null`, `true`, `false`, or a number, up to the next delimiter.
  private mutating func readLiteral() -> String? {
    guard peek() != nil else { return nil }
    let start = index
    while index < bytes.count {
      switch bytes[index] {
      case 0x20, 0x09, 0x0A, 0x0D, Self.comma, Self.colon, Self.closeBrace, Self.closeBracket,
           Self.openBrace, Self.openBracket, Self.quote:
        return index > start ? text(start ..< index) : nil
      default:
        index += 1
      }
    }
    return index > start ? text(start ..< index) : nil
  }

  /// Skips a value without reading it.
  private mutating func skipValue() -> Bool {
    switch peek() {
    case nil:
      return false
    case Self.quote:
      return skipString() != nil
    case Self.openBrace, Self.openBracket:
      var depth = 0
      while index < bytes.count {
        switch bytes[index] {
        case Self.quote:
          guard skipString() != nil else { return false }
          continue
        case Self.openBrace, Self.openBracket:
          depth += 1
        case Self.closeBrace, Self.closeBracket:
          depth -= 1
          if depth == 0 {
            index += 1
            return true
          }
        default:
          break
        }
        index += 1
      }
      return false
    default:
      return readLiteral() != nil
    }
  }

  private func text(_ range: Range<Int>) -> String {
    String(decoding: UnsafeRawBufferPointer(rebasing: bytes[range]), as: UTF8.self)
  }
}
