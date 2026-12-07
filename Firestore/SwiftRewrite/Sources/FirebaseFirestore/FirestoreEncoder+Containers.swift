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
  var activeEncodeDepth = 0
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

  func makeDepthExceededError(_ value: Any, codingPath: [any CodingKey]) -> EncodingError {
    EncodingError.invalidValue(
      value,
      EncodingError.Context(
        codingPath: codingPath,
        debugDescription: "Invalid data. Nested data exceeded maximum depth of "
          + "\(UserDataConverter.maxNestingDepth)."
      )
    )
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
    let nextDepth = encoder.depth + 1
    for (rawKey, val) in self {
      if val is any DocumentIDIgnoredOnEncode {
        continue
      }
      let childSegments = encoder.fieldPathSegments + [rawKey]
      if !encoder.state.passthroughMode {
        try UserDataConverter.validateFieldName(rawKey, path: childSegments)
      }
      let childKey = _StringCodingKey(stringValue: rawKey)
      let childPath = encoder.codingPath + [childKey]
      guard nextDepth <= UserDataConverter.maxNestingDepth else {
        throw encoder.state.makeDepthExceededError(val, codingPath: childPath)
      }
      let childEnc = _FirestoreValueEncoder(
        state: encoder.state,
        codingPath: childPath,
        fieldPathSegments: childSegments,
        userInfo: encoder.userInfo,
        inArray: encoder.inArray,
        isDirectArrayElement: false,
        depth: nextDepth
      )
      try childEnc.encodeValue(val)
      mapBox.entries[RawUTF8Key(rawKey)] = childEnc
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

  private func makeChild(forKey key: any CodingKey) throws
    -> (rawKey: RawUTF8Key, child: _FirestoreValueEncoder) {
    let keyStr = wireKey(for: key)
    let childSegments = encoder.fieldPathSegments + [keyStr]
    try validateWireKeyThrowing(keyStr, childSegments: childSegments)
    let nextDepth = encoder.depth + 1
    let childPath = codingPath + [key]
    guard nextDepth <= UserDataConverter.maxNestingDepth else {
      throw encoder.state.makeDepthExceededError(keyStr, codingPath: childPath)
    }
    let childEnc = _FirestoreValueEncoder(
      state: encoder.state,
      codingPath: childPath,
      fieldPathSegments: childSegments,
      userInfo: encoder.userInfo,
      inArray: encoder.inArray,
      isDirectArrayElement: false,
      depth: nextDepth
    )
    return (RawUTF8Key(keyStr), childEnc)
  }

  private func child(forKey key: any CodingKey) throws -> _FirestoreValueEncoder {
    let (rawKey, childEnc) = try makeChild(forKey: key)
    mapBox.entries[rawKey] = childEnc
    return childEnc
  }

  private func childNonThrowing(forKey key: any CodingKey,
                                reuseIfMatches predicate: (_FirestoreValueEncoder) -> Bool,
                                defaultToEmptyMapIfUnused: Bool = false)
    -> _FirestoreValueEncoder {
    let keyStr = wireKey(for: key)
    let rawKey = RawUTF8Key(keyStr)
    if let existing = mapBox.entries[rawKey], predicate(existing) {
      return existing
    }
    let childSegments = encoder.fieldPathSegments + [keyStr]
    validateWireKeyRecording(keyStr, childSegments: childSegments)
    let nextDepth = encoder.depth + 1
    let childPath = codingPath + [key]
    let childEnc = _FirestoreValueEncoder(
      state: encoder.state,
      codingPath: childPath,
      fieldPathSegments: childSegments,
      userInfo: encoder.userInfo,
      inArray: encoder.inArray,
      isDirectArrayElement: false,
      depth: nextDepth,
      defaultToEmptyMapIfUnused: defaultToEmptyMapIfUnused
    )
    if nextDepth > UserDataConverter.maxNestingDepth {
      encoder.state.recordError(
        encoder.state.makeDepthExceededError(keyStr, codingPath: childPath)
      )
      return childEnc
    }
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
    let (rawKey, childEnc) = try makeChild(forKey: key)
    try childEnc.boxDouble(value)
    mapBox.entries[rawKey] = childEnc
  }

  mutating func encode(_ value: Float, forKey key: Key) throws {
    let (rawKey, childEnc) = try makeChild(forKey: key)
    try childEnc.boxFloat(value)
    mapBox.entries[rawKey] = childEnc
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
    let (rawKey, childEnc) = try makeChild(forKey: key)
    try childEnc.encodeValue(value)
    mapBox.entries[rawKey] = childEnc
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
    return childNonThrowing(
      forKey: superKey,
      reuseIfMatches: { _ in false },
      defaultToEmptyMapIfUnused: true
    )
  }

  mutating func superEncoder(forKey key: Key) -> any Swift.Encoder {
    childNonThrowing(
      forKey: key,
      reuseIfMatches: { _ in false },
      defaultToEmptyMapIfUnused: true
    )
  }
}

struct _FirestoreUnkeyedEncodingContainer: UnkeyedEncodingContainer {
  let encoder: _FirestoreValueEncoder
  let arrayBox: _FirestoreValueEncoder._ArrayBox

  var codingPath: [any CodingKey] { encoder.codingPath }
  var count: Int { arrayBox.items.count }

  private func makeChild(defaultToEmptyMapIfUnused: Bool = false) -> _FirestoreValueEncoder {
    let idx = count
    return _FirestoreValueEncoder(
      state: encoder.state,
      codingPath: codingPath + [_StringCodingKey(intValue: idx)],
      fieldPathSegments: encoder.fieldPathSegments,
      userInfo: encoder.userInfo,
      inArray: true,
      isDirectArrayElement: true,
      depth: encoder.depth + 1,
      defaultToEmptyMapIfUnused: defaultToEmptyMapIfUnused
    )
  }

  private mutating func nextChildThrowing(_ value: Any) throws -> _FirestoreValueEncoder {
    let child = makeChild()
    guard child.depth <= UserDataConverter.maxNestingDepth else {
      throw encoder.state.makeDepthExceededError(value, codingPath: child.codingPath)
    }
    arrayBox.items.append(child)
    return child
  }

  private mutating func nextChildNonThrowing(defaultToEmptyMapIfUnused: Bool = false)
    -> _FirestoreValueEncoder {
    let child = makeChild(defaultToEmptyMapIfUnused: defaultToEmptyMapIfUnused)
    if child.depth > UserDataConverter.maxNestingDepth {
      encoder.state.recordError(
        encoder.state.makeDepthExceededError([Any](), codingPath: child.codingPath)
      )
      return child
    }
    arrayBox.items.append(child)
    return child
  }

  mutating func encodeNil() throws { try nextChildThrowing(NSNull()).box(.null) }
  mutating func encode(_ value: Bool) throws { try nextChildThrowing(value).box(.boolean(value)) }
  mutating func encode(_ value: String) throws { try nextChildThrowing(value).box(.string(value)) }
  mutating func encode(_ value: Double) throws {
    let child = makeChild()
    guard child.depth <= UserDataConverter.maxNestingDepth else {
      throw encoder.state.makeDepthExceededError(value, codingPath: child.codingPath)
    }
    try child.boxDouble(value)
    arrayBox.items.append(child)
  }

  mutating func encode(_ value: Float) throws {
    let child = makeChild()
    guard child.depth <= UserDataConverter.maxNestingDepth else {
      throw encoder.state.makeDepthExceededError(value, codingPath: child.codingPath)
    }
    try child.boxFloat(value)
    arrayBox.items.append(child)
  }

  mutating func encode(_ value: Int) throws {
    try nextChildThrowing(value).box(.integer(Int64(value)))
  }

  mutating func encode(_ value: Int8) throws {
    try nextChildThrowing(value).box(.integer(Int64(value)))
  }

  mutating func encode(_ value: Int16) throws {
    try nextChildThrowing(value).box(.integer(Int64(value)))
  }

  mutating func encode(_ value: Int32) throws {
    try nextChildThrowing(value).box(.integer(Int64(value)))
  }

  mutating func encode(_ value: Int64) throws {
    try nextChildThrowing(value).box(.integer(value))
  }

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
    try nextChildThrowing(value).box(.integer(i))
  }

  mutating func encode(_ value: UInt8) throws {
    try nextChildThrowing(value).box(.integer(Int64(value)))
  }

  mutating func encode(_ value: UInt16) throws {
    try nextChildThrowing(value).box(.integer(Int64(value)))
  }

  mutating func encode(_ value: UInt32) throws {
    try nextChildThrowing(value).box(.integer(Int64(value)))
  }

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
    try nextChildThrowing(value).box(.integer(i))
  }

  mutating func encode<T: Encodable>(_ value: T) throws {
    let child = makeChild()
    guard child.depth <= UserDataConverter.maxNestingDepth else {
      throw encoder.state.makeDepthExceededError(value, codingPath: child.codingPath)
    }
    try child.encodeValue(value)
    arrayBox.items.append(child)
  }

  mutating func nestedContainer<NestedKey: CodingKey>(keyedBy keyType: NestedKey
    .Type) -> KeyedEncodingContainer<NestedKey> {
    nextChildNonThrowing().container(keyedBy: keyType)
  }

  mutating func nestedUnkeyedContainer() -> any UnkeyedEncodingContainer {
    nextChildNonThrowing().unkeyedContainer()
  }

  mutating func superEncoder() -> any Swift.Encoder {
    nextChildNonThrowing(defaultToEmptyMapIfUnused: true)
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
