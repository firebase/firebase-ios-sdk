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
    case let .value(v) where v.mapType == .normal:
      guard case let .map(dict) = v else {
        throw DecodingError.typeMismatch(
          Self.self,
          DecodingError.Context(
            codingPath: decoder.codingPath,
            debugDescription: "Expected map for Dictionary, found \(decoder.node)."
          )
        )
      }
      var out: [String: Value] = [:]
      out.reserveCapacity(dict.count)
      for (k, val) in dict {
        let childKey = _StringCodingKey(stringValue: k.rawValue)
        let child = decoder.makeChild(
          node: .value(val),
          codingPath: decoder.codingPath + [childKey]
        )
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
    if case let .value(v) = node, let bin = v.bsonBinaryValue {
      return Blob(bsonBinary: bin.payload, subtype: bin.subtype)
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

  func unboxMinKey() throws -> MinKey {
    try throwIfDeferredError()
    if case .value(.null) = node { throw valueNotFoundError(MinKey.self) }
    if case let .value(v) = node {
      if v.mapType == .minKey { return MinKey.shared }
      if case let .map(m) = v, case .boolean(true) = m[RawUTF8Key("isFirestoreMinKey")] {
        return MinKey.shared
      }
    }
    if case let .map(m) = node {
      if m.count == 1, case .value(.null) = m[RawUTF8Key("__min__")] {
        return MinKey.shared
      }
      if case .value(.boolean(true)) = m[RawUTF8Key("isFirestoreMinKey")] {
        return MinKey.shared
      }
    }
    throw DecodingError.typeMismatch(
      MinKey.self,
      DecodingError.Context(
        codingPath: codingPath,
        debugDescription: "Expected MinKey, found \(node)."
      )
    )
  }

  func unboxMaxKey() throws -> MaxKey {
    try throwIfDeferredError()
    if case .value(.null) = node { throw valueNotFoundError(MaxKey.self) }
    if case let .value(v) = node {
      if v.mapType == .maxKey { return MaxKey.shared }
      if case let .map(m) = v, case .boolean(true) = m[RawUTF8Key("isFirestoreMaxKey")] {
        return MaxKey.shared
      }
    }
    if case let .map(m) = node {
      if m.count == 1, case .value(.null) = m[RawUTF8Key("__max__")] {
        return MaxKey.shared
      }
      if case .value(.boolean(true)) = m[RawUTF8Key("isFirestoreMaxKey")] {
        return MaxKey.shared
      }
    }
    throw DecodingError.typeMismatch(
      MaxKey.self,
      DecodingError.Context(
        codingPath: codingPath,
        debugDescription: "Expected MaxKey, found \(node)."
      )
    )
  }

  func unboxInt32Value() throws -> Int32Value {
    try throwIfDeferredError()
    if case .value(.null) = node { throw valueNotFoundError(Int32Value.self) }
    if case let .value(v) = node, let i32 = v.int32Value {
      return Int32Value(i32)
    }
    if case let .map(m) = node, m.count == 1,
       case let .value(.integer(i)) = m[RawUTF8Key("__int__")] {
      return Int32Value(Int32(truncatingIfNeeded: i))
    }
    throw DecodingError.typeMismatch(
      Int32Value.self,
      DecodingError.Context(
        codingPath: codingPath,
        debugDescription: "Expected Int32Value, found \(node)."
      )
    )
  }

  func unboxDecimal128Value() throws -> Decimal128Value {
    try throwIfDeferredError()
    if case .value(.null) = node { throw valueNotFoundError(Decimal128Value.self) }
    if case let .value(v) = node, let decStr = v.decimal128String {
      return Decimal128Value(decStr)
    }
    if case let .map(m) = node, m.count == 1,
       case let .value(.string(s)) = m[RawUTF8Key("__decimal128__")],
       Quadruple.parse(s) != nil {
      return Decimal128Value(s)
    }
    throw DecodingError.typeMismatch(
      Decimal128Value.self,
      DecodingError.Context(
        codingPath: codingPath,
        debugDescription: "Expected Decimal128Value, found \(node)."
      )
    )
  }

  func unboxBSONObjectId() throws -> BSONObjectId {
    try throwIfDeferredError()
    if case .value(.null) = node { throw valueNotFoundError(BSONObjectId.self) }
    if case let .value(v) = node, let oid = v.bsonObjectIdValue {
      return BSONObjectId(oid)
    }
    if case let .map(m) = node, m.count == 1,
       case let .value(.string(s)) = m[RawUTF8Key("__oid__")] {
      return BSONObjectId(s)
    }
    throw DecodingError.typeMismatch(
      BSONObjectId.self,
      DecodingError.Context(
        codingPath: codingPath,
        debugDescription: "Expected BSONObjectId, found \(node)."
      )
    )
  }

  func unboxBSONTimestamp() throws -> BSONTimestamp {
    try throwIfDeferredError()
    if case .value(.null) = node { throw valueNotFoundError(BSONTimestamp.self) }
    if case let .value(v) = node, let ts = v.bsonTimestampValue {
      return BSONTimestamp(seconds: ts.seconds, increment: ts.increment)
    }
    if case let .map(m) = node, m.count == 1,
       case let .map(inner) = m[RawUTF8Key("__request_timestamp__")], inner.count == 2,
       case let .value(.integer(s)) = inner[RawUTF8Key("seconds")],
       case let .value(.integer(inc)) = inner[RawUTF8Key("increment")] {
      return BSONTimestamp(
        seconds: UInt32(truncatingIfNeeded: s),
        increment: UInt32(truncatingIfNeeded: inc)
      )
    }
    throw DecodingError.typeMismatch(
      BSONTimestamp.self,
      DecodingError.Context(
        codingPath: codingPath,
        debugDescription: "Expected BSONTimestamp, found \(node)."
      )
    )
  }

  func unboxRegexValue() throws -> RegexValue {
    try throwIfDeferredError()
    if case .value(.null) = node { throw valueNotFoundError(RegexValue.self) }
    if case let .value(v) = node, let rx = v.regexValue {
      return RegexValue(pattern: rx.pattern, options: rx.options)
    }
    if case let .map(m) = node, m.count == 1,
       case let .map(inner) = m[RawUTF8Key("__regex__")], inner.count == 2,
       case let .value(.string(pattern)) = inner[RawUTF8Key("pattern")],
       case let .value(.string(options)) = inner[RawUTF8Key("options")] {
      return RegexValue(pattern: pattern, options: options)
    }
    throw DecodingError.typeMismatch(
      RegexValue.self,
      DecodingError.Context(
        codingPath: codingPath,
        debugDescription: "Expected RegexValue, found \(node)."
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
    if type == MinKey.self {
      return try castDecoded(unboxMinKey(), to: type)
    }
    if type == MaxKey.self {
      return try castDecoded(unboxMaxKey(), to: type)
    }
    if type == Int32Value.self {
      return try castDecoded(unboxInt32Value(), to: type)
    }
    if type == Decimal128Value.self {
      return try castDecoded(unboxDecimal128Value(), to: type)
    }
    if type == BSONObjectId.self {
      return try castDecoded(unboxBSONObjectId(), to: type)
    }
    if type == BSONTimestamp.self {
      return try castDecoded(unboxBSONTimestamp(), to: type)
    }
    if type == RegexValue.self {
      return try castDecoded(unboxRegexValue(), to: type)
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
    case let .value(v) where v.mapType == .normal:
      guard case let .map(dict) = v else {
        throw DecodingError.typeMismatch(
          [String: Any].self,
          DecodingError.Context(
            codingPath: codingPath,
            debugDescription: "Expected map, found \(node)."
          )
        )
      }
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

// MARK: - Firestore Decoder Containers

struct _FirestoreKeyedDecodingContainer<Key: CodingKey>: KeyedDecodingContainerProtocol {
  enum MapStorage {
    case values([RawUTF8Key: FirestoreValue])
    case nodes([RawUTF8Key: _DecodingNode])

    var keys: [RawUTF8Key] {
      switch self {
      case let .values(dict): return Array(dict.keys)
      case let .nodes(dict): return Array(dict.keys)
      }
    }

    subscript(key: RawUTF8Key) -> _DecodingNode? {
      switch self {
      case let .values(dict): return dict[key].map(_DecodingNode.value)
      case let .nodes(dict): return dict[key]
      }
    }
  }

  let decoder: _FirestoreValueDecoder
  let storage: MapStorage

  var codingPath: [any CodingKey] { decoder.codingPath }

  init(decoder: _FirestoreValueDecoder, storage: MapStorage) {
    self.decoder = decoder
    switch decoder.keyDecodingStrategy {
    case .useDefaultKeys:
      self.storage = storage
    case .convertFromSnakeCase:
      self.storage = Self.convertKeys(storage) { RawUTF8Key(Self.fromSnakeCase($0.rawValue)) }
    case let .custom(converter):
      let path = decoder.codingPath
      self.storage = Self.convertKeys(storage) { k in
        let rawKey = _StringCodingKey(stringValue: k.rawValue)
        return RawUTF8Key(converter(path + [rawKey]).stringValue)
      }
    @unknown default:
      self.storage = storage
    }
  }

  private static func convertKeys(_ storage: MapStorage,
                                  transform: (RawUTF8Key) -> RawUTF8Key) -> MapStorage {
    switch storage {
    case let .values(map):
      var converted: [RawUTF8Key: FirestoreValue] = [:]
      converted.reserveCapacity(map.count)
      for (k, v) in map {
        let mapped = transform(k)
        if converted[mapped] == nil {
          converted[mapped] = v
        }
      }
      return .values(converted)
    case let .nodes(map):
      var converted: [RawUTF8Key: _DecodingNode] = [:]
      converted.reserveCapacity(map.count)
      for (k, v) in map {
        let mapped = transform(k)
        if converted[mapped] == nil {
          converted[mapped] = v
        }
      }
      return .nodes(converted)
    }
  }

  var allKeys: [Key] {
    storage.keys.compactMap { Key(stringValue: $0.rawValue) }
  }

  private func lookup(_ key: Key) -> _DecodingNode? {
    storage[RawUTF8Key(key.stringValue)]
  }

  static func fromSnakeCase(_ stringKey: String) -> String {
    guard !stringKey.isEmpty else { return stringKey }
    guard let firstNonUnderscore = stringKey.firstIndex(where: { $0 != "_" }) else {
      return stringKey
    }
    var lastNonUnderscore = stringKey.index(before: stringKey.endIndex)
    while lastNonUnderscore > firstNonUnderscore && stringKey[lastNonUnderscore] == "_" {
      stringKey.formIndex(before: &lastNonUnderscore)
    }

    let keyRange = firstNonUnderscore ... lastNonUnderscore
    let leadingRange = stringKey.startIndex ..< firstNonUnderscore
    let trailingRange = stringKey.index(after: lastNonUnderscore) ..< stringKey.endIndex

    let components = stringKey[keyRange].split(separator: "_")
    let joined: String =
      if components.count == 1 {
        String(stringKey[keyRange])
      } else {
        ([components[0].lowercased()] + components[1...].map(\.capitalized)).joined()
      }

    if leadingRange.isEmpty && trailingRange.isEmpty {
      return joined
    }
    if !leadingRange.isEmpty && !trailingRange.isEmpty {
      return String(stringKey[leadingRange]) + joined + String(stringKey[trailingRange])
    }
    if !leadingRange.isEmpty {
      return String(stringKey[leadingRange]) + joined
    }
    return joined + String(stringKey[trailingRange])
  }

  private func childDecoder(forKey key: Key,
                            required: Bool = true) throws -> _FirestoreValueDecoder {
    if let found = lookup(key) {
      return decoder.makeChild(node: found, codingPath: codingPath + [key])
    }
    if !required {
      return decoder.makeChild(node: .value(.null), codingPath: codingPath + [key])
    }
    throw DecodingError.keyNotFound(
      key,
      DecodingError.Context(
        codingPath: codingPath,
        debugDescription: "No value associated with key \(key.stringValue)."
      )
    )
  }

  func contains(_ key: Key) -> Bool {
    lookup(key) != nil
  }

  func decodeNil(forKey key: Key) throws -> Bool {
    guard let found = lookup(key) else {
      throw DecodingError.keyNotFound(
        key,
        DecodingError.Context(
          codingPath: codingPath,
          debugDescription: "No value associated with key \(key.stringValue)."
        )
      )
    }
    if case let .deferredError(error) = found {
      throw error
    }
    return found.isNull(behavior: decoder.serverTimestampBehavior)
  }

  func decode(_ type: Bool.Type, forKey key: Key) throws -> Bool {
    try _FirestoreSingleValueDecodingContainer(decoder: childDecoder(forKey: key)).decode(type)
  }

  func decode(_ type: String.Type, forKey key: Key) throws -> String {
    try _FirestoreSingleValueDecodingContainer(decoder: childDecoder(forKey: key)).decode(type)
  }

  func decode(_ type: Double.Type, forKey key: Key) throws -> Double {
    try _FirestoreSingleValueDecodingContainer(decoder: childDecoder(forKey: key)).decode(type)
  }

  func decode(_ type: Float.Type, forKey key: Key) throws -> Float {
    try _FirestoreSingleValueDecodingContainer(decoder: childDecoder(forKey: key)).decode(type)
  }

  func decode(_ type: Int.Type, forKey key: Key) throws -> Int {
    try _FirestoreSingleValueDecodingContainer(decoder: childDecoder(forKey: key)).decode(type)
  }

  func decode(_ type: Int8.Type, forKey key: Key) throws -> Int8 {
    try _FirestoreSingleValueDecodingContainer(decoder: childDecoder(forKey: key)).decode(type)
  }

  func decode(_ type: Int16.Type, forKey key: Key) throws -> Int16 {
    try _FirestoreSingleValueDecodingContainer(decoder: childDecoder(forKey: key)).decode(type)
  }

  func decode(_ type: Int32.Type, forKey key: Key) throws -> Int32 {
    try _FirestoreSingleValueDecodingContainer(decoder: childDecoder(forKey: key)).decode(type)
  }

  func decode(_ type: Int64.Type, forKey key: Key) throws -> Int64 {
    try _FirestoreSingleValueDecodingContainer(decoder: childDecoder(forKey: key)).decode(type)
  }

  func decode(_ type: UInt.Type, forKey key: Key) throws -> UInt {
    try _FirestoreSingleValueDecodingContainer(decoder: childDecoder(forKey: key)).decode(type)
  }

  func decode(_ type: UInt8.Type, forKey key: Key) throws -> UInt8 {
    try _FirestoreSingleValueDecodingContainer(decoder: childDecoder(forKey: key)).decode(type)
  }

  func decode(_ type: UInt16.Type, forKey key: Key) throws -> UInt16 {
    try _FirestoreSingleValueDecodingContainer(decoder: childDecoder(forKey: key)).decode(type)
  }

  func decode(_ type: UInt32.Type, forKey key: Key) throws -> UInt32 {
    try _FirestoreSingleValueDecodingContainer(decoder: childDecoder(forKey: key)).decode(type)
  }

  func decode(_ type: UInt64.Type, forKey key: Key) throws -> UInt64 {
    try _FirestoreSingleValueDecodingContainer(decoder: childDecoder(forKey: key)).decode(type)
  }

  func decode<T: Decodable>(_ type: T.Type, forKey key: Key) throws -> T {
    if type is any DocumentIDMarker.Type {
      let c = decoder.makeChild(node: .value(.null), codingPath: codingPath + [key])
      return try c.decodeValue(type)
    }
    let c = try childDecoder(forKey: key)
    return try c.decodeValue(type)
  }

  func decodeIfPresent<T: Decodable>(_ type: T.Type, forKey key: Key) throws -> T? {
    if type is any DocumentIDMarker.Type {
      let c = decoder.makeChild(node: .value(.null), codingPath: codingPath + [key])
      return try c.decodeValue(type)
    }
    guard let found = lookup(key) else { return nil }
    if case let .deferredError(error) = found {
      throw error
    }
    if found.isNull(behavior: decoder.serverTimestampBehavior) { return nil }
    let c = decoder.makeChild(node: found, codingPath: codingPath + [key])
    return try c.decodeValue(type)
  }

  func nestedContainer<NestedKey: CodingKey>(keyedBy type: NestedKey.Type,
                                             forKey key: Key) throws
    -> KeyedDecodingContainer<NestedKey> {
    try childDecoder(forKey: key).container(keyedBy: type)
  }

  func nestedUnkeyedContainer(forKey key: Key) throws -> any UnkeyedDecodingContainer {
    try childDecoder(forKey: key).unkeyedContainer()
  }

  func superDecoder() throws -> any Swift.Decoder {
    let superKey = _StringCodingKey(stringValue: "super")
    if let found = storage[RawUTF8Key("super")] {
      return decoder.makeChild(node: found, codingPath: codingPath + [superKey])
    }
    return decoder.makeChild(node: .value(.null), codingPath: codingPath + [superKey])
  }

  func superDecoder(forKey key: Key) throws -> any Swift.Decoder {
    try childDecoder(forKey: key, required: false)
  }
}

struct _FirestoreUnkeyedDecodingContainer: UnkeyedDecodingContainer {
  enum ArrayStorage {
    case values([FirestoreValue])
    case nodes([_DecodingNode])

    var count: Int {
      switch self {
      case let .values(arr): return arr.count
      case let .nodes(arr): return arr.count
      }
    }

    subscript(index: Int) -> _DecodingNode {
      switch self {
      case let .values(arr): return .value(arr[index])
      case let .nodes(arr): return arr[index]
      }
    }
  }

  let decoder: _FirestoreValueDecoder
  let storage: ArrayStorage
  var currentIndex: Int = 0

  var codingPath: [any CodingKey] { decoder.codingPath }
  var count: Int? { storage.count }
  var isAtEnd: Bool { currentIndex >= storage.count }

  private func peekChild(for expectedType: Any.Type) throws -> _FirestoreValueDecoder {
    let indexPath = codingPath + [_StringCodingKey(intValue: currentIndex)]
    guard !isAtEnd else {
      throw DecodingError.valueNotFound(
        expectedType,
        DecodingError.Context(
          codingPath: indexPath,
          debugDescription: "Unkeyed container is at end."
        )
      )
    }
    return decoder.makeChild(node: storage[currentIndex], codingPath: indexPath)
  }

  mutating func decodeNil() throws -> Bool {
    guard !isAtEnd else {
      throw DecodingError.valueNotFound(
        Any?.self,
        DecodingError.Context(
          codingPath: codingPath + [_StringCodingKey(intValue: currentIndex)],
          debugDescription: "Unkeyed container is at end."
        )
      )
    }
    let elem = storage[currentIndex]
    if case let .deferredError(error) = elem {
      throw error
    }
    if elem.isNull(behavior: decoder.serverTimestampBehavior) {
      currentIndex += 1
      return true
    }
    return false
  }

  private mutating func decodeElement<T>(for expectedType: Any.Type = T.self,
                                         _ body: (_FirestoreValueDecoder) throws -> T) throws -> T {
    let child = try peekChild(for: expectedType)
    let result = try body(child)
    currentIndex += 1
    return result
  }

  mutating func decode(_ type: Bool.Type) throws -> Bool {
    try decodeElement { try _FirestoreSingleValueDecodingContainer(decoder: $0).decode(type) }
  }

  mutating func decode(_ type: String.Type) throws -> String {
    try decodeElement { try _FirestoreSingleValueDecodingContainer(decoder: $0).decode(type) }
  }

  mutating func decode(_ type: Double.Type) throws -> Double {
    try decodeElement { try _FirestoreSingleValueDecodingContainer(decoder: $0).decode(type) }
  }

  mutating func decode(_ type: Float.Type) throws -> Float {
    try decodeElement { try _FirestoreSingleValueDecodingContainer(decoder: $0).decode(type) }
  }

  mutating func decode(_ type: Int.Type) throws -> Int {
    try decodeElement { try _FirestoreSingleValueDecodingContainer(decoder: $0).decode(type) }
  }

  mutating func decode(_ type: Int8.Type) throws -> Int8 {
    try decodeElement { try _FirestoreSingleValueDecodingContainer(decoder: $0).decode(type) }
  }

  mutating func decode(_ type: Int16.Type) throws -> Int16 {
    try decodeElement { try _FirestoreSingleValueDecodingContainer(decoder: $0).decode(type) }
  }

  mutating func decode(_ type: Int32.Type) throws -> Int32 {
    try decodeElement { try _FirestoreSingleValueDecodingContainer(decoder: $0).decode(type) }
  }

  mutating func decode(_ type: Int64.Type) throws -> Int64 {
    try decodeElement { try _FirestoreSingleValueDecodingContainer(decoder: $0).decode(type) }
  }

  mutating func decode(_ type: UInt.Type) throws -> UInt {
    try decodeElement { try _FirestoreSingleValueDecodingContainer(decoder: $0).decode(type) }
  }

  mutating func decode(_ type: UInt8.Type) throws -> UInt8 {
    try decodeElement { try _FirestoreSingleValueDecodingContainer(decoder: $0).decode(type) }
  }

  mutating func decode(_ type: UInt16.Type) throws -> UInt16 {
    try decodeElement { try _FirestoreSingleValueDecodingContainer(decoder: $0).decode(type) }
  }

  mutating func decode(_ type: UInt32.Type) throws -> UInt32 {
    try decodeElement { try _FirestoreSingleValueDecodingContainer(decoder: $0).decode(type) }
  }

  mutating func decode(_ type: UInt64.Type) throws -> UInt64 {
    try decodeElement { try _FirestoreSingleValueDecodingContainer(decoder: $0).decode(type) }
  }

  mutating func decode<T: Decodable>(_ type: T.Type) throws -> T {
    try decodeElement { try $0.decodeValue(type) }
  }

  mutating func nestedContainer<NestedKey: CodingKey>(keyedBy type: NestedKey
    .Type) throws -> KeyedDecodingContainer<NestedKey> {
    try decodeElement(for: KeyedDecodingContainer<NestedKey>.self) {
      try $0.container(keyedBy: type)
    }
  }

  mutating func nestedUnkeyedContainer() throws -> any UnkeyedDecodingContainer {
    try decodeElement(for: (any UnkeyedDecodingContainer).self) {
      try $0.unkeyedContainer()
    }
  }

  mutating func superDecoder() throws -> any Swift.Decoder {
    try decodeElement(for: (any Swift.Decoder).self) { $0 }
  }
}

struct _FirestoreSingleValueDecodingContainer: SingleValueDecodingContainer {
  let decoder: _FirestoreValueDecoder
  var codingPath: [any CodingKey] { decoder.codingPath }

  func decodeNil() -> Bool {
    if case .value(.null) = decoder.node {
      return true
    }
    return false
  }

  func decode(_ type: Bool.Type) throws -> Bool {
    guard let v = try decoder.scalarValue() else {
      throw DecodingError.typeMismatch(
        type,
        .init(codingPath: codingPath, debugDescription: "Expected Bool.")
      )
    }
    if case .null = v { throw decoder.valueNotFoundError(type) }
    if case let .boolean(b) = v { return b }
    throw DecodingError.typeMismatch(
      type,
      .init(codingPath: codingPath, debugDescription: "Expected Bool.")
    )
  }

  func decode(_ type: String.Type) throws -> String {
    guard let v = try decoder.scalarValue() else {
      throw DecodingError.typeMismatch(
        type,
        .init(codingPath: codingPath, debugDescription: "Expected String.")
      )
    }
    if case .null = v { throw decoder.valueNotFoundError(type) }
    if case let .string(s) = v { return s }
    throw DecodingError.typeMismatch(
      type,
      .init(codingPath: codingPath, debugDescription: "Expected String.")
    )
  }

  func decode(_ type: Double.Type) throws -> Double {
    guard let v = try decoder.scalarValue() else {
      throw DecodingError.typeMismatch(
        type,
        .init(codingPath: codingPath, debugDescription: "Expected Double.")
      )
    }
    switch v {
    case .null:
      throw decoder.valueNotFoundError(type)
    case let .double(d):
      if !d.isFinite {
        if case .throw = decoder.nonConformingFloatDecodingStrategy {
          throw DecodingError.dataCorrupted(
            .init(
              codingPath: codingPath,
              debugDescription: "Non-conforming Double value \(d) cannot be decoded under .throw strategy."
            )
          )
        }
      }
      return d
    case let .integer(i):
      return Double(i)
    case let .string(s):
      if case let .convertFromString(posInf, negInf, nan) =
        decoder.nonConformingFloatDecodingStrategy {
        if s == posInf { return .infinity }
        if s == negInf { return -.infinity }
        if s == nan { return .nan }
      }
      throw DecodingError.typeMismatch(
        type,
        .init(codingPath: codingPath, debugDescription: "Expected Double.")
      )
    default:
      throw DecodingError.typeMismatch(
        type,
        .init(codingPath: codingPath, debugDescription: "Expected Double.")
      )
    }
  }

  func decode(_ type: Float.Type) throws -> Float {
    guard let v = try decoder.scalarValue() else {
      throw DecodingError.typeMismatch(
        type,
        .init(codingPath: codingPath, debugDescription: "Expected Float.")
      )
    }
    switch v {
    case .null:
      throw decoder.valueNotFoundError(type)
    case let .double(d):
      if !d.isFinite {
        if case .throw = decoder.nonConformingFloatDecodingStrategy {
          throw DecodingError.dataCorrupted(
            .init(
              codingPath: codingPath,
              debugDescription: "Non-conforming Float value \(d) cannot be decoded under .throw strategy."
            )
          )
        }
        return Float(d)
      }
      guard abs(d) <= Double(Float.greatestFiniteMagnitude) else {
        throw DecodingError.dataCorrupted(
          .init(
            codingPath: codingPath,
            debugDescription: "Numeric value \(d) does not fit in Float."
          )
        )
      }
      return Float(d)
    case let .integer(i):
      return Float(i)
    case let .string(s):
      if case let .convertFromString(posInf, negInf, nan) =
        decoder.nonConformingFloatDecodingStrategy {
        if s == posInf { return .infinity }
        if s == negInf { return -.infinity }
        if s == nan { return .nan }
      }
      throw DecodingError.typeMismatch(
        type,
        .init(codingPath: codingPath, debugDescription: "Expected Float.")
      )
    default:
      throw DecodingError.typeMismatch(
        type,
        .init(codingPath: codingPath, debugDescription: "Expected Float.")
      )
    }
  }

  private func decodeExactInteger<T: FixedWidthInteger>(_ type: T.Type) throws -> T {
    guard let v = try decoder.scalarValue() else {
      throw DecodingError.typeMismatch(
        type,
        .init(codingPath: codingPath, debugDescription: "Expected \(type).")
      )
    }
    switch v {
    case .null:
      throw decoder.valueNotFoundError(type)
    case let .integer(i):
      guard let exact = T(exactly: i) else {
        throw DecodingError.dataCorrupted(
          .init(
            codingPath: codingPath,
            debugDescription: "Integer value \(i) does not fit in \(type)."
          )
        )
      }
      return exact
    case let .double(d):
      guard d.isFinite, d.rounded() == d, let exact = T(exactly: d) else {
        throw DecodingError.dataCorrupted(
          .init(
            codingPath: codingPath,
            debugDescription: "Double value \(d) cannot be represented exactly as \(type)."
          )
        )
      }
      return exact
    default:
      throw DecodingError.typeMismatch(
        type,
        .init(codingPath: codingPath, debugDescription: "Expected \(type).")
      )
    }
  }

  func decode(_ type: Int.Type) throws -> Int { try decodeExactInteger(Int.self) }
  func decode(_ type: Int8.Type) throws -> Int8 { try decodeExactInteger(Int8.self) }
  func decode(_ type: Int16.Type) throws -> Int16 { try decodeExactInteger(Int16.self) }
  func decode(_ type: Int32.Type) throws -> Int32 { try decodeExactInteger(Int32.self) }
  func decode(_ type: Int64.Type) throws -> Int64 { try decodeExactInteger(Int64.self) }
  func decode(_ type: UInt.Type) throws -> UInt { try decodeExactInteger(UInt.self) }
  func decode(_ type: UInt8.Type) throws -> UInt8 { try decodeExactInteger(UInt8.self) }
  func decode(_ type: UInt16.Type) throws -> UInt16 { try decodeExactInteger(UInt16.self) }
  func decode(_ type: UInt32.Type) throws -> UInt32 { try decodeExactInteger(UInt32.self) }
  func decode(_ type: UInt64.Type) throws -> UInt64 { try decodeExactInteger(UInt64.self) }

  func decode<T: Decodable>(_ type: T.Type) throws -> T {
    try decoder.decodeValue(type)
  }
}
