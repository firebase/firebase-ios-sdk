internal import FirestoreCore
import Foundation

// MARK: - Thread-Safe Shared ISO8601 Date Formatter

/// Lock-protected wrapper around a single reusable `ISO8601DateFormatter` instance.
// SAFETY: All reads and writes to `formatter` are serialized by `lock`.
final class FirestoreISO8601Formatter: @unchecked Sendable {
  static let shared = FirestoreISO8601Formatter()

  private let lock = NSLock()
  private let formatter: ISO8601DateFormatter

  private init() {
    let fmt = ISO8601DateFormatter()
    formatter = fmt
  }

  func string(from date: Date) -> String {
    lock.lock()
    defer { lock.unlock() }
    return formatter.string(from: date)
  }

  func date(from string: String) -> Date? {
    lock.lock()
    defer { lock.unlock() }
    return formatter.date(from: string)
  }
}

// MARK: - Encode State & Dictionary Marker

final class _FirestoreEncodeState {
  let databaseID: DatabaseID
  let allowDelete: Bool
  let collectMask: Bool
  let passthroughMode: Bool
  let keyEncodingStrategy: JSONEncoder.KeyEncodingStrategy
  let dateEncodingStrategy: Firestore.Encoder.DateEncodingStrategy
  let dataEncodingStrategy: Firestore.Encoder.DataEncodingStrategy
  let nonConformingFloatEncodingStrategy: Firestore.Encoder.NonConformingFloatEncodingStrategy
  var mask: Set<FirestoreCore.FieldPath> = []
  var transforms: [FieldTransform] = []
  var deferredError: (any Error)?

  init(databaseID: DatabaseID,
       allowDelete: Bool,
       collectMask: Bool,
       passthroughMode: Bool,
       keyEncodingStrategy: JSONEncoder.KeyEncodingStrategy,
       dateEncodingStrategy: Firestore.Encoder.DateEncodingStrategy = .timestamp,
       dataEncodingStrategy: Firestore.Encoder.DataEncodingStrategy = .blob,
       nonConformingFloatEncodingStrategy: Firestore.Encoder.NonConformingFloatEncodingStrategy =
         .throw) {
    self.databaseID = databaseID
    self.allowDelete = allowDelete
    self.collectMask = collectMask
    self.passthroughMode = passthroughMode
    self.keyEncodingStrategy = keyEncodingStrategy
    self.dateEncodingStrategy = dateEncodingStrategy
    self.dataEncodingStrategy = dataEncodingStrategy
    self.nonConformingFloatEncodingStrategy = nonConformingFloatEncodingStrategy
  }

  func recordError(_ error: any Error) {
    if deferredError == nil {
      deferredError = error
    }
  }

  func convertKey(_ key: any CodingKey, codingPath: [any CodingKey]) -> String {
    switch keyEncodingStrategy {
    case .useDefaultKeys:
      return key.stringValue
    case .convertToSnakeCase:
      return Self.toSnakeCase(key.stringValue)
    case let .custom(converter):
      return converter(codingPath + [key]).stringValue
    @unknown default:
      return key.stringValue
    }
  }

  static func toSnakeCase(_ stringKey: String) -> String {
    guard !stringKey.isEmpty else { return stringKey }
    guard let firstNonUnderscore = stringKey.firstIndex(where: { $0 != "_" }) else {
      return stringKey
    }
    var lastNonUnderscore = stringKey.index(before: stringKey.endIndex)
    while lastNonUnderscore > firstNonUnderscore && stringKey[lastNonUnderscore] == "_" {
      stringKey.formIndex(before: &lastNonUnderscore)
    }
    let leading = stringKey[stringKey.startIndex ..< firstNonUnderscore]
    let body = String(stringKey[firstNonUnderscore ... lastNonUnderscore])
    let trailing = stringKey[stringKey.index(after: lastNonUnderscore) ..< stringKey.endIndex]

    var words: [Range<String.Index>] = []
    var wordStart = body.startIndex
    var searchRange = wordStart ..< body.endIndex

    while let upperRange = body.rangeOfCharacter(
      from: CharacterSet.uppercaseLetters,
      options: [],
      range: searchRange
    ) {
      if upperRange.lowerBound > wordStart {
        words.append(wordStart ..< upperRange.lowerBound)
      }
      searchRange = upperRange.lowerBound ..< body.endIndex
      guard let lowerRange = body.rangeOfCharacter(
        from: CharacterSet.lowercaseLetters,
        options: [],
        range: searchRange
      ) else {
        wordStart = upperRange.lowerBound
        break
      }
      let nextAfterUpper = body.index(after: upperRange.lowerBound)
      if lowerRange.lowerBound == nextAfterUpper {
        wordStart = upperRange.lowerBound
      } else {
        let beforeLower = body.index(before: lowerRange.lowerBound)
        if beforeLower > upperRange.lowerBound {
          words.append(upperRange.lowerBound ..< beforeLower)
        }
        wordStart = beforeLower
      }
      searchRange = lowerRange.upperBound ..< body.endIndex
    }
    words.append(wordStart ..< body.endIndex)
    let converted = words.map { body[$0].lowercased() }.joined(separator: "_")
    return String(leading) + converted + String(trailing)
  }
}

protocol _FirestoreStringDictionaryEncodableMarker {
  func encodePreservingKeys(to encoder: _FirestoreValueEncoder) throws
}

extension Dictionary: _FirestoreStringDictionaryEncodableMarker
  where Key == String, Value: Encodable {
  func encodePreservingKeys(to encoder: _FirestoreValueEncoder) throws {
    let mapBox = encoder.ensureMapBox()
    for (rawKey, val) in self {
      let childSegments = encoder.fieldPathSegments + [rawKey]
      if !encoder.state.passthroughMode {
        try UserDataConverter.validateFieldName(rawKey, path: childSegments)
      }
      if val is any DocumentIDIgnoredOnEncode {
        continue
      }
      let childKey = _StringCodingKey(stringValue: rawKey)
      let childEnc = _FirestoreValueEncoder(
        state: encoder.state,
        codingPath: encoder.codingPath + [childKey],
        fieldPathSegments: childSegments,
        userInfo: encoder.userInfo,
        inArray: encoder.inArray,
        isDirectArrayElement: false
      )
      mapBox.entries[RawUTF8Key(rawKey)] = childEnc
      try childEnc.encodeValue(val)
    }
  }
}

// MARK: - Firestore Encoder Coding Key & Containers

struct _StringCodingKey: CodingKey {
  var stringValue: String
  var intValue: Int?

  init(stringValue: String) {
    self.stringValue = stringValue
    intValue = nil
  }

  init(intValue: Int) {
    stringValue = String(intValue)
    self.intValue = intValue
  }
}

struct _FirestoreKeyedEncodingContainer<Key: CodingKey>: KeyedEncodingContainerProtocol {
  let encoder: _FirestoreValueEncoder
  let mapBox: _FirestoreValueEncoder._MapBox

  var codingPath: [any CodingKey] { encoder.codingPath }

  private func wireKey(for key: any CodingKey) -> String {
    encoder.state.convertKey(key, codingPath: codingPath)
  }

  private func validateWireKeyThrowing(_ keyStr: String, childSegments: [String]) throws {
    guard !encoder.state.passthroughMode else { return }
    try UserDataConverter.validateFieldName(keyStr, path: childSegments)
  }

  private func validateWireKeyRecording(_ keyStr: String, childSegments: [String]) {
    guard !encoder.state.passthroughMode else { return }
    do {
      try UserDataConverter.validateFieldName(keyStr, path: childSegments)
    } catch {
      encoder.state.recordError(error)
    }
  }

  private func child(forKey key: any CodingKey) throws -> _FirestoreValueEncoder {
    let keyStr = wireKey(for: key)
    let childSegments = encoder.fieldPathSegments + [keyStr]
    try validateWireKeyThrowing(keyStr, childSegments: childSegments)
    let childEnc = _FirestoreValueEncoder(
      state: encoder.state,
      codingPath: codingPath + [key],
      fieldPathSegments: childSegments,
      userInfo: encoder.userInfo,
      inArray: encoder.inArray,
      isDirectArrayElement: false
    )
    mapBox.entries[RawUTF8Key(keyStr)] = childEnc
    return childEnc
  }

  private func childNonThrowing(forKey key: any CodingKey,
                                reuseIfMatches predicate: (_FirestoreValueEncoder) -> Bool)
    -> _FirestoreValueEncoder {
    let keyStr = wireKey(for: key)
    let rawKey = RawUTF8Key(keyStr)
    if let existing = mapBox.entries[rawKey], predicate(existing) {
      return existing
    }
    let childSegments = encoder.fieldPathSegments + [keyStr]
    validateWireKeyRecording(keyStr, childSegments: childSegments)
    let childEnc = _FirestoreValueEncoder(
      state: encoder.state,
      codingPath: codingPath + [key],
      fieldPathSegments: childSegments,
      userInfo: encoder.userInfo,
      inArray: encoder.inArray,
      isDirectArrayElement: false
    )
    mapBox.entries[rawKey] = childEnc
    return childEnc
  }

  mutating func encodeNil(forKey key: Key) throws {
    try child(forKey: key).box(.null)
  }

  mutating func encode(_ value: Bool, forKey key: Key) throws {
    try child(forKey: key).box(.boolean(value))
  }

  mutating func encode(_ value: String, forKey key: Key) throws {
    try child(forKey: key).box(.string(value))
  }

  mutating func encode(_ value: Double, forKey key: Key) throws {
    try child(forKey: key).boxDouble(value)
  }

  mutating func encode(_ value: Float, forKey key: Key) throws {
    try child(forKey: key).boxFloat(value)
  }

  mutating func encode(_ value: Int, forKey key: Key) throws {
    try child(forKey: key).box(.integer(Int64(value)))
  }

  mutating func encode(_ value: Int8, forKey key: Key) throws {
    try child(forKey: key).box(.integer(Int64(value)))
  }

  mutating func encode(_ value: Int16, forKey key: Key) throws {
    try child(forKey: key).box(.integer(Int64(value)))
  }

  mutating func encode(_ value: Int32, forKey key: Key) throws {
    try child(forKey: key).box(.integer(Int64(value)))
  }

  mutating func encode(_ value: Int64, forKey key: Key) throws {
    try child(forKey: key).box(.integer(value))
  }

  mutating func encode(_ value: UInt, forKey key: Key) throws {
    guard let i = Int64(exactly: value) else {
      throw EncodingError.invalidValue(
        value,
        EncodingError.Context(
          codingPath: codingPath + [key],
          debugDescription: "UInt exceeds Int64.max."
        )
      )
    }
    try child(forKey: key).box(.integer(i))
  }

  mutating func encode(_ value: UInt8, forKey key: Key) throws {
    try child(forKey: key).box(.integer(Int64(value)))
  }

  mutating func encode(_ value: UInt16, forKey key: Key) throws {
    try child(forKey: key).box(.integer(Int64(value)))
  }

  mutating func encode(_ value: UInt32, forKey key: Key) throws {
    try child(forKey: key).box(.integer(Int64(value)))
  }

  mutating func encode(_ value: UInt64, forKey key: Key) throws {
    guard let i = Int64(exactly: value) else {
      throw EncodingError.invalidValue(
        value,
        EncodingError.Context(
          codingPath: codingPath + [key],
          debugDescription: "UInt64 exceeds Int64.max."
        )
      )
    }
    try child(forKey: key).box(.integer(i))
  }

  mutating func encode<T: Encodable>(_ value: T, forKey key: Key) throws {
    if value is any DocumentIDIgnoredOnEncode {
      return
    }
    let c = try child(forKey: key)
    try c.encodeValue(value)
  }

  mutating func nestedContainer<NestedKey: CodingKey>(keyedBy keyType: NestedKey.Type,
                                                      forKey key: Key)
    -> KeyedEncodingContainer<NestedKey> {
    childNonThrowing(forKey: key, reuseIfMatches: \.isMapOrEmpty).container(keyedBy: keyType)
  }

  mutating func nestedUnkeyedContainer(forKey key: Key) -> any UnkeyedEncodingContainer {
    childNonThrowing(forKey: key, reuseIfMatches: \.isArrayOrEmpty).unkeyedContainer()
  }

  mutating func superEncoder() -> any Swift.Encoder {
    let superKey = _StringCodingKey(stringValue: "super")
    return childNonThrowing(forKey: superKey, reuseIfMatches: { _ in false })
  }

  mutating func superEncoder(forKey key: Key) -> any Swift.Encoder {
    childNonThrowing(forKey: key, reuseIfMatches: { _ in false })
  }
}

struct _FirestoreUnkeyedEncodingContainer: UnkeyedEncodingContainer {
  let encoder: _FirestoreValueEncoder
  let arrayBox: _FirestoreValueEncoder._ArrayBox

  var codingPath: [any CodingKey] { encoder.codingPath }
  var count: Int { arrayBox.items.count }

  private mutating func nextChild() -> _FirestoreValueEncoder {
    let idx = count
    let c = _FirestoreValueEncoder(
      state: encoder.state,
      codingPath: codingPath + [_StringCodingKey(intValue: idx)],
      fieldPathSegments: encoder.fieldPathSegments,
      userInfo: encoder.userInfo,
      inArray: true,
      isDirectArrayElement: true
    )
    arrayBox.items.append(c)
    return c
  }

  mutating func encodeNil() throws { nextChild().box(.null) }
  mutating func encode(_ value: Bool) throws { nextChild().box(.boolean(value)) }
  mutating func encode(_ value: String) throws { nextChild().box(.string(value)) }
  mutating func encode(_ value: Double) throws { try nextChild().boxDouble(value) }
  mutating func encode(_ value: Float) throws { try nextChild().boxFloat(value) }
  mutating func encode(_ value: Int) throws { nextChild().box(.integer(Int64(value))) }
  mutating func encode(_ value: Int8) throws { nextChild().box(.integer(Int64(value))) }
  mutating func encode(_ value: Int16) throws { nextChild().box(.integer(Int64(value))) }
  mutating func encode(_ value: Int32) throws { nextChild().box(.integer(Int64(value))) }
  mutating func encode(_ value: Int64) throws { nextChild().box(.integer(value)) }

  mutating func encode(_ value: UInt) throws {
    guard let i = Int64(exactly: value) else {
      throw EncodingError.invalidValue(
        value,
        EncodingError.Context(
          codingPath: codingPath + [_StringCodingKey(intValue: count)],
          debugDescription: "UInt exceeds Int64.max."
        )
      )
    }
    nextChild().box(.integer(i))
  }

  mutating func encode(_ value: UInt8) throws { nextChild().box(.integer(Int64(value))) }
  mutating func encode(_ value: UInt16) throws { nextChild().box(.integer(Int64(value))) }
  mutating func encode(_ value: UInt32) throws { nextChild().box(.integer(Int64(value))) }

  mutating func encode(_ value: UInt64) throws {
    guard let i = Int64(exactly: value) else {
      throw EncodingError.invalidValue(
        value,
        EncodingError.Context(
          codingPath: codingPath + [_StringCodingKey(intValue: count)],
          debugDescription: "UInt64 exceeds Int64.max."
        )
      )
    }
    nextChild().box(.integer(i))
  }

  mutating func encode<T: Encodable>(_ value: T) throws {
    let c = nextChild()
    try c.encodeValue(value)
  }

  mutating func nestedContainer<NestedKey: CodingKey>(keyedBy keyType: NestedKey
    .Type) -> KeyedEncodingContainer<NestedKey> {
    nextChild().container(keyedBy: keyType)
  }

  mutating func nestedUnkeyedContainer() -> any UnkeyedEncodingContainer {
    nextChild().unkeyedContainer()
  }

  mutating func superEncoder() -> any Swift.Encoder {
    nextChild()
  }
}

struct _FirestoreSingleValueEncodingContainer: SingleValueEncodingContainer {
  let encoder: _FirestoreValueEncoder
  var codingPath: [any CodingKey] { encoder.codingPath }

  mutating func encodeNil() throws { encoder.box(.null) }
  mutating func encode(_ value: Bool) throws { encoder.box(.boolean(value)) }
  mutating func encode(_ value: String) throws { encoder.box(.string(value)) }
  mutating func encode(_ value: Double) throws { try encoder.boxDouble(value) }
  mutating func encode(_ value: Float) throws { try encoder.boxFloat(value) }
  mutating func encode(_ value: Int) throws { encoder.box(.integer(Int64(value))) }
  mutating func encode(_ value: Int8) throws { encoder.box(.integer(Int64(value))) }
  mutating func encode(_ value: Int16) throws { encoder.box(.integer(Int64(value))) }
  mutating func encode(_ value: Int32) throws { encoder.box(.integer(Int64(value))) }
  mutating func encode(_ value: Int64) throws { encoder.box(.integer(value)) }

  mutating func encode(_ value: UInt) throws {
    guard let i = Int64(exactly: value) else {
      throw EncodingError.invalidValue(
        value,
        EncodingError.Context(codingPath: codingPath, debugDescription: "UInt exceeds Int64.max.")
      )
    }
    encoder.box(.integer(i))
  }

  mutating func encode(_ value: UInt8) throws { encoder.box(.integer(Int64(value))) }
  mutating func encode(_ value: UInt16) throws { encoder.box(.integer(Int64(value))) }
  mutating func encode(_ value: UInt32) throws { encoder.box(.integer(Int64(value))) }

  mutating func encode(_ value: UInt64) throws {
    guard let i = Int64(exactly: value) else {
      throw EncodingError.invalidValue(
        value,
        EncodingError.Context(
          codingPath: codingPath,
          debugDescription: "UInt64 exceeds Int64.max."
        )
      )
    }
    encoder.box(.integer(i))
  }

  mutating func encode<T: Encodable>(_ value: T) throws {
    try encoder.encodeValue(value)
  }
}
