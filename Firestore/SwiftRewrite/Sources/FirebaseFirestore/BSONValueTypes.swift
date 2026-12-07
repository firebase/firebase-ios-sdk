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

import Darwin
import Foundation

// MARK: - BSON & Extended Value Types (Codable / API Surface Parity)

/// Immutable binary data wrapper for Firestore extended value types.
// SAFETY: Holds only immutable normalized `Data` storage; `NSObject` prevents synthesized `Sendable`.
@objc(FIRBlob)
public final class Blob: NSObject, Codable, NSCopying, @unchecked Sendable {
  /// An 8-bit unsigned integer denoting the BSON subtype of the data (`0` for standard blobs).
  @objc public let subtype: UInt8

  /// The binary payload normalized to zero-based contiguous storage.
  @objc public let bytes: Data

  /// Creates a standard `Blob` (subtype `0`) with a zero-based copy of `bytes`.
  public init(bytes: Data) {
    self.bytes = Data(bytes)
    subtype = 0
    super.init()
  }

  /// Creates a BSON binary `Blob` (subtype `0`) with a zero-based copy of `bsonBinary`.
  public init(bsonBinary: Data) {
    bytes = Data(bsonBinary)
    subtype = 0
    super.init()
  }

  /// Creates a BSON binary `Blob` with the specified subtype and a zero-based copy of `bsonBinary`.
  public init(bsonBinary: Data, subtype: UInt8) {
    bytes = Data(bsonBinary)
    self.subtype = subtype
    super.init()
  }

  /// Objective-C factory creating a `Blob` from raw bytes.
  @available(swift, obsoleted: 1.0)
  @objc(blobWithBytes:)
  public class func _objcBlob(bytes: Data) -> Blob {
    Blob(bytes: bytes)
  }

  /// Objective-C factory creating a `Blob` from BSON binary data with subtype `0`.
  @available(swift, obsoleted: 1.0)
  @objc(blobWithBSONBinary:)
  public class func _objcBlob(bsonBinary: Data) -> Blob {
    Blob(bsonBinary: bsonBinary)
  }

  /// Objective-C factory creating a `Blob` from BSON binary data with an explicit subtype.
  @available(swift, obsoleted: 1.0)
  @objc(blobWithBSONBinary:subtype:)
  public class func _objcBlob(bsonBinary: Data, subtype: UInt8) -> Blob {
    Blob(bsonBinary: bsonBinary, subtype: subtype)
  }

  private enum CodingKeys: String, CodingKey {
    case subtype
    case bytes
  }

  /// Decodes a `Blob` natively from `Firestore.Decoder` or from a keyed `{subtype, bytes}` payload.
  public convenience init(from decoder: any Decoder) throws {
    if let fsDec = decoder as? _FirestoreValueDecoder {
      let decoded = try fsDec.unboxBlob()
      self.init(bsonBinary: decoded.bytes, subtype: decoded.subtype)
      return
    }
    let container = try decoder.container(keyedBy: CodingKeys.self)
    let subtype = try container.decode(UInt8.self, forKey: .subtype)
    let bytes = try container.decode(Data.self, forKey: .bytes)
    if subtype != 0 {
      self.init(bsonBinary: bytes, subtype: subtype)
    } else {
      self.init(bytes: bytes)
    }
  }

  /// Encodes this `Blob` natively into `Firestore.Encoder` or as a keyed `{subtype, bytes}`
  /// payload.
  public func encode(to encoder: any Encoder) throws {
    if let fsEnc = encoder as? _FirestoreValueEncoder {
      fsEnc.boxBlob(self)
      return
    }
    var container = encoder.container(keyedBy: CodingKeys.self)
    try container.encode(subtype, forKey: .subtype)
    try container.encode(bytes, forKey: .bytes)
  }

  /// Returns an immutable copy of this `Blob`.
  public func copy(with zone: NSZone? = nil) -> Any {
    self
  }

  /// Compares this `Blob` lexicographically against `other`, ordering by `subtype` then raw bytes.
  @objc(compare:)
  public func compare(_ other: Blob) -> ComparisonResult {
    if subtype < other.subtype { return .orderedAscending }
    if subtype > other.subtype { return .orderedDescending }
    let minLen = min(bytes.count, other.bytes.count)
    if minLen > 0 {
      let cmp = bytes.withUnsafeBytes { lhsBuf in
        other.bytes.withUnsafeBytes { rhsBuf -> Int32 in
          guard let lBase = lhsBuf.baseAddress, let rBase = rhsBuf.baseAddress else { return 0 }
          return memcmp(lBase, rBase, minLen)
        }
      }
      if cmp < 0 { return .orderedAscending }
      if cmp > 0 { return .orderedDescending }
    }
    if bytes.count < other.bytes.count { return .orderedAscending }
    if bytes.count > other.bytes.count { return .orderedDescending }
    return .orderedSame
  }

  /// Returns whether `object` is a `Blob` with identical `subtype` and `bytes`.
  override public func isEqual(_ object: Any?) -> Bool {
    guard let other = object as? Blob else { return false }
    return subtype == other.subtype && bytes == other.bytes
  }

  /// Hash value combining `subtype` and `bytes`.
  override public var hash: Int {
    var hasher = Hasher()
    hasher.combine(subtype)
    hasher.combine(bytes)
    return hasher.finalize()
  }

  /// Debug description of this `Blob`.
  override public var description: String {
    "<FIRBlob: subtype=\(subtype) length=\(bytes.count)>"
  }
}

/// Sentinel value representing the minimum key in extended BSON ordering.
// SAFETY: Stateless immutable `NSObject` value type.
@objc(FIRMinKey)
public final class MinKey: NSObject, Codable, NSCopying, @unchecked Sendable {
  /// The shared singleton `MinKey` instance.
  @objc public static let shared = MinKey()

  override private init() {
    super.init()
  }

  private enum CodingKeys: String, CodingKey {
    case isFirestoreMinKey
  }

  /// Decodes a `MinKey` from a keyed container requiring `{"isFirestoreMinKey": true}`.
  public convenience init(from decoder: any Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    let isMinKey = try container.decode(Bool.self, forKey: .isFirestoreMinKey)
    guard isMinKey else {
      throw DecodingError.dataCorruptedError(
        forKey: .isFirestoreMinKey,
        in: container,
        debugDescription: "Expected isFirestoreMinKey to be true."
      )
    }
    self.init()
  }

  /// Encodes `MinKey` as `{"isFirestoreMinKey": true}`.
  public func encode(to encoder: any Encoder) throws {
    var container = encoder.container(keyedBy: CodingKeys.self)
    try container.encode(true, forKey: .isFirestoreMinKey)
  }

  /// Returns `self` since `MinKey` is an immutable singleton.
  public func copy(with zone: NSZone? = nil) -> Any {
    self
  }

  /// Returns whether `object` is a `MinKey`.
  override public func isEqual(_ object: Any?) -> Bool {
    object is MinKey
  }

  /// Stable hash value for `MinKey`.
  override public var hash: Int { 1 }

  /// Debug description of `MinKey`.
  override public var description: String { "<FIRMinKey>" }
}

/// Sentinel value representing the maximum key in extended BSON ordering.
// SAFETY: Stateless immutable `NSObject` value type.
@objc(FIRMaxKey)
public final class MaxKey: NSObject, Codable, NSCopying, @unchecked Sendable {
  /// The shared singleton `MaxKey` instance.
  @objc public static let shared = MaxKey()

  override private init() {
    super.init()
  }

  private enum CodingKeys: String, CodingKey {
    case isFirestoreMaxKey
  }

  /// Decodes a `MaxKey` from a keyed container requiring `{"isFirestoreMaxKey": true}`.
  public convenience init(from decoder: any Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    let isMaxKey = try container.decode(Bool.self, forKey: .isFirestoreMaxKey)
    guard isMaxKey else {
      throw DecodingError.dataCorruptedError(
        forKey: .isFirestoreMaxKey,
        in: container,
        debugDescription: "Expected isFirestoreMaxKey to be true."
      )
    }
    self.init()
  }

  /// Encodes `MaxKey` as `{"isFirestoreMaxKey": true}`.
  public func encode(to encoder: any Encoder) throws {
    var container = encoder.container(keyedBy: CodingKeys.self)
    try container.encode(true, forKey: .isFirestoreMaxKey)
  }

  /// Returns `self` since `MaxKey` is an immutable singleton.
  public func copy(with zone: NSZone? = nil) -> Any {
    self
  }

  /// Returns whether `object` is a `MaxKey`.
  override public func isEqual(_ object: Any?) -> Bool {
    object is MaxKey
  }

  /// Stable hash value for `MaxKey`.
  override public var hash: Int { 2 }

  /// Debug description of `MaxKey`.
  override public var description: String { "<FIRMaxKey>" }
}

/// Represents a regular expression value with pattern and option flags.
// SAFETY: Immutable `pattern` and `options` string constants.
@objc(FIRRegexValue)
public final class RegexValue: NSObject, Codable, NSCopying, @unchecked Sendable {
  /// The regular expression pattern string.
  @objc public let pattern: String

  /// The regular expression option characters (for example `"i"` or `"m"`).
  @objc public let options: String

  /// Creates a `RegexValue` with the given `pattern` and optional `options`.
  @objc public init(pattern: String, options: String = "") {
    self.pattern = pattern
    self.options = options
    super.init()
  }

  /// Returns `self` since `RegexValue` is immutable.
  public func copy(with zone: NSZone? = nil) -> Any {
    self
  }

  /// Returns whether `object` is a `RegexValue` with equal `pattern` and `options`.
  override public func isEqual(_ object: Any?) -> Bool {
    guard let other = object as? RegexValue else { return false }
    return pattern == other.pattern && options == other.options
  }

  /// Hash value combining `pattern` and `options`.
  override public var hash: Int {
    var hasher = Hasher()
    hasher.combine(pattern)
    hasher.combine(options)
    return hasher.finalize()
  }

  /// Debug description of this `RegexValue`.
  override public var description: String {
    "<FIRRegexValue: /\(pattern)/\(options)>"
  }
}

/// Represents a 32-bit signed integer value.
// SAFETY: Immutable `value` constant.
@objc(FIRInt32Value)
public final class Int32Value: NSObject, Codable, NSCopying, @unchecked Sendable {
  /// The wrapped 32-bit signed integer value.
  @objc public let value: Int32

  /// Creates an `Int32Value` wrapping `value`.
  @objc(initWithValue:)
  public init(_ value: Int32) {
    self.value = value
    super.init()
  }

  /// Returns `self` since `Int32Value` is immutable.
  public func copy(with zone: NSZone? = nil) -> Any {
    self
  }

  /// Returns whether `object` is an `Int32Value` with an equal `value`.
  override public func isEqual(_ object: Any?) -> Bool {
    guard let other = object as? Int32Value else { return false }
    return value == other.value
  }

  /// Hash value of `value`.
  override public var hash: Int { value.hashValue }

  /// Debug description of this `Int32Value`.
  override public var description: String {
    "<FIRInt32Value: \(value)>"
  }
}

/// Represents an IEEE 754-2008 128-bit decimal floating-point value.
// SAFETY: Immutable decimal string representation stored as a `let` constant.
@objc(FIRDecimal128Value)
public final class Decimal128Value: NSObject, Codable, NSCopying, @unchecked Sendable {
  /// The lexical decimal string representation of this value.
  @objc public let value: String

  /// Alias for `value` returning the lexical decimal string representation.
  public var stringValue: String { value }

  /// Creates a `Decimal128Value` from its lexical string representation.
  @objc(initWithValue:)
  public init(_ value: String) {
    self.value = value
    super.init()
  }

  /// Returns `self` since `Decimal128Value` is immutable.
  public func copy(with zone: NSZone? = nil) -> Any {
    self
  }

  /// Returns whether `object` is a `Decimal128Value` numerically equal under IEEE 754-2008
  /// Decimal128 rules.
  override public func isEqual(_ object: Any?) -> Bool {
    guard let other = object as? Decimal128Value else { return false }
    if value == other.value { return true }
    guard let lhs = ParsedDecimal128.parse(value), let rhs = ParsedDecimal128.parse(other.value)
    else {
      return false
    }
    return lhs == rhs
  }

  /// Hash value consistent with IEEE 754-2008 Decimal128 numerical equality.
  override public var hash: Int {
    if let parsed = ParsedDecimal128.parse(value) {
      return parsed.hashValue
    }
    return value.hashValue
  }

  /// Debug description of this `Decimal128Value`.
  override public var description: String {
    "<FIRDecimal128Value: (\(value))>"
  }
}

/// Strict IEEE 754-2008 Decimal128 lexical normalizer used for value equality and hashing.
private enum ParsedDecimal128: Hashable {
  case nan
  case infinity(negative: Bool)
  case zero
  /// Canonical non-zero finite value `(-1)^isNegative * (0.<digits>) * 10^scale`.
  case finite(isNegative: Bool, digits: [UInt8], scale: Int)

  private static let maxSignificandDigits = 34
  private static let minAdjustedExponent = -6176
  private static let maxAdjustedExponent = 6144

  static func parse(_ raw: String) -> ParsedDecimal128? {
    let bytes = Array(raw.utf8)
    guard !bytes.isEmpty else { return nil }
    var idx = 0
    var isNegative = false
    if bytes[idx] == 0x2D { // '-'
      isNegative = true
      idx += 1
    } else if bytes[idx] == 0x2B { // '+'
      idx += 1
    }
    guard idx < bytes.count else { return nil }

    if let special = parseSpecial(bytes[idx...], isNegative: isNegative) {
      return special
    }

    var digits: [UInt8] = []
    var decimalOffset = 0
    var seenDot = false
    var seenDigit = false

    while idx < bytes.count {
      let b = bytes[idx]
      if b >= 0x30 && b <= 0x39 {
        seenDigit = true
        let digit = b - 0x30
        if digits.isEmpty && digit == 0 {
          if seenDot { decimalOffset -= 1 }
        } else {
          digits.append(digit)
          if !seenDot { decimalOffset += 1 }
        }
        idx += 1
      } else if b == 0x2E && !seenDot { // '.'
        seenDot = true
        idx += 1
      } else if b == 0x65 || b == 0x45 { // 'e' or 'E'
        idx += 1
        break
      } else {
        return nil
      }
    }
    guard seenDigit else { return nil }

    var exp = 0
    if idx < bytes.count {
      guard let parsedExp = parseExponent(bytes[idx...]) else { return nil }
      exp = parsedExp
    } else if let last = bytes.last, last == 0x65 || last == 0x45 {
      return nil
    }

    while digits.last == 0 {
      digits.removeLast()
    }
    if digits.isEmpty {
      return .zero
    }
    guard digits.count <= maxSignificandDigits else { return nil }
    let (scale, overflow) = decimalOffset.addingReportingOverflow(exp)
    guard !overflow else { return nil }
    let adjustedExponent = scale - 1
    guard adjustedExponent >= minAdjustedExponent && adjustedExponent <= maxAdjustedExponent else {
      return nil
    }
    return .finite(isNegative: isNegative, digits: digits, scale: scale)
  }

  private static func parseSpecial(_ tail: ArraySlice<UInt8>,
                                   isNegative: Bool) -> ParsedDecimal128? {
    let lower = String(decoding: tail, as: UTF8.self).lowercased()
    if lower == "nan" {
      return .nan
    }
    if lower == "inf" || lower == "infinity" {
      return .infinity(negative: isNegative)
    }
    return nil
  }

  private static func parseExponent(_ tail: ArraySlice<UInt8>) -> Int? {
    var i = tail.startIndex
    guard i < tail.endIndex else { return nil }
    var neg = false
    if tail[i] == 0x2D {
      neg = true
      i = tail.index(after: i)
    } else if tail[i] == 0x2B {
      i = tail.index(after: i)
    }
    guard i < tail.endIndex else { return nil }
    var acc = 0
    let cap = 1_000_000_000
    while i < tail.endIndex {
      let b = tail[i]
      guard b >= 0x30 && b <= 0x39 else { return nil }
      let d = Int(b - 0x30)
      if acc <= cap {
        acc = acc * 10 + d
      }
      i = tail.index(after: i)
    }
    return neg ? -acc : acc
  }
}

/// Represents a 12-byte BSON ObjectId value.
// SAFETY: Immutable hex string storage.
@objc(FIRBSONObjectId)
public final class BSONObjectId: NSObject, Codable, NSCopying, @unchecked Sendable {
  /// The 24-character hexadecimal ObjectId string.
  @objc public let value: String

  /// Alias for `value` returning the hexadecimal ObjectId string.
  public var hexString: String { value }

  /// Creates a `BSONObjectId` from its hexadecimal string representation.
  @objc(initWithValue:)
  public init(_ value: String) {
    self.value = value
    super.init()
  }

  /// Returns `self` since `BSONObjectId` is immutable.
  public func copy(with zone: NSZone? = nil) -> Any {
    self
  }

  /// Returns whether `object` is a `BSONObjectId` with an equal `value`.
  override public func isEqual(_ object: Any?) -> Bool {
    guard let other = object as? BSONObjectId else { return false }
    return value == other.value
  }

  /// Hash value of `value`.
  override public var hash: Int { value.hashValue }

  /// Debug description of this `BSONObjectId`.
  override public var description: String {
    "<FIRBSONObjectId: \(value)>"
  }
}

/// Represents a BSON timestamp with seconds and ordinal increment.
// SAFETY: Immutable `let` integer fields.
@objc(FIRBSONTimestamp)
public final class BSONTimestamp: NSObject, Codable, NSCopying, @unchecked Sendable {
  /// Seconds since the Unix epoch.
  @objc public let seconds: UInt32

  /// Ordinal increment for operations within the same second.
  @objc public let increment: UInt32

  /// Creates a `BSONTimestamp` with the given `seconds` and `increment`.
  @objc public init(seconds: UInt32, increment: UInt32) {
    self.seconds = seconds
    self.increment = increment
    super.init()
  }

  /// Returns `self` since `BSONTimestamp` is immutable.
  public func copy(with zone: NSZone? = nil) -> Any {
    self
  }

  /// Returns whether `object` is a `BSONTimestamp` with equal `seconds` and `increment`.
  override public func isEqual(_ object: Any?) -> Bool {
    guard let other = object as? BSONTimestamp else { return false }
    return seconds == other.seconds && increment == other.increment
  }

  /// Hash value combining `seconds` and `increment`.
  override public var hash: Int {
    var hasher = Hasher()
    hasher.combine(seconds)
    hasher.combine(increment)
    return hasher.finalize()
  }

  /// Debug description of this `BSONTimestamp`.
  override public var description: String {
    "<FIRBSONTimestamp: seconds=\(seconds) increment=\(increment)>"
  }
}
