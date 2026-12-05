import Foundation

// MARK: - BSON & Extended Value Types (Codable / API Surface Parity)

@objc(FIRBlob)
public final class Blob: NSObject, Codable, NSCopying, @unchecked Sendable {
  @objc public let subtype: UInt8
  @objc public let bytes: Data

  public init(bytes: Data) {
    self.bytes = bytes
    self.subtype = 0
    super.init()
  }

  public init(bsonBinary: Data) {
    self.bytes = bsonBinary
    self.subtype = 0
    super.init()
  }

  public init(bsonBinary: Data, subtype: UInt8) {
    self.bytes = bsonBinary
    self.subtype = subtype
    super.init()
  }

  @objc(blobWithBytes:)
  public class func _objcBlob(bytes: Data) -> Blob {
    Blob(bytes: bytes)
  }

  @objc(blobWithBSONBinary:)
  public class func _objcBlob(bsonBinary: Data) -> Blob {
    Blob(bsonBinary: bsonBinary)
  }

  @objc(blobWithBSONBinary:subtype:)
  public class func _objcBlob(bsonBinary: Data, subtype: UInt8) -> Blob {
    Blob(bsonBinary: bsonBinary, subtype: subtype)
  }

  private enum CodingKeys: String, CodingKey {
    case subtype
    case bytes
  }

  public convenience init(from decoder: any Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    let subtype = try container.decode(UInt8.self, forKey: .subtype)
    let bytes = try container.decode(Data.self, forKey: .bytes)
    if subtype != 0 {
      self.init(bsonBinary: bytes, subtype: subtype)
    } else {
      self.init(bytes: bytes)
    }
  }

  public func encode(to encoder: any Encoder) throws {
    var container = encoder.container(keyedBy: CodingKeys.self)
    try container.encode(subtype, forKey: .subtype)
    try container.encode(bytes, forKey: .bytes)
  }

  public func copy(with zone: NSZone? = nil) -> Any {
    Blob(bsonBinary: bytes, subtype: subtype)
  }

  @objc(compare:)
  public func compare(_ other: Blob) -> ComparisonResult {
    if subtype < other.subtype { return .orderedAscending }
    if subtype > other.subtype { return .orderedDescending }
    let minLen = min(bytes.count, other.bytes.count)
    for i in 0..<minLen {
      if bytes[i] < other.bytes[i] { return .orderedAscending }
      if bytes[i] > other.bytes[i] { return .orderedDescending }
    }
    if bytes.count < other.bytes.count { return .orderedAscending }
    if bytes.count > other.bytes.count { return .orderedDescending }
    return .orderedSame
  }

  public override func isEqual(_ object: Any?) -> Bool {
    guard let other = object as? Blob else { return false }
    return subtype == other.subtype && bytes == other.bytes
  }

  public override var hash: Int {
    var hasher = Hasher()
    hasher.combine(subtype)
    hasher.combine(bytes)
    return hasher.finalize()
  }
}

@objc(FIRMinKey)
public final class MinKey: NSObject, Codable, @unchecked Sendable {
  @objc public static let shared = MinKey()

  private override init() { super.init() }

  public convenience init(from decoder: any Decoder) throws {
    self.init()
  }

  public func encode(to encoder: any Encoder) throws {}

  public override func isEqual(_ object: Any?) -> Bool { object is MinKey }
  public override var hash: Int { 1 }
}

@objc(FIRMaxKey)
public final class MaxKey: NSObject, Codable, @unchecked Sendable {
  @objc public static let shared = MaxKey()

  private override init() { super.init() }

  public convenience init(from decoder: any Decoder) throws {
    self.init()
  }

  public func encode(to encoder: any Encoder) throws {}

  public override func isEqual(_ object: Any?) -> Bool { object is MaxKey }
  public override var hash: Int { 2 }
}

@objc(FIRRegexValue)
public final class RegexValue: NSObject, Codable, @unchecked Sendable {
  @objc public let pattern: String
  @objc public let options: String

  @objc public init(pattern: String, options: String = "") {
    self.pattern = pattern
    self.options = options
    super.init()
  }

  public override func isEqual(_ object: Any?) -> Bool {
    guard let other = object as? RegexValue else { return false }
    return pattern == other.pattern && options == other.options
  }

  public override var hash: Int {
    var hasher = Hasher()
    hasher.combine(pattern)
    hasher.combine(options)
    return hasher.finalize()
  }
}

@objc(FIRInt32Value)
public final class Int32Value: NSObject, Codable, @unchecked Sendable {
  @objc public let value: Int32

  @objc(initWithValue:)
  public init(_ value: Int32) {
    self.value = value
    super.init()
  }

  public override func isEqual(_ object: Any?) -> Bool {
    guard let other = object as? Int32Value else { return false }
    return value == other.value
  }

  public override var hash: Int { value.hashValue }
}

@objc(FIRDecimal128Value)
public final class Decimal128Value: NSObject, Codable, @unchecked Sendable {
  @objc public let value: String
  public var stringValue: String { value }

  @objc(initWithValue:)
  public init(_ value: String) {
    self.value = value
    super.init()
  }

  public override func isEqual(_ object: Any?) -> Bool {
    guard let other = object as? Decimal128Value else { return false }
    if value == other.value { return true }
    let aSpecial = Self.specialTag(value)
    let bSpecial = Self.specialTag(other.value)
    if aSpecial != nil || bSpecial != nil {
      return aSpecial == bSpecial
    }
    if let da = Decimal(string: value), let db = Decimal(string: other.value) {
      return da == db
    }
    return false
  }

  public override var hash: Int {
    if let tag = Self.specialTag(value) { return tag.hashValue }
    if let d = Decimal(string: value) {
      // Normalize -0 and 0 to the same hash.
      return d.isZero ? Decimal(0).hashValue : d.hashValue
    }
    return value.hashValue
  }

  private static func specialTag(_ s: String) -> String? {
    let lower = s.trimmingCharacters(in: .whitespaces).lowercased()
    if lower == "nan" || lower == "+nan" || lower == "-nan" { return "nan" }
    if lower == "inf" || lower == "+inf" || lower == "infinity" || lower == "+infinity" { return "+inf" }
    if lower == "-inf" || lower == "-infinity" { return "-inf" }
    return nil
  }
}

@objc(FIRBSONObjectId)
public final class BSONObjectId: NSObject, Codable, @unchecked Sendable {
  @objc public let value: String
  public var hexString: String { value }

  @objc(initWithValue:)
  public init(_ value: String) {
    self.value = value
    super.init()
  }

  public override func isEqual(_ object: Any?) -> Bool {
    guard let other = object as? BSONObjectId else { return false }
    return value == other.value
  }

  public override var hash: Int { value.hashValue }
}

@objc(FIRBSONTimestamp)
public final class BSONTimestamp: NSObject, Codable, @unchecked Sendable {
  @objc public let seconds: UInt32
  @objc public let increment: UInt32

  @objc public init(seconds: UInt32, increment: UInt32) {
    self.seconds = seconds
    self.increment = increment
    super.init()
  }

  public override func isEqual(_ object: Any?) -> Bool {
    guard let other = object as? BSONTimestamp else { return false }
    return seconds == other.seconds && increment == other.increment
  }

  public override var hash: Int {
    var hasher = Hasher()
    hasher.combine(seconds)
    hasher.combine(increment)
    return hasher.finalize()
  }
}
