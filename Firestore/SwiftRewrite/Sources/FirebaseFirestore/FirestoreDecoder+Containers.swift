internal import FirestoreCore
import Foundation

// MARK: - Firestore Decoder Containers

struct _FirestoreKeyedDecodingContainer<Key: CodingKey>: KeyedDecodingContainerProtocol {
  let decoder: _FirestoreValueDecoder
  let map: [RawUTF8Key: FirestoreValue]

  var codingPath: [any CodingKey] { decoder.codingPath }

  init(decoder: _FirestoreValueDecoder, map: [RawUTF8Key: FirestoreValue]) {
    self.decoder = decoder
    switch decoder.keyDecodingStrategy {
    case .useDefaultKeys:
      self.map = map
    case .convertFromSnakeCase:
      var converted: [RawUTF8Key: FirestoreValue] = [:]
      converted.reserveCapacity(map.count)
      for (k, v) in map {
        let camelKey = RawUTF8Key(Self.fromSnakeCase(k.rawValue))
        if converted[camelKey] == nil {
          converted[camelKey] = v
        }
      }
      self.map = converted
    case let .custom(converter):
      var converted: [RawUTF8Key: FirestoreValue] = [:]
      converted.reserveCapacity(map.count)
      for (k, v) in map {
        let rawKey = _StringCodingKey(stringValue: k.rawValue)
        let customKey = converter(decoder.codingPath + [rawKey])
        let mappedKey = RawUTF8Key(customKey.stringValue)
        if converted[mappedKey] == nil {
          converted[mappedKey] = v
        }
      }
      self.map = converted
    @unknown default:
      self.map = map
    }
  }

  var allKeys: [Key] {
    map.keys.compactMap { Key(stringValue: $0.rawValue) }
  }

  private func lookup(_ key: Key) -> FirestoreValue? {
    map[RawUTF8Key(key.stringValue)]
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
      return decoder.makeChild(value: found, codingPath: codingPath + [key])
    }
    if !required {
      return decoder.makeChild(value: .null, codingPath: codingPath + [key])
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
    guard let v = lookup(key) else {
      throw DecodingError.keyNotFound(
        key,
        DecodingError.Context(
          codingPath: codingPath,
          debugDescription: "No value associated with key \(key.stringValue)."
        )
      )
    }
    return decoder.resolveServerTimestamp(v) == .null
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
    if let found = map[RawUTF8Key("super")] {
      return decoder.makeChild(value: found, codingPath: codingPath + [superKey])
    }
    return decoder.makeChild(value: .null, codingPath: codingPath + [superKey])
  }

  func superDecoder(forKey key: Key) throws -> any Swift.Decoder {
    try childDecoder(forKey: key, required: false)
  }
}

struct _FirestoreUnkeyedDecodingContainer: UnkeyedDecodingContainer {
  let decoder: _FirestoreValueDecoder
  let array: [FirestoreValue]
  var currentIndex: Int = 0

  var codingPath: [any CodingKey] { decoder.codingPath }
  var count: Int? { array.count }
  var isAtEnd: Bool { currentIndex >= array.count }

  private func peekChild() throws -> _FirestoreValueDecoder {
    guard !isAtEnd else {
      throw DecodingError.valueNotFound(
        Any.self,
        DecodingError.Context(
          codingPath: codingPath,
          debugDescription: "Unkeyed container is at end."
        )
      )
    }
    return decoder.makeChild(
      value: array[currentIndex],
      codingPath: codingPath + [_StringCodingKey(intValue: currentIndex)]
    )
  }

  mutating func decodeNil() throws -> Bool {
    guard !isAtEnd else {
      throw DecodingError.valueNotFound(
        Any?.self,
        DecodingError.Context(
          codingPath: codingPath,
          debugDescription: "Unkeyed container is at end."
        )
      )
    }
    if decoder.resolveServerTimestamp(array[currentIndex]) == .null {
      currentIndex += 1
      return true
    }
    return false
  }

  private mutating func decodeElement<T>(_ body: (_FirestoreValueDecoder) throws -> T) throws -> T {
    let child = try peekChild()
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
    try decodeElement { try $0.container(keyedBy: type) }
  }

  mutating func nestedUnkeyedContainer() throws -> any UnkeyedDecodingContainer {
    try decodeElement { try $0.unkeyedContainer() }
  }

  mutating func superDecoder() throws -> any Swift.Decoder {
    try decodeElement { $0 }
  }
}

struct _FirestoreSingleValueDecodingContainer: SingleValueDecodingContainer {
  let decoder: _FirestoreValueDecoder
  var codingPath: [any CodingKey] { decoder.codingPath }

  func decodeNil() -> Bool {
    decoder.value == .null
  }

  func decode(_ type: Bool.Type) throws -> Bool {
    if case .null = decoder.value { throw decoder.valueNotFoundError(type) }
    if case let .boolean(b) = decoder.value { return b }
    throw DecodingError.typeMismatch(
      type,
      .init(codingPath: codingPath, debugDescription: "Expected Bool.")
    )
  }

  func decode(_ type: String.Type) throws -> String {
    if case .null = decoder.value { throw decoder.valueNotFoundError(type) }
    if case let .string(s) = decoder.value { return s }
    throw DecodingError.typeMismatch(
      type,
      .init(codingPath: codingPath, debugDescription: "Expected String.")
    )
  }

  func decode(_ type: Double.Type) throws -> Double {
    switch decoder.value {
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
    switch decoder.value {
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
    switch decoder.value {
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
