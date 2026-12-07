internal import FirestoreCore
import Foundation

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
      let coreValue = try UserDataConverter.parseValueForDecoding(
        data,
        databaseID: dbID,
        passthroughRefs: &passthroughRefs
      )
      let decoder = _FirestoreValueDecoder(
        value: coreValue,
        codingPath: [],
        userInfo: userInfo,
        firestore: fs,
        documentReference: reference,
        serverTimestampBehavior: .none,
        keyDecodingStrategy: keyDecodingStrategy,
        dateDecodingStrategy: dateDecodingStrategy,
        dataDecodingStrategy: dataDecodingStrategy,
        nonConformingFloatDecodingStrategy: nonConformingFloatDecodingStrategy,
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
      let decoder = _FirestoreValueDecoder(
        value: value,
        codingPath: [],
        userInfo: userInfo,
        firestore: firestore,
        documentReference: documentReference,
        serverTimestampBehavior: serverTimestampBehavior,
        keyDecodingStrategy: keyDecodingStrategy,
        dateDecodingStrategy: dateDecodingStrategy,
        dataDecodingStrategy: dataDecodingStrategy,
        nonConformingFloatDecodingStrategy: nonConformingFloatDecodingStrategy,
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
    if case .null = decoder.value {
      throw decoder.valueNotFoundError(Self.self)
    }
    guard case let .map(dict) = decoder.value else {
      throw DecodingError.typeMismatch(
        Self.self,
        DecodingError.Context(
          codingPath: decoder.codingPath,
          debugDescription: "Expected map for Dictionary, found \(decoder.value)."
        )
      )
    }
    var out: [String: Value] = [:]
    out.reserveCapacity(dict.count)
    for (k, v) in dict {
      let childKey = _StringCodingKey(stringValue: k.rawValue)
      let child = decoder.makeChild(value: v, codingPath: decoder.codingPath + [childKey])
      out[k.rawValue] = try child.decodeValue(Value.self)
    }
    return out
  }
}

final class _FirestoreValueDecoder: Swift.Decoder {
  let value: FirestoreValue
  let codingPath: [any CodingKey]
  let userInfo: [CodingUserInfoKey: Any]
  let firestore: Firestore?
  let documentReference: DocumentReference?
  let serverTimestampBehavior: ServerTimestampBehavior
  let keyDecodingStrategy: JSONDecoder.KeyDecodingStrategy
  let dateDecodingStrategy: Firestore.Decoder.DateDecodingStrategy
  let dataDecodingStrategy: Firestore.Decoder.DataDecodingStrategy
  let nonConformingFloatDecodingStrategy: Firestore.Decoder.NonConformingFloatDecodingStrategy
  let passthroughRefs: [DocumentReferenceValue: DocumentReference]

  init(value: FirestoreValue,
       codingPath: [any CodingKey],
       userInfo: [CodingUserInfoKey: Any],
       firestore: Firestore?,
       documentReference: DocumentReference?,
       serverTimestampBehavior: ServerTimestampBehavior,
       keyDecodingStrategy: JSONDecoder.KeyDecodingStrategy,
       dateDecodingStrategy: Firestore.Decoder.DateDecodingStrategy = .timestamp,
       dataDecodingStrategy: Firestore.Decoder.DataDecodingStrategy = .blob,
       nonConformingFloatDecodingStrategy: Firestore.Decoder.NonConformingFloatDecodingStrategy =
         .throw,
       passthroughRefs: [DocumentReferenceValue: DocumentReference]) {
    self.value = Self.resolveServerTimestamp(value, behavior: serverTimestampBehavior)
    self.codingPath = codingPath
    self.userInfo = userInfo
    self.firestore = firestore
    self.documentReference = documentReference
    self.serverTimestampBehavior = serverTimestampBehavior
    self.keyDecodingStrategy = keyDecodingStrategy
    self.dateDecodingStrategy = dateDecodingStrategy
    self.dataDecodingStrategy = dataDecodingStrategy
    self.nonConformingFloatDecodingStrategy = nonConformingFloatDecodingStrategy
    self.passthroughRefs = passthroughRefs
  }

  func makeChild(value: FirestoreValue,
                 codingPath: [any CodingKey]) -> _FirestoreValueDecoder {
    _FirestoreValueDecoder(
      value: value,
      codingPath: codingPath,
      userInfo: userInfo,
      firestore: firestore,
      documentReference: documentReference,
      serverTimestampBehavior: serverTimestampBehavior,
      keyDecodingStrategy: keyDecodingStrategy,
      dateDecodingStrategy: dateDecodingStrategy,
      dataDecodingStrategy: dataDecodingStrategy,
      nonConformingFloatDecodingStrategy: nonConformingFloatDecodingStrategy,
      passthroughRefs: passthroughRefs
    )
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

  func resolveServerTimestamp(_ v: FirestoreValue) -> FirestoreValue {
    Self.resolveServerTimestamp(v, behavior: serverTimestampBehavior)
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
    if case .null = value { throw valueNotFoundError(Timestamp.self) }
    if case let .timestamp(ts) = value { return toPublicTimestamp(ts) }
    throw DecodingError.typeMismatch(
      Timestamp.self,
      DecodingError.Context(
        codingPath: codingPath,
        debugDescription: "Expected Timestamp, found \(value)."
      )
    )
  }

  func unboxGeoPoint() throws -> GeoPoint {
    if case .null = value { throw valueNotFoundError(GeoPoint.self) }
    if case let .geoPoint(gp) = value { return GeoPoint(core: gp) }
    throw DecodingError.typeMismatch(
      GeoPoint.self,
      DecodingError.Context(
        codingPath: codingPath,
        debugDescription: "Expected GeoPoint, found \(value)."
      )
    )
  }

  func unboxVector() throws -> VectorValue {
    if case .null = value { throw valueNotFoundError(VectorValue.self) }
    if case let .vector(v) = value { return VectorValue(core: v) }
    throw DecodingError.typeMismatch(
      VectorValue.self,
      DecodingError.Context(
        codingPath: codingPath,
        debugDescription: "Expected VectorValue, found \(value)."
      )
    )
  }

  func unboxBlob() throws -> Blob {
    if case .null = value { throw valueNotFoundError(Blob.self) }
    if case let .bytes(d) = value { return Blob(bytes: d) }
    if case let .map(m) = value, let bsonBlob = UserDataConverter.decodeBsonBinaryMap(m) {
      return bsonBlob
    }
    throw DecodingError.typeMismatch(
      Blob.self,
      DecodingError.Context(
        codingPath: codingPath,
        debugDescription: "Expected bytes Blob, found \(value)."
      )
    )
  }

  func unboxDocumentReference() throws -> DocumentReference {
    if case .null = value { throw valueNotFoundError(DocumentReference.self) }
    if case let .reference(ref) = value {
      if let preserved = passthroughRefs[ref] {
        return preserved
      }
      guard let firestore else {
        throw FirestoreDecodingError.decodingIsNotSupported(
          "Cannot decode DocumentReference without an associated Firestore instance."
        )
      }
      return DocumentReference(firestore: firestore, key: ref.key)
    }
    throw DecodingError.typeMismatch(
      DocumentReference.self,
      DecodingError.Context(
        codingPath: codingPath,
        debugDescription: "Expected DocumentReference, found \(value)."
      )
    )
  }

  func decodeValue<T: Decodable>(_ type: T.Type) throws -> T {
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
    if case .null = value { throw valueNotFoundError(Date.self) }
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
    if case .null = value { throw valueNotFoundError(Data.self) }
    switch dataDecodingStrategy {
    case .blob:
      if case let .bytes(d) = value { return d }
      if case let .string(str) = value {
        guard let d = Data(base64Encoded: str) else {
          throw DecodingError.dataCorrupted(
            DecodingError.Context(
              codingPath: codingPath,
              debugDescription: "Encountered Data string is not valid Base64."
            )
          )
        }
        return d
      }
      throw DecodingError.typeMismatch(
        Data.self,
        DecodingError.Context(
          codingPath: codingPath,
          debugDescription: "Expected bytes Data, found \(value)."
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
    if case .null = value { throw valueNotFoundError(URL.self) }
    guard case let .string(s) = value else {
      throw DecodingError.typeMismatch(
        URL.self,
        DecodingError.Context(
          codingPath: codingPath,
          debugDescription: "Expected URL string, found \(value)."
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
    if case .null = value { throw valueNotFoundError(Decimal.self) }
    if case let .integer(i) = value {
      return Decimal(i)
    }
    let d = try _FirestoreSingleValueDecodingContainer(decoder: self).decode(Double.self)
    return Decimal(d)
  }

  func container<Key: CodingKey>(keyedBy type: Key.Type) throws -> KeyedDecodingContainer<Key> {
    if case .null = value {
      throw DecodingError.valueNotFound(
        KeyedDecodingContainer<Key>.self,
        DecodingError.Context(
          codingPath: codingPath,
          debugDescription: "Cannot get keyed decoding container -- found null value instead."
        )
      )
    }
    guard case let .map(dict) = value else {
      throw DecodingError.typeMismatch(
        [String: Any].self,
        DecodingError.Context(
          codingPath: codingPath,
          debugDescription: "Expected map, found \(value)."
        )
      )
    }
    return KeyedDecodingContainer(_FirestoreKeyedDecodingContainer<Key>(decoder: self, map: dict))
  }

  func unkeyedContainer() throws -> any UnkeyedDecodingContainer {
    if case .null = value {
      throw DecodingError.valueNotFound(
        (any UnkeyedDecodingContainer).self,
        DecodingError.Context(
          codingPath: codingPath,
          debugDescription: "Cannot get unkeyed decoding container -- found null value instead."
        )
      )
    }
    guard case let .array(arr) = value else {
      throw DecodingError.typeMismatch(
        [Any].self,
        DecodingError.Context(
          codingPath: codingPath,
          debugDescription: "Expected array, found \(value)."
        )
      )
    }
    return _FirestoreUnkeyedDecodingContainer(decoder: self, array: arr)
  }

  func singleValueContainer() throws -> any SingleValueDecodingContainer {
    _FirestoreSingleValueDecodingContainer(decoder: self)
  }
}
