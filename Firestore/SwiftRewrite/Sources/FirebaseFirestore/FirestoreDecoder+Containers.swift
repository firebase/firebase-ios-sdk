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
