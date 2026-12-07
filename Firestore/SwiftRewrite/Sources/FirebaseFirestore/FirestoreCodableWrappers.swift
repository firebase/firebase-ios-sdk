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

#if canImport(FirebaseCore)
  internal import FirestoreCore
#else
  public import FirestoreCore
#endif
import Foundation
import os

private let codableLogger = Logger(
  subsystem: "com.google.firebase.firestore",
  category: "Firestore"
)

// MARK: - Codable Errors

/// Errors thrown when decoding a Firestore document into a Swift `Decodable` type.
public enum FirestoreDecodingError: Error {
  /// Decoding the requested type is not supported with the given decoder or context.
  case decodingIsNotSupported(String)
  /// A `@DocumentID` property conflicted with an existing field name.
  case fieldNameConflict(String)
}

/// Errors thrown when encoding a Swift `Encodable` value for Firestore.
public enum FirestoreEncodingError: Error {
  /// Encoding the requested type is not supported with the given encoder.
  case encodingIsNotSupported(String)
}

// MARK: - Property Wrappers (@DocumentID, @ServerTimestamp, @ExplicitNull)

/// A type that can be wrapped by `@DocumentID` (`String` or `DocumentReference`).
public protocol DocumentIDWrappable {
  /// Creates an instance of `Self` from the document's `DocumentReference`.
  static func wrap(_ documentReference: DocumentReference) throws -> Self
}

extension String: DocumentIDWrappable {
  /// Returns the document ID string of `documentReference`.
  public static func wrap(_ documentReference: DocumentReference) throws -> String {
    documentReference.documentID
  }
}

extension DocumentReference: DocumentIDWrappable {
  /// Returns `documentReference` wrapped as `Self`.
  public static func wrap(_ documentReference: DocumentReference) throws -> Self {
    guard let wrapped = documentReference as? Self else {
      throw FirestoreDecodingError.decodingIsNotSupported(
        "DocumentReference could not be wrapped as \(Self.self)."
      )
    }
    return wrapped
  }
}

protocol DocumentIDMarker {}

protocol DocumentIDIgnoredOnEncode {}

/// Populates a `String?` or `DocumentReference?` property from the document's reference on decode,
/// and omits the field on encode (matching shipping `@DocumentID`).
@propertyWrapper
public struct DocumentID<Value: DocumentIDWrappable & Codable>: Codable, DocumentIDMarker,
  DocumentIDIgnoredOnEncode {
  /// The wrapped document identifier or reference.
  public var wrappedValue: Value?

  /// Creates a `@DocumentID` property wrapper, logging warning `I-FST000002` when initialized with
  /// a non-nil value that will be ignored on encode.
  public init(wrappedValue: Value?) {
    if let wrappedValue {
      let description = String(describing: wrappedValue)
      codableLogger.warning(
        "[FirebaseFirestore][I-FST000002] Attempting to initialize or set a @DocumentID property with a non-nil value: \"\(description, privacy: .public)\". The document ID is managed by Firestore and any initialized or set value will be ignored. The ID is automatically set when reading from Firestore."
      )
    }
    self.wrappedValue = wrappedValue
  }

  /// Decodes `@DocumentID` from `Firestore.Decoder` using the associated `DocumentReference`.
  public init(from decoder: any Decoder) throws {
    if let fsDecoder = decoder as? _FirestoreValueDecoder {
      guard let ref = fsDecoder.documentReference else {
        throw FirestoreDecodingError.decodingIsNotSupported(
          "Could not find DocumentReference. DocumentID values can only be decoded with Firestore.Decoder."
        )
      }
      wrappedValue = try Value.wrap(ref)
      return
    }
    throw FirestoreDecodingError.decodingIsNotSupported(
      "DocumentID values can only be decoded with Firestore.Decoder."
    )
  }

  /// Omits the field when encoding with `Firestore.Encoder`, and throws for other encoders.
  public func encode(to encoder: any Encoder) throws {
    if let fsEnc = encoder as? _FirestoreValueEncoder {
      if fsEnc.isDirectArrayElement || fsEnc.fieldPathSegments.isEmpty {
        throw FirestoreEncodingError.encodingIsNotSupported(
          "DocumentID values cannot be encoded as top-level values or array elements."
        )
      }
      fsEnc.boxOmitted()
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

/// A type that can be wrapped by `@ServerTimestamp` (`Date`, `Timestamp`, or a custom type).
public protocol ServerTimestampWrappable {
  /// Creates an instance of `Self` from a Firestore `Timestamp`.
  static func wrap(_ timestamp: Timestamp) throws -> Self
  /// Converts an instance of `Self` back into a Firestore `Timestamp`.
  static func unwrap(_ value: Self) throws -> Timestamp
}

extension Date: ServerTimestampWrappable {
  /// Converts `timestamp` to a `Date`.
  public static func wrap(_ timestamp: Timestamp) throws -> Date {
    timestamp.dateValue()
  }

  /// Converts `value` to a `Timestamp`.
  public static func unwrap(_ value: Date) throws -> Timestamp {
    Timestamp(date: value)
  }
}

extension Timestamp: ServerTimestampWrappable {
  /// Wraps `timestamp` as `Self`.
  public static func wrap(_ timestamp: Timestamp) throws -> Self {
    #if canImport(FirebaseCore)
      guard let wrapped = timestamp as? Self else {
        throw FirestoreDecodingError.decodingIsNotSupported(
          "Timestamp could not be wrapped as \(Self.self)."
        )
      }
      return wrapped
    #else
      return timestamp
    #endif
  }

  /// Returns `value` directly as a `Timestamp`.
  public static func unwrap(_ value: Timestamp) throws -> Timestamp {
    value
  }
}

/// Writes `FieldValue.serverTimestamp()` when `wrappedValue == nil`, or the timestamp value when
/// non-nil.
@propertyWrapper
public struct ServerTimestamp<Value: ServerTimestampWrappable & Codable>: Codable {
  /// The wrapped timestamp value, or `nil` when pending server assignment.
  public var wrappedValue: Value?

  /// Creates a `@ServerTimestamp` property wrapper with an optional initial value.
  public init(wrappedValue: Value?) {
    self.wrappedValue = wrappedValue
  }

  /// Decodes a `@ServerTimestamp` field as `nil` when null, or via `Value.wrap(_:)`.
  public init(from decoder: any Decoder) throws {
    let container = try decoder.singleValueContainer()
    if container.decodeNil() {
      wrappedValue = nil
    } else {
      let ts = try container.decode(Timestamp.self)
      wrappedValue = try Value.wrap(ts)
    }
  }

  /// Encodes `wrappedValue` via `Value.unwrap(_:)`, or `FieldValue.serverTimestamp()` when `nil`.
  public func encode(to encoder: any Encoder) throws {
    var container = encoder.singleValueContainer()
    if let val = wrappedValue {
      try container.encode(Value.unwrap(val))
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
  /// The wrapped optional value.
  public var wrappedValue: Value?

  /// Creates an `@ExplicitNull` property wrapper with an optional initial value.
  public init(wrappedValue: Value?) {
    self.wrappedValue = wrappedValue
  }
}

extension ExplicitNull: Equatable where Value: Equatable {}
extension ExplicitNull: Hashable where Value: Hashable {}
extension ExplicitNull: Sendable where Value: Sendable {}

extension ExplicitNull: Encodable where Value: Encodable {
  /// Encodes the wrapped value, or `null` when `wrappedValue` is `nil`.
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
  /// Decodes `nil` when the field is null, or decodes the wrapped `Value`.
  public init(from decoder: any Decoder) throws {
    let container = try decoder.singleValueContainer()
    if container.decodeNil() {
      wrappedValue = nil
    } else {
      wrappedValue = try container.decode(Value.self)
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

  // swiftformat:disable:next extensionAccessControl
  extension _CodableTimestamp {
    /// Decodes a `Timestamp` natively from `Firestore.Decoder` or from `{seconds, nanoseconds}`.
    public init(from decoder: any Decoder) throws {
      if let fsDec = decoder as? _FirestoreValueDecoder {
        let ts = try fsDec.unboxTimestamp()
        self.init(seconds: ts.seconds, nanoseconds: ts.nanoseconds)
        return
      }
      let c = try decoder.container(keyedBy: _TimestampCodingKeys.self)
      try self.init(
        seconds: c.decode(Int64.self, forKey: .seconds),
        nanoseconds: c.decode(Int32.self, forKey: .nanoseconds)
      )
    }

    /// Encodes a `Timestamp` natively into `Firestore.Encoder` or as `{seconds, nanoseconds}`.
    public func encode(to encoder: any Encoder) throws {
      if let fsEnc = encoder as? _FirestoreValueEncoder {
        fsEnc.boxTimestamp(FirestoreCore.Timestamp(seconds: seconds, nanoseconds: nanoseconds))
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
  // FirestoreCore is in the same Swift package, so `@retroactive` does not apply here.
  extension FirestoreCore.Timestamp: Codable {
    private enum CodingKeys: String, CodingKey {
      case seconds
      case nanoseconds
    }

    /// Decodes a `Timestamp` natively from `Firestore.Decoder` or from `{seconds, nanoseconds}`.
    public init(from decoder: any Decoder) throws {
      if let fsDec = decoder as? _FirestoreValueDecoder {
        self = try fsDec.unboxTimestamp()
        return
      }
      let c = try decoder.container(keyedBy: CodingKeys.self)
      try self.init(
        seconds: c.decode(Int64.self, forKey: .seconds),
        nanoseconds: c.decode(Int32.self, forKey: .nanoseconds)
      )
    }

    /// Encodes a `Timestamp` natively into `Firestore.Encoder` or as `{seconds, nanoseconds}`.
    public func encode(to encoder: any Encoder) throws {
      if let fsEnc = encoder as? _FirestoreValueEncoder {
        fsEnc.boxTimestamp(self)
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
  /// Decodes a `GeoPoint` natively from `Firestore.Decoder` or from `{latitude, longitude}`.
  public init(from decoder: any Decoder) throws {
    if let fsDec = decoder as? _FirestoreValueDecoder {
      let gp = try fsDec.unboxGeoPoint()
      self.init(latitude: gp.latitude, longitude: gp.longitude)
      return
    }
    let c = try decoder.container(keyedBy: _GeoPointCodingKeys.self)
    try self.init(
      latitude: c.decode(Double.self, forKey: .latitude),
      longitude: c.decode(Double.self, forKey: .longitude)
    )
  }

  /// Encodes a `GeoPoint` natively into `Firestore.Encoder` or as `{latitude, longitude}`.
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

private enum _VectorValueCodingKeys: String, CodingKey {
  case array
}

extension _CodableVectorValue {
  /// Decodes a `VectorValue` natively from `Firestore.Decoder` or from `{"array": [...]}`.
  public init(from decoder: any Decoder) throws {
    if let fsDec = decoder as? _FirestoreValueDecoder {
      let v = try fsDec.unboxVector()
      self.init(v.array)
      return
    }
    let c = try decoder.container(keyedBy: _VectorValueCodingKeys.self)
    try self.init(c.decode([Double].self, forKey: .array))
  }

  /// Encodes a `VectorValue` natively into `Firestore.Encoder` or as `{"array": [...]}`.
  public func encode(to encoder: any Encoder) throws {
    if let fsEnc = encoder as? _FirestoreValueEncoder {
      fsEnc.box(.vector(FirestoreCore.VectorValue(array)))
      return
    }
    var c = encoder.container(keyedBy: _VectorValueCodingKeys.self)
    try c.encode(array, forKey: .array)
  }
}

extension VectorValue: _CodableVectorValue {}

private protocol _CodableDocumentReference: Codable {}

extension _CodableDocumentReference {
  /// Throws `FirestoreDecodingError.decodingIsNotSupported` because `DocumentReference` can only
  /// be decoded via `Firestore.Decoder`.
  public init(from decoder: any Decoder) throws {
    throw FirestoreDecodingError.decodingIsNotSupported(
      "DocumentReference values can only be decoded with Firestore.Decoder."
    )
  }

  /// Encodes a `DocumentReference` into `Firestore.Encoder`, or throws for other encoders.
  public func encode(to encoder: any Encoder) throws {
    if let fsEnc = encoder as? _FirestoreValueEncoder, let docRef = self as? DocumentReference {
      try fsEnc.boxDocumentReference(docRef)
      return
    }
    throw FirestoreEncodingError.encodingIsNotSupported(
      "DocumentReference values can only be encoded with Firestore.Encoder."
    )
  }
}

extension DocumentReference: _CodableDocumentReference {}

extension FieldValue: Encodable {
  /// Encodes this `FieldValue` sentinel into `Firestore.Encoder`, or throws for other encoders.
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
