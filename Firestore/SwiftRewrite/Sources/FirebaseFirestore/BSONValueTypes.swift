import Foundation

// MARK: - BSON & Extended Value Types (Codable / API Surface Parity)

@objc(FIRBlob)
public final class Blob: NSObject, Codable, NSCopying, @unchecked Sendable {
  @objc public let subtype: UInt8
  @objc public let bytes: Data

  @objc(blobWithBytes:)
  public init(bytes: Data) {
    self.bytes = bytes
    self.subtype = 0
    super.init()
  }

  @objc(blobWithBSONBinary:)
  public init(bsonBinary: Data) {
    self.bytes = bsonBinary
    self.subtype = 0
    super.init()
  }

  @objc(blobWithBSONBinary:subtype:)
  public init(bsonBinary: Data, subtype: UInt8) {
    self.bytes = bsonBinary
    self.subtype = subtype
    super.init()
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

  @objc public init(_ value: Int32) {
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
  @objc public let stringValue: String

  @objc public init(_ stringValue: String) {
    self.stringValue = stringValue
    super.init()
  }

  public override func isEqual(_ object: Any?) -> Bool {
    guard let other = object as? Decimal128Value else { return false }
    return stringValue == other.stringValue
  }

  public override var hash: Int { stringValue.hashValue }
}

@objc(FIRBSONObjectId)
public final class BSONObjectId: NSObject, Codable, @unchecked Sendable {
  @objc public let hexString: String

  @objc public init(_ hexString: String) {
    self.hexString = hexString
    super.init()
  }

  public override func isEqual(_ object: Any?) -> Bool {
    guard let other = object as? BSONObjectId else { return false }
    return hexString == other.hexString
  }

  public override var hash: Int { hexString.hashValue }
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
