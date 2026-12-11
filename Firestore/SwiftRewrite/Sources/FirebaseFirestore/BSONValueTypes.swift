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
internal import FirestoreCore
import Foundation

// MARK: - BSON & Extended Value Types (Codable / API Surface Parity)

/// Immutable binary data wrapper for Firestore extended value types.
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

  override public var hash: Int {
    var hasher = Hasher()
    hasher.combine(subtype)
    hasher.combine(bytes)
    return hasher.finalize()
  }

  override public var description: String {
    "<FIRBlob: subtype=\(subtype) length=\(bytes.count)>"
  }
}

/// Sentinel value representing the minimum key in extended BSON ordering.
@objc(FIRMinKey)
public final class MinKey: NSObject, Codable, NSCopying, @unchecked Sendable {
  /// The shared singleton `MinKey` instance.
  @objc public static let shared = MinKey()

  /// Creates a `MinKey` instance.
  override public init() {
    super.init()
  }

  private enum CodingKeys: String, CodingKey {
    case isFirestoreMinKey
  }

  /// Decodes a `MinKey` natively from `Firestore.Decoder` or from `{"isFirestoreMinKey": true}`.
  public convenience init(from decoder: any Decoder) throws {
    if let fsDec = decoder as? _FirestoreValueDecoder {
      _ = try fsDec.unboxMinKey()
      self.init()
      return
    }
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

  /// Encodes `MinKey` natively into `Firestore.Encoder` or as `{"isFirestoreMinKey": true}`.
  public func encode(to encoder: any Encoder) throws {
    if let fsEnc = encoder as? _FirestoreValueEncoder {
      fsEnc.boxMinKey(self)
      return
    }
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
@objc(FIRMaxKey)
public final class MaxKey: NSObject, Codable, NSCopying, @unchecked Sendable {
  /// The shared singleton `MaxKey` instance.
  @objc public static let shared = MaxKey()

  /// Creates a `MaxKey` instance.
  override public init() {
    super.init()
  }

  private enum CodingKeys: String, CodingKey {
    case isFirestoreMaxKey
  }

  /// Decodes a `MaxKey` natively from `Firestore.Decoder` or from `{"isFirestoreMaxKey": true}`.
  public convenience init(from decoder: any Decoder) throws {
    if let fsDec = decoder as? _FirestoreValueDecoder {
      _ = try fsDec.unboxMaxKey()
      self.init()
      return
    }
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

  /// Encodes `MaxKey` natively into `Firestore.Encoder` or as `{"isFirestoreMaxKey": true}`.
  public func encode(to encoder: any Encoder) throws {
    if let fsEnc = encoder as? _FirestoreValueEncoder {
      fsEnc.boxMaxKey(self)
      return
    }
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

  private enum CodingKeys: String, CodingKey {
    case pattern
    case options
  }

  public convenience init(from decoder: any Decoder) throws {
    if let fsDec = decoder as? _FirestoreValueDecoder {
      let decoded = try fsDec.unboxRegexValue()
      self.init(pattern: decoded.pattern, options: decoded.options)
      return
    }
    let container = try decoder.container(keyedBy: CodingKeys.self)
    let pattern = try container.decode(String.self, forKey: .pattern)
    let options = try container.decode(String.self, forKey: .options)
    self.init(pattern: pattern, options: options)
  }

  public func encode(to encoder: any Encoder) throws {
    if let fsEnc = encoder as? _FirestoreValueEncoder {
      fsEnc.boxRegexValue(self)
      return
    }
    var container = encoder.container(keyedBy: CodingKeys.self)
    try container.encode(pattern, forKey: .pattern)
    try container.encode(options, forKey: .options)
  }

  public func copy(with zone: NSZone? = nil) -> Any {
    self
  }

  override public func isEqual(_ object: Any?) -> Bool {
    guard let other = object as? RegexValue else { return false }
    return pattern == other.pattern && options == other.options
  }

  override public var hash: Int {
    var hasher = Hasher()
    hasher.combine(pattern)
    hasher.combine(options)
    return hasher.finalize()
  }

  override public var description: String {
    "<FIRRegexValue: /\(pattern)/\(options)>"
  }
}

/// Represents a 32-bit signed integer value.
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

  private enum CodingKeys: String, CodingKey {
    case value
  }

  public convenience init(from decoder: any Decoder) throws {
    if let fsDec = decoder as? _FirestoreValueDecoder {
      let decoded = try fsDec.unboxInt32Value()
      self.init(decoded.value)
      return
    }
    let container = try decoder.container(keyedBy: CodingKeys.self)
    let value = try container.decode(Int32.self, forKey: .value)
    self.init(value)
  }

  public func encode(to encoder: any Encoder) throws {
    if let fsEnc = encoder as? _FirestoreValueEncoder {
      fsEnc.boxInt32Value(self)
      return
    }
    var container = encoder.container(keyedBy: CodingKeys.self)
    try container.encode(value, forKey: .value)
  }

  public func copy(with zone: NSZone? = nil) -> Any {
    self
  }

  /// Returns whether `object` is an `Int32Value` with an equal `value`.
  override public func isEqual(_ object: Any?) -> Bool {
    guard let other = object as? Int32Value else { return false }
    return value == other.value
  }

  override public var hash: Int { value.hashValue }

  override public var description: String {
    "<FIRInt32Value: \(value)>"
  }
}

/// Represents an IEEE 754-2008 128-bit decimal floating-point value.
@objc(FIRDecimal128Value)
public final class Decimal128Value: NSObject, Codable, NSCopying, @unchecked Sendable {
  /// The lexical decimal string representation of this value.
  @objc public let value: String

  /// Creates a `Decimal128Value` from its lexical string representation.
  @objc(initWithValue:)
  public init(_ value: String) {
    self.value = value
    super.init()
  }

  private enum CodingKeys: String, CodingKey {
    case value
  }

  public convenience init(from decoder: any Decoder) throws {
    if let fsDec = decoder as? _FirestoreValueDecoder {
      let decoded = try fsDec.unboxDecimal128Value()
      self.init(decoded.value)
      return
    }
    let container = try decoder.container(keyedBy: CodingKeys.self)
    let value = try container.decode(String.self, forKey: .value)
    self.init(value)
  }

  public func encode(to encoder: any Encoder) throws {
    if let fsEnc = encoder as? _FirestoreValueEncoder {
      fsEnc.boxDecimal128Value(self)
      return
    }
    var container = encoder.container(keyedBy: CodingKeys.self)
    try container.encode(value, forKey: .value)
  }

  public func copy(with zone: NSZone? = nil) -> Any {
    self
  }

  /// Returns whether `object` is a `Decimal128Value` numerically equal under Firestore's
  /// 128-bit `Quadruple` comparison rules (`-0 == +0`, `NaN == NaN`).
  override public func isEqual(_ object: Any?) -> Bool {
    guard let other = object as? Decimal128Value else { return false }
    if value == other.value { return true }
    guard let lhs = Quadruple.parse(value),
          let rhs = Quadruple.parse(other.value)
    else {
      return false
    }
    return Quadruple.compare(lhs, rhs) == .same
  }

  /// Hash value consistent with `isEqual(_:)`.
  override public var hash: Int {
    if let parsed = Quadruple.parse(value) {
      return parsed.hashValue
    }
    return value.hashValue
  }

  override public var description: String {
    "<FIRDecimal128Value: (\(value))>"
  }
}

/// Represents a 12-byte BSON ObjectId value.
@objc(FIRBSONObjectId)
public final class BSONObjectId: NSObject, Codable, NSCopying, @unchecked Sendable {
  /// The 24-character hexadecimal ObjectId string.
  @objc public let value: String

  /// Creates a `BSONObjectId` from its hexadecimal string representation.
  @objc(initWithValue:)
  public init(_ value: String) {
    self.value = value
    super.init()
  }

  private enum CodingKeys: String, CodingKey {
    case value
  }

  public convenience init(from decoder: any Decoder) throws {
    if let fsDec = decoder as? _FirestoreValueDecoder {
      let decoded = try fsDec.unboxBSONObjectId()
      self.init(decoded.value)
      return
    }
    let container = try decoder.container(keyedBy: CodingKeys.self)
    let value = try container.decode(String.self, forKey: .value)
    self.init(value)
  }

  public func encode(to encoder: any Encoder) throws {
    if let fsEnc = encoder as? _FirestoreValueEncoder {
      fsEnc.boxBSONObjectId(self)
      return
    }
    var container = encoder.container(keyedBy: CodingKeys.self)
    try container.encode(value, forKey: .value)
  }

  public func copy(with zone: NSZone? = nil) -> Any {
    self
  }

  override public func isEqual(_ object: Any?) -> Bool {
    guard let other = object as? BSONObjectId else { return false }
    return value == other.value
  }

  override public var hash: Int { value.hashValue }

  override public var description: String {
    "<FIRBSONObjectId: \(value)>"
  }
}

/// Represents a BSON timestamp with seconds and ordinal increment.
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

  private enum CodingKeys: String, CodingKey {
    case seconds
    case increment
  }

  public convenience init(from decoder: any Decoder) throws {
    if let fsDec = decoder as? _FirestoreValueDecoder {
      let decoded = try fsDec.unboxBSONTimestamp()
      self.init(seconds: decoded.seconds, increment: decoded.increment)
      return
    }
    let container = try decoder.container(keyedBy: CodingKeys.self)
    let seconds = try container.decode(UInt32.self, forKey: .seconds)
    let increment = try container.decode(UInt32.self, forKey: .increment)
    self.init(seconds: seconds, increment: increment)
  }

  public func encode(to encoder: any Encoder) throws {
    if let fsEnc = encoder as? _FirestoreValueEncoder {
      fsEnc.boxBSONTimestamp(self)
      return
    }
    var container = encoder.container(keyedBy: CodingKeys.self)
    try container.encode(seconds, forKey: .seconds)
    try container.encode(increment, forKey: .increment)
  }

  public func copy(with zone: NSZone? = nil) -> Any {
    self
  }

  override public func isEqual(_ object: Any?) -> Bool {
    guard let other = object as? BSONTimestamp else { return false }
    return seconds == other.seconds && increment == other.increment
  }

  override public var hash: Int {
    var hasher = Hasher()
    hasher.combine(seconds)
    hasher.combine(increment)
    return hasher.finalize()
  }

  override public var description: String {
    "<FIRBSONTimestamp: seconds=\(seconds) increment=\(increment)>"
  }
}
