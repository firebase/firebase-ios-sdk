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

internal import FirestoreCore
import Foundation
import os

private let decoderLogger = Logger(
  subsystem: "com.google.firebase.firestore",
  category: "Firestore"
)

/// Immutable snapshot of a `Firestore.Decoder`'s configuration captured synchronously before
/// starting an asynchronous read so later caller mutations do not affect in-flight decoding.
struct _FirestoreDecoderOptions {
  let userInfo: [CodingUserInfoKey: Any]
  let keyDecodingStrategy: JSONDecoder.KeyDecodingStrategy
  let dateDecodingStrategy: Firestore.Decoder.DateDecodingStrategy
  let dataDecodingStrategy: Firestore.Decoder.DataDecodingStrategy
  let nonConformingFloatDecodingStrategy: Firestore.Decoder.NonConformingFloatDecodingStrategy

  init(from decoder: Firestore.Decoder) {
    userInfo = decoder.userInfo
    keyDecodingStrategy = decoder.keyDecodingStrategy
    if case let .formatted(formatter) = decoder.dateDecodingStrategy,
       let copied = formatter.copy() as? DateFormatter {
      dateDecodingStrategy = .formatted(copied)
    } else {
      dateDecodingStrategy = decoder.dateDecodingStrategy
    }
    dataDecodingStrategy = decoder.dataDecodingStrategy
    nonConformingFloatDecodingStrategy = decoder.nonConformingFloatDecodingStrategy
  }
}

public extension Firestore {
  /// Decodes Firestore document dictionaries and snapshots into Swift `Decodable` types.
  final class Decoder {
    /// The strategy to use for decoding `Date` values from Firestore documents.
    public enum DateDecodingStrategy {
      /// Decodes Firestore `Timestamp` values as `Date` (default).
      case timestamp
      /// Defers to `Date`'s own `Decodable` implementation.
      case deferredToDate
      /// Decodes a UNIX timestamp in seconds as `Date`.
      case secondsSince1970
      /// Decodes a UNIX timestamp in milliseconds as `Date`.
      case millisecondsSince1970
      /// Decodes an ISO-8601 formatted string as `Date`.
      case iso8601
      /// Decodes a string formatted by the given `DateFormatter` as `Date`.
      case formatted(DateFormatter)
      /// Decodes `Date` using a custom closure.
      case custom((any Swift.Decoder) throws -> Date)
    }

    /// The strategy to use for decoding `Data` values from Firestore documents.
    public enum DataDecodingStrategy {
      /// Decodes native Firestore bytes (with legacy Base64 string fallback) as `Data` (default).
      case blob
      /// Defers to `Data`'s own `Decodable` implementation.
      case deferredToData
      /// Decodes a Base64-encoded string as `Data`.
      case base64
      /// Decodes `Data` using a custom closure.
      case custom((any Swift.Decoder) throws -> Data)
    }

    /// The strategy to use for non-conforming floating-point values (`NaN`, `Infinity`).
    public enum NonConformingFloatDecodingStrategy {
      /// Throws `DecodingError.dataCorrupted` upon encountering `NaN` or infinity (default).
      case `throw`
      /// Decodes the specified representation strings as `Infinity`, `-Infinity`, and `NaN`.
      case convertFromString(positiveInfinity: String, negativeInfinity: String, nan: String)
    }

    /// The strategy to use for automatically transforming coding keys during decoding.
    public typealias KeyDecodingStrategy = JSONDecoder.KeyDecodingStrategy

    /// The strategy to use in decoding dates. Defaults to `.timestamp`.
    public var dateDecodingStrategy: DateDecodingStrategy = .timestamp

    /// The strategy to use in decoding binary data. Defaults to `.blob`.
    public var dataDecodingStrategy: DataDecodingStrategy = .blob

    /// The strategy to use in decoding non-conforming floating-point numbers. Defaults to `.throw`.
    public var nonConformingFloatDecodingStrategy: NonConformingFloatDecodingStrategy = .throw

    /// The strategy to use for decoding keys. Defaults to `.useDefaultKeys`.
    public var keyDecodingStrategy: KeyDecodingStrategy = .useDefaultKeys

    /// Contextual user-provided information for use during decoding.
    public var userInfo: [CodingUserInfoKey: Any] = [:]

    /// Creates a new `Firestore.Decoder` with default strategies.
    public init() {}

    func snapshotOptions() -> _FirestoreDecoderOptions {
      _FirestoreDecoderOptions(from: self)
    }

    /// Decodes a top-level value of the given type from a Firestore document dictionary or value.
    public func decode<T: Decodable>(_ type: T.Type, from data: Any) throws -> T {
      try decode(type, from: data, in: nil)
    }

    /// Decodes a top-level value of the given type from a Firestore document dictionary or value,
    /// using `reference` to populate `@DocumentID` properties.
    public func decode<T: Decodable>(_ type: T.Type,
                                     from data: Any,
                                     in reference: DocumentReference?) throws -> T {
      var passthroughRefs: [DocumentReferenceValue: DocumentReference] = [:]
      let fs = reference?.firestore
      let dbID = fs?.databaseID ?? UserDataConverter.defaultDatabaseID
      let node = try UserDataConverter.parseNodeForDecoding(
        data,
        databaseID: dbID,
        passthroughRefs: &passthroughRefs
      )
      let decoder = _FirestoreValueDecoder(
        node: node,
        codingPath: [],
        firestore: fs,
        documentReference: reference,
        serverTimestampBehavior: .none,
        options: snapshotOptions(),
        passthroughRefs: passthroughRefs
      )
      return try decoder.decodeValue(type)
    }

    func decode<T: Decodable>(_ type: T.Type,
                              from object: ObjectValue,
                              firestore: Firestore,
                              documentReference: DocumentReference?,
                              serverTimestampBehavior: ServerTimestampBehavior = .none) throws
      -> T {
      try decode(
        type,
        fromValue: .map(object.fields),
        firestore: firestore,
        documentReference: documentReference,
        serverTimestampBehavior: serverTimestampBehavior
      )
    }

    func decode<T: Decodable>(_ type: T.Type,
                              fromValue value: FirestoreValue,
                              firestore: Firestore,
                              documentReference: DocumentReference?,
                              serverTimestampBehavior: ServerTimestampBehavior = .none) throws
      -> T {
      try Self.decode(
        type,
        fromValue: value,
        firestore: firestore,
        documentReference: documentReference,
        serverTimestampBehavior: serverTimestampBehavior,
        options: snapshotOptions()
      )
    }

    static func decode<T: Decodable>(_ type: T.Type,
                                     fromValue value: FirestoreValue,
                                     firestore: Firestore,
                                     documentReference: DocumentReference?,
                                     serverTimestampBehavior: ServerTimestampBehavior = .none,
                                     options: _FirestoreDecoderOptions) throws -> T {
      let decoder = _FirestoreValueDecoder(
        node: .value(value),
        codingPath: [],
        firestore: firestore,
        documentReference: documentReference,
        serverTimestampBehavior: serverTimestampBehavior,
        options: options,
        passthroughRefs: [:]
      )
      return try decoder.decodeValue(type)
    }
  }
}

// MARK: - Internal Direct FirestoreValue Decoder

protocol _FirestoreStringDictionaryDecodableMarker {
  static func decodePreservingKeys(from decoder: _FirestoreValueDecoder) throws -> Self
}

extension Dictionary: _FirestoreStringDictionaryDecodableMarker
  where Key == String, Value: Decodable {
  static func decodePreservingKeys(from decoder: _FirestoreValueDecoder) throws -> Self {
    try decoder.throwIfDeferredError()
    if case .value(.null) = decoder.node {
      throw decoder.valueNotFoundError(Self.self)
    }
    switch decoder.node {
    case let .value(.map(dict)):
      var out: [String: Value] = [:]
      out.reserveCapacity(dict.count)
      for (k, v) in dict {
        let childKey = _StringCodingKey(stringValue: k.rawValue)
        let child = decoder.makeChild(node: .value(v), codingPath: decoder.codingPath + [childKey])
        out[k.rawValue] = try child.decodeValue(Value.self)
      }
      return out
    case let .map(dict):
      var out: [String: Value] = [:]
      out.reserveCapacity(dict.count)
      for (k, childNode) in dict {
        let childKey = _StringCodingKey(stringValue: k.rawValue)
        let child = decoder.makeChild(node: childNode, codingPath: decoder.codingPath + [childKey])
        out[k.rawValue] = try child.decodeValue(Value.self)
      }
      return out
    default:
      throw DecodingError.typeMismatch(
        Self.self,
        DecodingError.Context(
          codingPath: decoder.codingPath,
          debugDescription: "Expected map for Dictionary, found \(decoder.node)."
        )
      )
    }
  }
}

final class _FirestoreValueDecoder: Swift.Decoder {
  let node: _DecodingNode
  let codingPath: [any CodingKey]
  let firestore: Firestore?
  let documentReference: DocumentReference?
  let serverTimestampBehavior: ServerTimestampBehavior
  let options: _FirestoreDecoderOptions
  let passthroughRefs: [DocumentReferenceValue: DocumentReference]

  var userInfo: [CodingUserInfoKey: Any] { options.userInfo }
  var keyDecodingStrategy: JSONDecoder.KeyDecodingStrategy { options.keyDecodingStrategy }
  var dateDecodingStrategy: Firestore.Decoder.DateDecodingStrategy { options.dateDecodingStrategy }
  var dataDecodingStrategy: Firestore.Decoder.DataDecodingStrategy { options.dataDecodingStrategy }
  var nonConformingFloatDecodingStrategy: Firestore.Decoder.NonConformingFloatDecodingStrategy {
    options.nonConformingFloatDecodingStrategy
  }

  init(node: _DecodingNode,
       codingPath: [any CodingKey],
       firestore: Firestore?,
       documentReference: DocumentReference?,
       serverTimestampBehavior: ServerTimestampBehavior,
       options: _FirestoreDecoderOptions,
       passthroughRefs: [DocumentReferenceValue: DocumentReference]) {
    if case let .value(v) = node {
      self.node = .value(Self.resolveServerTimestamp(v, behavior: serverTimestampBehavior))
    } else {
      self.node = node
    }
    self.codingPath = codingPath
    self.firestore = firestore
    self.documentReference = documentReference
    self.serverTimestampBehavior = serverTimestampBehavior
    self.options = options
    self.passthroughRefs = passthroughRefs
  }

  func makeChild(node: _DecodingNode,
                 codingPath: [any CodingKey]) -> _FirestoreValueDecoder {
    _FirestoreValueDecoder(
      node: node,
      codingPath: codingPath,
      firestore: firestore,
      documentReference: documentReference,
      serverTimestampBehavior: serverTimestampBehavior,
      options: options,
      passthroughRefs: passthroughRefs
    )
  }

  func throwIfDeferredError() throws {
    if case let .deferredError(error) = node {
      throw error
    }
  }

  func scalarValue() throws -> FirestoreValue? {
    switch node {
    case let .value(v):
      return v
    case let .deferredError(error):
      throw error
    case .map, .array:
      return nil
    }
  }

  static func resolveServerTimestamp(_ v: FirestoreValue,
                                     behavior: ServerTimestampBehavior) -> FirestoreValue {
    guard case let .serverTimestamp(localTime, prev) = v else { return v }
    switch behavior {
    case .none: return .null
    case .estimate: return .timestamp(localTime)
    case .previous: return prev.map { resolveServerTimestamp($0, behavior: behavior) } ?? .null
    }
  }

  func valueNotFoundError(_ type: Any.Type) -> DecodingError {
    DecodingError.valueNotFound(
      type,
      DecodingError.Context(
        codingPath: codingPath,
        debugDescription: "Expected \(type) value but found null instead."
      )
    )
  }

  private func castDecoded<T>(_ result: Any, to type: T.Type) throws -> T {
    guard let typed = result as? T else {
      throw DecodingError.typeMismatch(
        type,
        DecodingError.Context(
          codingPath: codingPath,
          debugDescription: "Expected \(type), found \(Swift.type(of: result))."
        )
      )
    }
    return typed
  }

  func unboxTimestamp() throws -> Timestamp {
    try throwIfDeferredError()
    if case .value(.null) = node { throw valueNotFoundError(Timestamp.self) }
    if case let .value(.timestamp(ts)) = node { return toPublicTimestamp(ts) }
    throw DecodingError.typeMismatch(
      Timestamp.self,
      DecodingError.Context(
        codingPath: codingPath,
        debugDescription: "Expected Timestamp, found \(node)."
      )
    )
  }

  func unboxGeoPoint() throws -> GeoPoint {
    try throwIfDeferredError()
    if case .value(.null) = node { throw valueNotFoundError(GeoPoint.self) }
    if case let .value(.geoPoint(gp)) = node { return GeoPoint(core: gp) }
    throw DecodingError.typeMismatch(
      GeoPoint.self,
      DecodingError.Context(
        codingPath: codingPath,
        debugDescription: "Expected GeoPoint, found \(node)."
      )
    )
  }

  func unboxVector() throws -> VectorValue {
    try throwIfDeferredError()
    if case .value(.null) = node { throw valueNotFoundError(VectorValue.self) }
    if case let .value(.vector(vec)) = node { return VectorValue(core: vec) }
    throw DecodingError.typeMismatch(
      VectorValue.self,
      DecodingError.Context(
        codingPath: codingPath,
        debugDescription: "Expected VectorValue, found \(node)."
      )
    )
  }

  func unboxBlob() throws -> Blob {
    try throwIfDeferredError()
    if case .value(.null) = node { throw valueNotFoundError(Blob.self) }
    if case let .value(.bytes(d)) = node { return Blob(bytes: d) }
    if case let .value(.map(m)) = node, let bsonBlob = UserDataConverter.decodeBsonBinaryMap(m) {
      return bsonBlob
    }
    if case let .map(m) = node, let bsonBlob = UserDataConverter.decodeBsonBinaryNodeMap(m) {
      return bsonBlob
    }
    throw DecodingError.typeMismatch(
      Blob.self,
      DecodingError.Context(
        codingPath: codingPath,
        debugDescription: "Expected bytes Blob, found \(node)."
      )
    )
  }

  func unboxDocumentReference() throws -> DocumentReference {
    try throwIfDeferredError()
    if case .value(.null) = node { throw valueNotFoundError(DocumentReference.self) }
    if case let .value(.reference(ref)) = node {
      if let preserved = passthroughRefs[ref] {
        return preserved
      }
      guard let firestore else {
        throw FirestoreDecodingError.decodingIsNotSupported(
          "Cannot decode DocumentReference without an associated Firestore instance."
        )
      }
      if ref.databaseID != firestore.databaseID {
        let refProject = ref.databaseID.projectID
        let refDB = ref.databaseID.databaseID
        let curProject = firestore.databaseID.projectID
        let curDB = firestore.databaseID.databaseID
        decoderLogger.warning(
          "Document reference is for a different database (\(refProject, privacy: .public)/\(refDB, privacy: .public)) which is not supported. It will be treated as a reference within the current database (\(curProject, privacy: .public)/\(curDB, privacy: .public)) instead."
        )
      }
      return DocumentReference(firestore: firestore, key: ref.key)
    }
    throw DecodingError.typeMismatch(
      DocumentReference.self,
      DecodingError.Context(
        codingPath: codingPath,
        debugDescription: "Expected DocumentReference, found \(node)."
      )
    )
  }

  func decodeValue<T: Decodable>(_ type: T.Type) throws -> T {
    if !(type is any DocumentIDMarker.Type) {
      try throwIfDeferredError()
    }
    if type == Date.self {
      return try castDecoded(decodeDate(), to: type)
    }
    if type == Data.self {
      return try castDecoded(decodeData(), to: type)
    }
    if type == URL.self {
      return try castDecoded(decodeURL(), to: type)
    }
    if type == Decimal.self {
      return try castDecoded(decodeDecimal(), to: type)
    }
    if type == Timestamp.self {
      return try castDecoded(unboxTimestamp(), to: type)
    }
    if type == GeoPoint.self {
      return try castDecoded(unboxGeoPoint(), to: type)
    }
    if type == VectorValue.self {
      return try castDecoded(unboxVector(), to: type)
    }
    if type == Blob.self {
      return try castDecoded(unboxBlob(), to: type)
    }
    if type == DocumentReference.self {
      return try castDecoded(unboxDocumentReference(), to: type)
    }
    if let dictType = type as? any _FirestoreStringDictionaryDecodableMarker.Type {
      return try castDecoded(dictType.decodePreservingKeys(from: self), to: type)
    }
    return try T(from: self)
  }

  private func decodeDate() throws -> Date {
    try throwIfDeferredError()
    if case .value(.null) = node { throw valueNotFoundError(Date.self) }
    switch dateDecodingStrategy {
    case .timestamp:
      return try unboxTimestamp().dateValue()
    case .deferredToDate:
      return try Date(from: self)
    case .secondsSince1970:
      let secs = try _FirestoreSingleValueDecodingContainer(decoder: self).decode(Double.self)
      return Date(timeIntervalSince1970: secs)
    case .millisecondsSince1970:
      let ms = try _FirestoreSingleValueDecodingContainer(decoder: self).decode(Double.self)
      return Date(timeIntervalSince1970: ms / 1000.0)
    case .iso8601:
      let str = try _FirestoreSingleValueDecodingContainer(decoder: self).decode(String.self)
      guard let date = FirestoreISO8601Formatter.shared.date(from: str) else {
        throw DecodingError.dataCorrupted(
          DecodingError.Context(
            codingPath: codingPath,
            debugDescription: "Invalid ISO8601 date string: \(str)"
          )
        )
      }
      return date
    case let .formatted(formatter):
      let str = try _FirestoreSingleValueDecodingContainer(decoder: self).decode(String.self)
      guard let date = formatter.date(from: str) else {
        throw DecodingError.dataCorrupted(
          DecodingError.Context(
            codingPath: codingPath,
            debugDescription: "Date string does not match formatter: \(str)"
          )
        )
      }
      return date
    case let .custom(closure):
      return try closure(self)
    }
  }

  private func decodeData() throws -> Data {
    try throwIfDeferredError()
    if case .value(.null) = node { throw valueNotFoundError(Data.self) }
    switch dataDecodingStrategy {
    case .blob:
      if case let .value(.bytes(d)) = node { return d }
      if case let .value(.string(str)) = node, let d = Data(base64Encoded: str) {
        return d
      }
      throw DecodingError.typeMismatch(
        Data.self,
        DecodingError.Context(
          codingPath: codingPath,
          debugDescription: "Expected bytes Data, found \(node)."
        )
      )
    case .deferredToData:
      return try Data(from: self)
    case .base64:
      let str = try _FirestoreSingleValueDecodingContainer(decoder: self).decode(String.self)
      guard let d = Data(base64Encoded: str) else {
        throw DecodingError.dataCorrupted(
          DecodingError.Context(
            codingPath: codingPath,
            debugDescription: "Invalid base64 data string."
          )
        )
      }
      return d
    case let .custom(closure):
      return try closure(self)
    }
  }

  private func decodeURL() throws -> URL {
    try throwIfDeferredError()
    if case .value(.null) = node { throw valueNotFoundError(URL.self) }
    guard case let .value(.string(s)) = node else {
      throw DecodingError.typeMismatch(
        URL.self,
        DecodingError.Context(
          codingPath: codingPath,
          debugDescription: "Expected URL string, found \(node)."
        )
      )
    }
    guard let url = URL(string: s) else {
      throw DecodingError.dataCorrupted(
        DecodingError.Context(
          codingPath: codingPath,
          debugDescription: "Invalid URL string: \(s)"
        )
      )
    }
    return url
  }

  private func decodeDecimal() throws -> Decimal {
    try throwIfDeferredError()
    if case .value(.null) = node { throw valueNotFoundError(Decimal.self) }
    if case let .value(.integer(i)) = node {
      return Decimal(i)
    }
    let d = try _FirestoreSingleValueDecodingContainer(decoder: self).decode(Double.self)
    guard d.isFinite else {
      throw DecodingError.dataCorrupted(
        DecodingError.Context(
          codingPath: codingPath,
          debugDescription: "Non-finite Double value \(d) cannot be represented as Decimal."
        )
      )
    }
    let dec = Decimal(d)
    guard !dec.isNaN else {
      throw DecodingError.dataCorrupted(
        DecodingError.Context(
          codingPath: codingPath,
          debugDescription: "Double value \(d) overflows Decimal range."
        )
      )
    }
    return dec
  }

  func container<Key: CodingKey>(keyedBy type: Key.Type) throws -> KeyedDecodingContainer<Key> {
    try throwIfDeferredError()
    if case .value(.null) = node {
      throw DecodingError.valueNotFound(
        KeyedDecodingContainer<Key>.self,
        DecodingError.Context(
          codingPath: codingPath,
          debugDescription: "Cannot get keyed decoding container -- found null value instead."
        )
      )
    }
    switch node {
    case let .value(.map(dict)):
      return KeyedDecodingContainer(
        _FirestoreKeyedDecodingContainer<Key>(decoder: self, storage: .values(dict))
      )
    case let .map(dict):
      return KeyedDecodingContainer(
        _FirestoreKeyedDecodingContainer<Key>(decoder: self, storage: .nodes(dict))
      )
    default:
      throw DecodingError.typeMismatch(
        [String: Any].self,
        DecodingError.Context(
          codingPath: codingPath,
          debugDescription: "Expected map, found \(node)."
        )
      )
    }
  }

  func unkeyedContainer() throws -> any UnkeyedDecodingContainer {
    try throwIfDeferredError()
    if case .value(.null) = node {
      throw DecodingError.valueNotFound(
        (any UnkeyedDecodingContainer).self,
        DecodingError.Context(
          codingPath: codingPath,
          debugDescription: "Cannot get unkeyed decoding container -- found null value instead."
        )
      )
    }
    switch node {
    case let .value(.array(arr)):
      return _FirestoreUnkeyedDecodingContainer(decoder: self, storage: .values(arr))
    case let .array(arr):
      return _FirestoreUnkeyedDecodingContainer(decoder: self, storage: .nodes(arr))
    default:
      throw DecodingError.typeMismatch(
        [Any].self,
        DecodingError.Context(
          codingPath: codingPath,
          debugDescription: "Expected array, found \(node)."
        )
      )
    }
  }

  func singleValueContainer() throws -> any SingleValueDecodingContainer {
    _FirestoreSingleValueDecodingContainer(decoder: self)
  }
}
