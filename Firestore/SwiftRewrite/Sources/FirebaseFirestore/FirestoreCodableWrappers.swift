#if canImport(FirebaseCore)
internal import FirestoreCore
#else
public import FirestoreCore
#endif
import Foundation

// MARK: - Codable Errors

/// Errors thrown when decoding a Firestore document into a Swift `Decodable` type.
public enum FirestoreDecodingError: Error {
  case decodingIsNotSupported(String)
  case fieldNameConflict(String)
}

/// Errors thrown when encoding a Swift `Encodable` value for Firestore.
public enum FirestoreEncodingError: Error {
  case encodingIsNotSupported(String)
}

// MARK: - Property Wrappers (@DocumentID, @ServerTimestamp, @ExplicitNull)

/// A type that can be wrapped by `@DocumentID` (`String` or `DocumentReference`).
public protocol DocumentIDWrappable {
  static func wrap(_ documentReference: DocumentReference) throws -> Self
}

extension String: DocumentIDWrappable {
  public static func wrap(_ documentReference: DocumentReference) throws -> String {
    documentReference.documentID
  }
}

extension DocumentReference: DocumentIDWrappable {
  public static func wrap(_ documentReference: DocumentReference) throws -> Self {
    documentReference as! Self
  }
}

protocol DocumentIDMarker {
  static func decodeFromReference(_ reference: DocumentReference?) throws -> Self
}

protocol DocumentIDIgnoredOnEncode {}

/// Populates a `String?` or `DocumentReference?` property from the document's reference on decode,
/// and omits the field on encode (matching shipping `@DocumentID`).
@propertyWrapper
public struct DocumentID<Value: DocumentIDWrappable & Codable>: Codable, DocumentIDMarker, DocumentIDIgnoredOnEncode {
  public var wrappedValue: Value?

  public init(wrappedValue: Value?) {
    self.wrappedValue = wrappedValue
  }

  static func decodeFromReference(_ reference: DocumentReference?) throws -> DocumentID<Value> {
    guard let reference else {
      throw FirestoreDecodingError.decodingIsNotSupported(
        "Could not find DocumentReference. DocumentID values can only be decoded with Firestore.Decoder."
      )
    }
    return DocumentID(wrappedValue: try Value.wrap(reference))
  }

  public init(from decoder: any Decoder) throws {
    if let fsDecoder = decoder as? _FirestoreValueDecoder {
      guard let ref = fsDecoder.documentReference else {
        throw FirestoreDecodingError.decodingIsNotSupported(
          "Could not find DocumentReference. DocumentID values can only be decoded with Firestore.Decoder."
        )
      }
      self.wrappedValue = try Value.wrap(ref)
      return
    }
    throw FirestoreDecodingError.decodingIsNotSupported(
      "DocumentID values can only be decoded with Firestore.Decoder."
    )
  }

  public func encode(to encoder: any Encoder) throws {
    // Omitted when encoded by Firestore.Encoder (intercepted in keyed container).
    if encoder is _FirestoreValueEncoder {
      return
    }
    throw FirestoreEncodingError.encodingIsNotSupported(
      "DocumentID values can only be encoded with Firestore.Encoder."
    )
  }
}

extension DocumentID: Equatable where Value: Equatable {}
extension DocumentID: Hashable where Value: Hashable {}
extension DocumentID: Sendable where Value: Sendable {}

/// A type that can be wrapped by `@ServerTimestamp` (`Date` or `Timestamp`).
public protocol ServerTimestampWrappable {
  static func wrap(_ timestamp: Timestamp) throws -> Self
  static func unwrap(_ value: Self) throws -> Timestamp
}

extension Date: ServerTimestampWrappable {
  public static func wrap(_ timestamp: Timestamp) throws -> Date {
    timestamp.dateValue()
  }

  public static func unwrap(_ value: Date) throws -> Timestamp {
    Timestamp(date: value)
  }
}

extension Timestamp: ServerTimestampWrappable {
  public static func wrap(_ timestamp: Timestamp) throws -> Self {
    #if canImport(FirebaseCore)
    return timestamp as! Self
    #else
    return timestamp
    #endif
  }

  public static func unwrap(_ value: Timestamp) throws -> Timestamp {
    value
  }
}

/// Writes `FieldValue.serverTimestamp()` when `wrappedValue == nil`, or the timestamp value when non-nil.
@propertyWrapper
public struct ServerTimestamp<Value: ServerTimestampWrappable & Codable>: Codable {
  public var wrappedValue: Value?

  public init(wrappedValue: Value?) {
    self.wrappedValue = wrappedValue
  }

  public init(from decoder: any Decoder) throws {
    let container = try decoder.singleValueContainer()
    if container.decodeNil() {
      self.wrappedValue = nil
    } else {
      let ts = try container.decode(Timestamp.self)
      self.wrappedValue = try Value.wrap(ts)
    }
  }

  public func encode(to encoder: any Encoder) throws {
    var container = encoder.singleValueContainer()
    if let val = wrappedValue {
      try container.encode(try Value.unwrap(val))
    } else {
      try container.encode(FieldValue.serverTimestamp())
    }
  }
}

extension ServerTimestamp: Equatable where Value: Equatable {}
extension ServerTimestamp: Hashable where Value: Hashable {}
extension ServerTimestamp: Sendable where Value: Sendable {}

/// Encodes `nil` explicitly as Firestore `null` rather than omitting the key.
@propertyWrapper
public struct ExplicitNull<Value> {
  public var wrappedValue: Value?

  public init(wrappedValue: Value?) {
    self.wrappedValue = wrappedValue
  }
}

extension ExplicitNull: Equatable where Value: Equatable {}
extension ExplicitNull: Hashable where Value: Hashable {}
extension ExplicitNull: Sendable where Value: Sendable {}

extension ExplicitNull: Encodable where Value: Encodable {
  public func encode(to encoder: any Encoder) throws {
    var container = encoder.singleValueContainer()
    if let val = wrappedValue {
      try container.encode(val)
    } else {
      try container.encodeNil()
    }
  }
}

extension ExplicitNull: Decodable where Value: Decodable {
  public init(from decoder: any Decoder) throws {
    let container = try decoder.singleValueContainer()
    if container.decodeNil() {
      self.wrappedValue = nil
    } else {
      self.wrappedValue = try container.decode(Value.self)
    }
  }
}

// MARK: - Pass-through Codable Conformances for Native Firestore Types

#if canImport(FirebaseCore)
private protocol _CodableTimestamp: Codable {
  var seconds: Int64 { get }
  var nanoseconds: Int32 { get }
  init(seconds: Int64, nanoseconds: Int32)
}

private enum _TimestampCodingKeys: String, CodingKey {
  case seconds
  case nanoseconds
}

extension _CodableTimestamp {
  public init(from decoder: any Decoder) throws {
    if let fsDec = decoder as? _FirestoreValueDecoder {
      let ts = try fsDec.unboxTimestamp()
      self.init(seconds: ts.seconds, nanoseconds: ts.nanoseconds)
      return
    }
    let c = try decoder.container(keyedBy: _TimestampCodingKeys.self)
    self.init(
      seconds: try c.decode(Int64.self, forKey: .seconds),
      nanoseconds: try c.decode(Int32.self, forKey: .nanoseconds)
    )
  }

  public func encode(to encoder: any Encoder) throws {
    if let fsEnc = encoder as? _FirestoreValueEncoder {
      fsEnc.box(.timestamp(FirestoreCore.Timestamp(seconds: seconds, nanoseconds: nanoseconds)))
      return
    }
    var c = encoder.container(keyedBy: _TimestampCodingKeys.self)
    try c.encode(seconds, forKey: .seconds)
    try c.encode(nanoseconds, forKey: .nanoseconds)
  }
}

extension Timestamp: _CodableTimestamp {}
extension Timestamp: @retroactive Codable {}
#else
extension FirestoreCore.Timestamp: Codable {
  private enum CodingKeys: String, CodingKey { case seconds, nanoseconds }

  public init(from decoder: any Decoder) throws {
    if let fsDec = decoder as? _FirestoreValueDecoder {
      self = try fsDec.unboxTimestamp()
      return
    }
    let c = try decoder.container(keyedBy: CodingKeys.self)
    self.init(
      seconds: try c.decode(Int64.self, forKey: .seconds),
      nanoseconds: try c.decode(Int32.self, forKey: .nanoseconds)
    )
  }

  public func encode(to encoder: any Encoder) throws {
    if let fsEnc = encoder as? _FirestoreValueEncoder {
      fsEnc.box(.timestamp(self))
      return
    }
    var c = encoder.container(keyedBy: CodingKeys.self)
    try c.encode(seconds, forKey: .seconds)
    try c.encode(nanoseconds, forKey: .nanoseconds)
  }
}
#endif

private protocol _CodableGeoPoint: Codable {
  var latitude: Double { get }
  var longitude: Double { get }
  init(latitude: Double, longitude: Double)
}

private enum _GeoPointCodingKeys: String, CodingKey {
  case latitude
  case longitude
}

extension _CodableGeoPoint {
  public init(from decoder: any Decoder) throws {
    if let fsDec = decoder as? _FirestoreValueDecoder {
      let gp = try fsDec.unboxGeoPoint()
      self.init(latitude: gp.latitude, longitude: gp.longitude)
      return
    }
    let c = try decoder.container(keyedBy: _GeoPointCodingKeys.self)
    self.init(
      latitude: try c.decode(Double.self, forKey: .latitude),
      longitude: try c.decode(Double.self, forKey: .longitude)
    )
  }

  public func encode(to encoder: any Encoder) throws {
    if let fsEnc = encoder as? _FirestoreValueEncoder {
      fsEnc.box(.geoPoint(FirestoreCore.GeoPoint(latitude: latitude, longitude: longitude)))
      return
    }
    var c = encoder.container(keyedBy: _GeoPointCodingKeys.self)
    try c.encode(latitude, forKey: .latitude)
    try c.encode(longitude, forKey: .longitude)
  }
}

extension GeoPoint: _CodableGeoPoint {}

private protocol _CodableVectorValue: Codable {
  var array: [Double] { get }
  init(_ array: [Double])
}

extension _CodableVectorValue {
  public init(from decoder: any Decoder) throws {
    if let fsDec = decoder as? _FirestoreValueDecoder {
      let v = try fsDec.unboxVector()
      self.init(v.array)
      return
    }
    let c = try decoder.singleValueContainer()
    self.init(try c.decode([Double].self))
  }

  public func encode(to encoder: any Encoder) throws {
    if let fsEnc = encoder as? _FirestoreValueEncoder {
      fsEnc.box(.vector(FirestoreCore.VectorValue(array)))
      return
    }
    var c = encoder.singleValueContainer()
    try c.encode(array)
  }
}

extension VectorValue: _CodableVectorValue {}

private protocol _CodableDocumentReference: Codable {}

extension _CodableDocumentReference {
  public init(from decoder: any Decoder) throws {
    throw FirestoreDecodingError.decodingIsNotSupported(
      "DocumentReference values can only be decoded with Firestore.Decoder."
    )
  }

  public func encode(to encoder: any Encoder) throws {
    if let fsEnc = encoder as? _FirestoreValueEncoder, let docRef = self as? DocumentReference {
      fsEnc.boxDocumentReference(docRef)
      return
    }
    throw FirestoreEncodingError.encodingIsNotSupported(
      "DocumentReference values can only be encoded with Firestore.Encoder."
    )
  }
}

extension DocumentReference: _CodableDocumentReference {}

extension FieldValue: Encodable {
  public func encode(to encoder: any Encoder) throws {
    if let fsEnc = encoder as? _FirestoreValueEncoder {
      try fsEnc.boxFieldValue(self)
      return
    }
    throw FirestoreEncodingError.encodingIsNotSupported(
      "FieldValue values can only be encoded with Firestore.Encoder."
    )
  }
}

