internal import FirestoreCore
import Foundation


extension Firestore {
  /// Decodes Firestore document dictionaries into Swift `Decodable` types.
  // SAFETY: Configuration properties (`dateDecodingStrategy`, `keyDecodingStrategy`, `userInfo`) are value-typed settings read per `decode` call.
  public final class Decoder: @unchecked Sendable {
    /// The strategy to use for decoding `Date` values from Firestore documents.
    public enum DateDecodingStrategy {
      case timestamp
      case deferredToDate
      case secondsSince1970
      case millisecondsSince1970
      case iso8601
      case formatted(DateFormatter)
      case custom((any Swift.Decoder) throws -> Date)
    }

    /// The strategy to use for decoding `Data` values from Firestore documents.
    public enum DataDecodingStrategy {
      case blob
      case deferredToData
      case base64
      case custom((any Swift.Decoder) throws -> Data)
    }

    /// The strategy to use for non-JSON-conforming floating-point values (`NaN`, `Infinity`).
    public enum NonConformingFloatDecodingStrategy {
      case `throw`
      case convertFromString(positiveInfinity: String, negativeInfinity: String, nan: String)
    }

    public var dateDecodingStrategy: DateDecodingStrategy = .timestamp
    public var dataDecodingStrategy: DataDecodingStrategy = .blob
    public var nonConformingFloatDecodingStrategy: NonConformingFloatDecodingStrategy = .throw
    public var keyDecodingStrategy: JSONDecoder.KeyDecodingStrategy = .useDefaultKeys
    public var userInfo: [CodingUserInfoKey: Any] = [:]

    public init() {}

    public func decode<T: Decodable>(_ type: T.Type, from data: Any) throws -> T {
      try decode(type, from: data, in: nil)
    }

    public func decode<T: Decodable>(
      _ type: T.Type,
      from data: Any,
      in reference: DocumentReference?
    ) throws -> T {
      var passthroughRefs: [DocumentReferenceValue: DocumentReference] = [:]
      let fs = reference?.firestore ?? Firestore(projectID: "default")
      let coreValue = try UserDataConverter.parseValueForDecoding(
        data,
        databaseID: fs.databaseID,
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
        hasExplicitField: true,
        passthroughRefs: passthroughRefs
      )
      return try decoder.decodeValue(type)
    }

    func decode<T: Decodable>(
      _ type: T.Type,
      from object: ObjectValue,
      firestore: Firestore,
      documentReference: DocumentReference?,
      serverTimestampBehavior: ServerTimestampBehavior = .none
    ) throws -> T {
      let decoder = _FirestoreValueDecoder(
        value: .map(object.fields),
        codingPath: [],
        userInfo: userInfo,
        firestore: firestore,
        documentReference: documentReference,
        serverTimestampBehavior: serverTimestampBehavior,
        keyDecodingStrategy: keyDecodingStrategy,
        dateDecodingStrategy: dateDecodingStrategy,
        dataDecodingStrategy: dataDecodingStrategy,
        nonConformingFloatDecodingStrategy: nonConformingFloatDecodingStrategy,
        hasExplicitField: true,
        passthroughRefs: [:]
      )
      return try decoder.decodeValue(type)
    }
  }
}

// MARK: - Internal Direct FirestoreValue Decoder

final class _FirestoreValueDecoder: Swift.Decoder {
  let value: FirestoreValue
  let codingPath: [any CodingKey]
  let userInfo: [CodingUserInfoKey: Any]
  let firestore: Firestore
  let documentReference: DocumentReference?
  let serverTimestampBehavior: ServerTimestampBehavior
  let keyDecodingStrategy: JSONDecoder.KeyDecodingStrategy
  let dateDecodingStrategy: Firestore.Decoder.DateDecodingStrategy
  let dataDecodingStrategy: Firestore.Decoder.DataDecodingStrategy
  let nonConformingFloatDecodingStrategy: Firestore.Decoder.NonConformingFloatDecodingStrategy
  let hasExplicitFieldAtCurrentPath: Bool
  let passthroughRefs: [DocumentReferenceValue: DocumentReference]

  init(
    value: FirestoreValue,
    codingPath: [any CodingKey],
    userInfo: [CodingUserInfoKey: Any],
    firestore: Firestore,
    documentReference: DocumentReference?,
    serverTimestampBehavior: ServerTimestampBehavior,
    keyDecodingStrategy: JSONDecoder.KeyDecodingStrategy,
    dateDecodingStrategy: Firestore.Decoder.DateDecodingStrategy = .timestamp,
    dataDecodingStrategy: Firestore.Decoder.DataDecodingStrategy = .blob,
    nonConformingFloatDecodingStrategy: Firestore.Decoder.NonConformingFloatDecodingStrategy = .throw,
    hasExplicitField: Bool,
    passthroughRefs: [DocumentReferenceValue: DocumentReference]
  ) {
    self.value = value
    self.codingPath = codingPath
    self.userInfo = userInfo
    self.firestore = firestore
    self.documentReference = documentReference
    self.serverTimestampBehavior = serverTimestampBehavior
    self.keyDecodingStrategy = keyDecodingStrategy
    self.dateDecodingStrategy = dateDecodingStrategy
    self.dataDecodingStrategy = dataDecodingStrategy
    self.nonConformingFloatDecodingStrategy = nonConformingFloatDecodingStrategy
    self.hasExplicitFieldAtCurrentPath = hasExplicitField
    self.passthroughRefs = passthroughRefs
  }

  func makeChild(
    value: FirestoreValue,
    codingPath: [any CodingKey],
    hasExplicitField: Bool
  ) -> _FirestoreValueDecoder {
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
      hasExplicitField: hasExplicitField,
      passthroughRefs: passthroughRefs
    )
  }

  func resolveServerTimestamp(_ v: FirestoreValue) -> FirestoreValue {
    guard case .serverTimestamp(let localTime, let prev) = v else { return v }
    switch serverTimestampBehavior {
    case .none: return .null
    case .estimate: return .timestamp(localTime)
    case .previous: return prev.map { resolveServerTimestamp($0) } ?? .null
    }
  }

  func unboxTimestamp() throws -> Timestamp {
    let resolved = resolveServerTimestamp(value)
    if case .timestamp(let ts) = resolved { return toPublicTimestamp(ts) }
    throw DecodingError.typeMismatch(
      Timestamp.self,
      DecodingError.Context(codingPath: codingPath, debugDescription: "Expected Timestamp, found \(resolved).")
    )
  }

  func unboxGeoPoint() throws -> GeoPoint {
    if case .geoPoint(let gp) = value { return GeoPoint(core: gp) }
    throw DecodingError.typeMismatch(
      GeoPoint.self,
      DecodingError.Context(codingPath: codingPath, debugDescription: "Expected GeoPoint, found \(value).")
    )
  }

  func unboxVector() throws -> VectorValue {
    if case .vector(let v) = value { return VectorValue(core: v) }
    throw DecodingError.typeMismatch(
      VectorValue.self,
      DecodingError.Context(codingPath: codingPath, debugDescription: "Expected VectorValue, found \(value).")
    )
  }

  func unboxDocumentReference() throws -> DocumentReference {
    if case .reference(let ref) = value {
      if let preserved = passthroughRefs[ref] {
        return preserved
      }
      return DocumentReference(firestore: firestore, key: ref.key)
    }
    throw DecodingError.typeMismatch(
      DocumentReference.self,
      DecodingError.Context(codingPath: codingPath, debugDescription: "Expected DocumentReference, found \(value).")
    )
  }

  func decodeValue<T: Decodable>(_ type: T.Type) throws -> T {
    if type == Date.self {
      switch dateDecodingStrategy {
      case .timestamp:
        let ts = try unboxTimestamp()
        return ts.dateValue() as! T
      case .deferredToDate:
        return try Date(from: self) as! T
      case .secondsSince1970:
        let secs = try _FirestoreSingleValueDecodingContainer(decoder: self).decode(Double.self)
        return Date(timeIntervalSince1970: secs) as! T
      case .millisecondsSince1970:
        let ms = try _FirestoreSingleValueDecodingContainer(decoder: self).decode(Double.self)
        return Date(timeIntervalSince1970: ms / 1000.0) as! T
      case .iso8601:
        let str = try _FirestoreSingleValueDecodingContainer(decoder: self).decode(String.self)
        let fmt = ISO8601DateFormatter()
        guard let date = fmt.date(from: str) else {
          throw DecodingError.dataCorrupted(
            DecodingError.Context(codingPath: codingPath, debugDescription: "Invalid ISO8601 date string: \(str)")
          )
        }
        return date as! T
      case .formatted(let formatter):
        let str = try _FirestoreSingleValueDecodingContainer(decoder: self).decode(String.self)
        guard let date = formatter.date(from: str) else {
          throw DecodingError.dataCorrupted(
            DecodingError.Context(codingPath: codingPath, debugDescription: "Date string does not match formatter: \(str)")
          )
        }
        return date as! T
      case .custom(let closure):
        return try closure(self) as! T
      }
    }
    if type == Data.self {
      switch dataDecodingStrategy {
      case .blob:
        if case .bytes(let d) = value { return d as! T }
        throw DecodingError.typeMismatch(
          Data.self,
          DecodingError.Context(codingPath: codingPath, debugDescription: "Expected bytes Data, found \(value).")
        )
      case .deferredToData:
        return try Data(from: self) as! T
      case .base64:
        let str = try _FirestoreSingleValueDecodingContainer(decoder: self).decode(String.self)
        guard let d = Data(base64Encoded: str) else {
          throw DecodingError.dataCorrupted(
            DecodingError.Context(codingPath: codingPath, debugDescription: "Invalid base64 data string.")
          )
        }
        return d as! T
      case .custom(let closure):
        return try closure(self) as! T
      }
    }
    if type == URL.self {
      if case .string(let s) = value, let url = URL(string: s) { return url as! T }
      throw DecodingError.typeMismatch(
        URL.self,
        DecodingError.Context(codingPath: codingPath, debugDescription: "Expected URL string, found \(value).")
      )
    }
    if type == Timestamp.self {
      return try unboxTimestamp() as! T
    }
    if type == GeoPoint.self {
      return try unboxGeoPoint() as! T
    }
    if type == VectorValue.self {
      return try unboxVector() as! T
    }
    if type == DocumentReference.self {
      return try unboxDocumentReference() as! T
    }
    return try T(from: self)
  }

  func container<Key: CodingKey>(keyedBy type: Key.Type) throws -> KeyedDecodingContainer<Key> {
    guard case .map(let dict) = value else {
      throw DecodingError.typeMismatch(
        [String: Any].self,
        DecodingError.Context(codingPath: codingPath, debugDescription: "Expected map, found \(value).")
      )
    }
    return KeyedDecodingContainer(_FirestoreKeyedDecodingContainer<Key>(decoder: self, map: dict))
  }

  func unkeyedContainer() throws -> any UnkeyedDecodingContainer {
    guard case .array(let arr) = value else {
      throw DecodingError.typeMismatch(
        [Any].self,
        DecodingError.Context(codingPath: codingPath, debugDescription: "Expected array, found \(value).")
      )
    }
    return _FirestoreUnkeyedDecodingContainer(decoder: self, array: arr)
  }

  func singleValueContainer() throws -> any SingleValueDecodingContainer {
    _FirestoreSingleValueDecodingContainer(decoder: self)
  }
}

private struct _FirestoreKeyedDecodingContainer<Key: CodingKey>: KeyedDecodingContainerProtocol {
  let decoder: _FirestoreValueDecoder
  let map: [RawUTF8Key: FirestoreValue]

  var codingPath: [any CodingKey] { decoder.codingPath }

  var allKeys: [Key] {
    map.keys.compactMap { Key(stringValue: $0.rawValue) }
  }

  private func lookup(_ key: Key) -> FirestoreValue? {
    if let direct = map[RawUTF8Key(key.stringValue)] {
      return direct
    }
    if case .convertFromSnakeCase = decoder.keyDecodingStrategy {
      for (k, v) in map where Self.fromSnakeCase(k.rawValue) == key.stringValue {
        return v
      }
    }
    return nil
  }

  private static func fromSnakeCase(_ raw: String) -> String {
    let parts = raw.split(separator: "_", omittingEmptySubsequences: false)
    guard parts.count > 1 else { return raw }
    return parts.enumerated().map { idx, part in
      idx == 0 ? String(part) : part.capitalized
    }.joined()
  }

  private func childDecoder(forKey key: Key, required: Bool = true) throws -> _FirestoreValueDecoder {
    if let found = lookup(key) {
      return decoder.makeChild(value: found, codingPath: codingPath + [key], hasExplicitField: true)
    }
    if !required {
      return decoder.makeChild(value: .null, codingPath: codingPath + [key], hasExplicitField: false)
    }
    throw DecodingError.keyNotFound(
      key,
      DecodingError.Context(codingPath: codingPath, debugDescription: "No value associated with key \(key.stringValue).")
    )
  }

  func contains(_ key: Key) -> Bool {
    lookup(key) != nil
  }

  func decodeNil(forKey key: Key) throws -> Bool {
    guard let v = lookup(key) else { return true }
    return decoder.resolveServerTimestamp(v) == .null
  }

  func decode(_ type: Bool.Type, forKey key: Key) throws -> Bool {
    try _FirestoreSingleValueDecodingContainer(decoder: try childDecoder(forKey: key)).decode(type)
  }

  func decode(_ type: String.Type, forKey key: Key) throws -> String {
    try _FirestoreSingleValueDecodingContainer(decoder: try childDecoder(forKey: key)).decode(type)
  }

  func decode(_ type: Double.Type, forKey key: Key) throws -> Double {
    try _FirestoreSingleValueDecodingContainer(decoder: try childDecoder(forKey: key)).decode(type)
  }

  func decode(_ type: Float.Type, forKey key: Key) throws -> Float {
    try _FirestoreSingleValueDecodingContainer(decoder: try childDecoder(forKey: key)).decode(type)
  }

  func decode(_ type: Int.Type, forKey key: Key) throws -> Int {
    try _FirestoreSingleValueDecodingContainer(decoder: try childDecoder(forKey: key)).decode(type)
  }

  func decode(_ type: Int8.Type, forKey key: Key) throws -> Int8 {
    try _FirestoreSingleValueDecodingContainer(decoder: try childDecoder(forKey: key)).decode(type)
  }

  func decode(_ type: Int16.Type, forKey key: Key) throws -> Int16 {
    try _FirestoreSingleValueDecodingContainer(decoder: try childDecoder(forKey: key)).decode(type)
  }

  func decode(_ type: Int32.Type, forKey key: Key) throws -> Int32 {
    try _FirestoreSingleValueDecodingContainer(decoder: try childDecoder(forKey: key)).decode(type)
  }

  func decode(_ type: Int64.Type, forKey key: Key) throws -> Int64 {
    try _FirestoreSingleValueDecodingContainer(decoder: try childDecoder(forKey: key)).decode(type)
  }

  func decode(_ type: UInt.Type, forKey key: Key) throws -> UInt {
    try _FirestoreSingleValueDecodingContainer(decoder: try childDecoder(forKey: key)).decode(type)
  }

  func decode(_ type: UInt8.Type, forKey key: Key) throws -> UInt8 {
    try _FirestoreSingleValueDecodingContainer(decoder: try childDecoder(forKey: key)).decode(type)
  }

  func decode(_ type: UInt16.Type, forKey key: Key) throws -> UInt16 {
    try _FirestoreSingleValueDecodingContainer(decoder: try childDecoder(forKey: key)).decode(type)
  }

  func decode(_ type: UInt32.Type, forKey key: Key) throws -> UInt32 {
    try _FirestoreSingleValueDecodingContainer(decoder: try childDecoder(forKey: key)).decode(type)
  }

  func decode(_ type: UInt64.Type, forKey key: Key) throws -> UInt64 {
    try _FirestoreSingleValueDecodingContainer(decoder: try childDecoder(forKey: key)).decode(type)
  }

  func decode<T: Decodable>(_ type: T.Type, forKey key: Key) throws -> T {
    if type is any DocumentIDMarker.Type {
      let c = try childDecoder(forKey: key, required: false)
      return try c.decodeValue(type)
    }
    let c = try childDecoder(forKey: key)
    return try c.decodeValue(type)
  }

  func decodeIfPresent<T: Decodable>(_ type: T.Type, forKey key: Key) throws -> T? {
    if type is any DocumentIDMarker.Type {
      let c = try childDecoder(forKey: key, required: false)
      return try c.decodeValue(type)
    }
    guard let found = lookup(key) else { return nil }
    if decoder.resolveServerTimestamp(found) == .null { return nil }
    let c = try childDecoder(forKey: key)
    return try c.decodeValue(type)
  }

  func nestedContainer<NestedKey: CodingKey>(
    keyedBy type: NestedKey.Type,
    forKey key: Key
  ) throws -> KeyedDecodingContainer<NestedKey> {
    try childDecoder(forKey: key).container(keyedBy: type)
  }

  func nestedUnkeyedContainer(forKey key: Key) throws -> any UnkeyedDecodingContainer {
    try childDecoder(forKey: key).unkeyedContainer()
  }

  func superDecoder() throws -> any Swift.Decoder {
    let superKey = _StringCodingKey(stringValue: "super")
    if let found = map[RawUTF8Key("super")] {
      return decoder.makeChild(value: found, codingPath: codingPath + [superKey], hasExplicitField: true)
    }
    return decoder.makeChild(value: .null, codingPath: codingPath + [superKey], hasExplicitField: false)
  }

  func superDecoder(forKey key: Key) throws -> any Swift.Decoder {
    try childDecoder(forKey: key)
  }
}

private struct _FirestoreUnkeyedDecodingContainer: UnkeyedDecodingContainer {
  let decoder: _FirestoreValueDecoder
  let array: [FirestoreValue]
  var currentIndex: Int = 0

  var codingPath: [any CodingKey] { decoder.codingPath }
  var count: Int? { array.count }
  var isAtEnd: Bool { currentIndex >= array.count }

  private mutating func nextChild() throws -> _FirestoreValueDecoder {
    guard !isAtEnd else {
      throw DecodingError.valueNotFound(
        Any.self,
        DecodingError.Context(codingPath: codingPath, debugDescription: "Unkeyed container is at end.")
      )
    }
    let idx = currentIndex
    currentIndex += 1
    return decoder.makeChild(
      value: array[idx],
      codingPath: codingPath + [_StringCodingKey(intValue: idx)],
      hasExplicitField: true
    )
  }

  mutating func decodeNil() throws -> Bool {
    guard !isAtEnd else { return true }
    if decoder.resolveServerTimestamp(array[currentIndex]) == .null {
      currentIndex += 1
      return true
    }
    return false
  }

  mutating func decode(_ type: Bool.Type) throws -> Bool {
    try _FirestoreSingleValueDecodingContainer(decoder: try nextChild()).decode(type)
  }
  mutating func decode(_ type: String.Type) throws -> String {
    try _FirestoreSingleValueDecodingContainer(decoder: try nextChild()).decode(type)
  }
  mutating func decode(_ type: Double.Type) throws -> Double {
    try _FirestoreSingleValueDecodingContainer(decoder: try nextChild()).decode(type)
  }
  mutating func decode(_ type: Float.Type) throws -> Float {
    try _FirestoreSingleValueDecodingContainer(decoder: try nextChild()).decode(type)
  }
  mutating func decode(_ type: Int.Type) throws -> Int {
    try _FirestoreSingleValueDecodingContainer(decoder: try nextChild()).decode(type)
  }
  mutating func decode(_ type: Int8.Type) throws -> Int8 {
    try _FirestoreSingleValueDecodingContainer(decoder: try nextChild()).decode(type)
  }
  mutating func decode(_ type: Int16.Type) throws -> Int16 {
    try _FirestoreSingleValueDecodingContainer(decoder: try nextChild()).decode(type)
  }
  mutating func decode(_ type: Int32.Type) throws -> Int32 {
    try _FirestoreSingleValueDecodingContainer(decoder: try nextChild()).decode(type)
  }
  mutating func decode(_ type: Int64.Type) throws -> Int64 {
    try _FirestoreSingleValueDecodingContainer(decoder: try nextChild()).decode(type)
  }
  mutating func decode(_ type: UInt.Type) throws -> UInt {
    try _FirestoreSingleValueDecodingContainer(decoder: try nextChild()).decode(type)
  }
  mutating func decode(_ type: UInt8.Type) throws -> UInt8 {
    try _FirestoreSingleValueDecodingContainer(decoder: try nextChild()).decode(type)
  }
  mutating func decode(_ type: UInt16.Type) throws -> UInt16 {
    try _FirestoreSingleValueDecodingContainer(decoder: try nextChild()).decode(type)
  }
  mutating func decode(_ type: UInt32.Type) throws -> UInt32 {
    try _FirestoreSingleValueDecodingContainer(decoder: try nextChild()).decode(type)
  }
  mutating func decode(_ type: UInt64.Type) throws -> UInt64 {
    try _FirestoreSingleValueDecodingContainer(decoder: try nextChild()).decode(type)
  }

  mutating func decode<T: Decodable>(_ type: T.Type) throws -> T {
    try nextChild().decodeValue(type)
  }

  mutating func nestedContainer<NestedKey: CodingKey>(
    keyedBy type: NestedKey.Type
  ) throws -> KeyedDecodingContainer<NestedKey> {
    try nextChild().container(keyedBy: type)
  }

  mutating func nestedUnkeyedContainer() throws -> any UnkeyedDecodingContainer {
    try nextChild().unkeyedContainer()
  }

  mutating func superDecoder() throws -> any Swift.Decoder {
    try nextChild()
  }
}

private struct _FirestoreSingleValueDecodingContainer: SingleValueDecodingContainer {
  let decoder: _FirestoreValueDecoder
  var codingPath: [any CodingKey] { decoder.codingPath }

  func decodeNil() -> Bool {
    decoder.resolveServerTimestamp(decoder.value) == .null
  }

  func decode(_ type: Bool.Type) throws -> Bool {
    if case .boolean(let b) = decoder.value { return b }
    throw DecodingError.typeMismatch(type, .init(codingPath: codingPath, debugDescription: "Expected Bool."))
  }

  func decode(_ type: String.Type) throws -> String {
    if case .string(let s) = decoder.value { return s }
    throw DecodingError.typeMismatch(type, .init(codingPath: codingPath, debugDescription: "Expected String."))
  }

  func decode(_ type: Double.Type) throws -> Double {
    switch decoder.value {
    case .double(let d): return d
    case .integer(let i): return Double(i)
    default:
      throw DecodingError.typeMismatch(type, .init(codingPath: codingPath, debugDescription: "Expected Double."))
    }
  }

  func decode(_ type: Float.Type) throws -> Float {
    Float(try decode(Double.self))
  }

  private func decodeExactInteger<T: FixedWidthInteger>(_ type: T.Type) throws -> T {
    switch decoder.value {
    case .integer(let i):
      guard let exact = T(exactly: i) else {
        throw DecodingError.dataCorrupted(
          .init(codingPath: codingPath, debugDescription: "Integer value \(i) does not fit in \(type).")
        )
      }
      return exact
    case .double(let d):
      guard d.isFinite, d.rounded() == d, let exact = T(exactly: d) else {
        throw DecodingError.typeMismatch(
          type,
          .init(codingPath: codingPath, debugDescription: "Double value \(d) cannot be represented exactly as \(type).")
        )
      }
      return exact
    default:
      throw DecodingError.typeMismatch(type, .init(codingPath: codingPath, debugDescription: "Expected \(type)."))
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

