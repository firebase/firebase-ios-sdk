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

// MARK: - Firestore.Encoder (Direct Encodable -> ObjectValue + FieldTransforms)

public extension Firestore {
  /// Encodes Swift `Encodable` types into Firestore document data.
  final class Encoder {
    /// The strategy to use for encoding `Date` values into Firestore documents.
    public enum DateEncodingStrategy {
      /// Encodes `Date` as a Firestore `Timestamp` (default).
      case timestamp
      /// Defers to `Date`'s own `Encodable` implementation.
      case deferredToDate
      /// Encodes `Date` as a UNIX timestamp in seconds.
      case secondsSince1970
      /// Encodes `Date` as a UNIX timestamp in milliseconds.
      case millisecondsSince1970
      /// Encodes `Date` as an ISO-8601 formatted string.
      case iso8601
      /// Encodes `Date` as a string formatted by the given `DateFormatter`.
      case formatted(DateFormatter)
      /// Encodes `Date` using a custom closure; if nothing is encoded, emits `{}`.
      case custom((Date, any Swift.Encoder) throws -> Void)
    }

    /// The strategy to use for encoding `Data` values into Firestore documents.
    public enum DataEncodingStrategy {
      /// Encodes `Data` as a native Firestore bytes value (default).
      case blob
      /// Defers to `Data`'s own `Encodable` implementation.
      case deferredToData
      /// Encodes `Data` as a Base64-encoded string.
      case base64
      /// Encodes `Data` using a custom closure; if nothing is encoded, emits `{}`.
      case custom((Data, any Swift.Encoder) throws -> Void)
    }

    /// The strategy to use for non-conforming floating-point values (`NaN`, `Infinity`).
    public enum NonConformingFloatEncodingStrategy {
      /// Throws `EncodingError.invalidValue` upon encountering `NaN` or infinity (default).
      case `throw`
      /// Encodes non-conforming floating-point values using the specified representation strings.
      case convertToString(positiveInfinity: String, negativeInfinity: String, nan: String)
    }

    /// The strategy to use for automatically transforming coding keys during encoding.
    public typealias KeyEncodingStrategy = JSONEncoder.KeyEncodingStrategy

    /// The strategy to use in encoding dates. Defaults to `.timestamp`.
    public var dateEncodingStrategy: DateEncodingStrategy = .timestamp

    /// The strategy to use in encoding binary data. Defaults to `.blob`.
    public var dataEncodingStrategy: DataEncodingStrategy = .blob

    /// The strategy to use in encoding non-conforming floating-point numbers. Defaults to `.throw`.
    public var nonConformingFloatEncodingStrategy: NonConformingFloatEncodingStrategy = .throw

    /// The strategy to use for encoding keys. Defaults to `.useDefaultKeys`.
    public var keyEncodingStrategy: KeyEncodingStrategy = .useDefaultKeys

    /// Contextual user-provided information for use during encoding.
    public var userInfo: [CodingUserInfoKey: Any] = [:]

    /// Creates a new `Firestore.Encoder` with default strategies.
    public init() {}

    func encodeToParsedData<T: Encodable>(_ value: T,
                                          databaseID: DatabaseID,
                                          allowDelete: Bool,
                                          collectMask: Bool,
                                          mergeFields: [Any]? = nil) throws -> ParsedSetData {
      let state = _FirestoreEncodeState(
        databaseID: databaseID,
        allowDelete: allowDelete,
        collectMask: collectMask,
        passthroughMode: false,
        keyEncodingStrategy: keyEncodingStrategy,
        dateEncodingStrategy: dateEncodingStrategy,
        dataEncodingStrategy: dataEncodingStrategy,
        nonConformingFloatEncodingStrategy: nonConformingFloatEncodingStrategy
      )
      let encoder = _FirestoreValueEncoder(
        state: state,
        codingPath: [],
        fieldPathSegments: [],
        userInfo: userInfo
      )
      try encoder.encodeValue(value)
      if let deferredError = state.deferredError {
        throw deferredError
      }
      if encoder.isEmptyOrOmitted {
        throw EncodingError.invalidValue(
          value,
          EncodingError.Context(
            codingPath: [],
            debugDescription: "Top-level \(T.self) did not encode any values."
          )
        )
      }
      var mask = Set<FirestoreCore.FieldPath>()
      var transforms: [FieldTransform] = []
      let (root, _) = encoder.finalizeToValue(mask: &mask, transforms: &transforms)
      guard let root, case let .map(dict) = root else {
        throw EncodingError.invalidValue(
          value,
          EncodingError.Context(
            codingPath: [],
            debugDescription: "Top-level Firestore document must encode as a keyed map."
          )
        )
      }
      let fullObject = ObjectValue(dict)
      if let mergeFields {
        return try UserDataConverter.applyExplicitMergeFields(
          mergeFields,
          fullObject: fullObject,
          collectedMask: mask,
          transforms: transforms
        )
      }
      return ParsedSetData(
        data: fullObject,
        fieldMask: collectMask ? mask : nil,
        transforms: transforms
      )
    }

    /// Encodes a top-level `Encodable` value into a Firestore document dictionary.
    public func encode<T: Encodable>(_ value: T) throws -> [String: Any] {
      let state = _FirestoreEncodeState(
        databaseID: UserDataConverter.defaultDatabaseID,
        allowDelete: true,
        collectMask: false,
        passthroughMode: true,
        keyEncodingStrategy: keyEncodingStrategy,
        dateEncodingStrategy: dateEncodingStrategy,
        dataEncodingStrategy: dataEncodingStrategy,
        nonConformingFloatEncodingStrategy: nonConformingFloatEncodingStrategy
      )
      let encoder = _FirestoreValueEncoder(
        state: state,
        codingPath: [],
        fieldPathSegments: [],
        userInfo: userInfo
      )
      try encoder.encodeValue(value)
      if let deferredError = state.deferredError {
        throw deferredError
      }
      if encoder.isEmptyOrOmitted {
        throw EncodingError.invalidValue(
          value,
          EncodingError.Context(
            codingPath: [],
            debugDescription: "Top-level \(T.self) did not encode any values."
          )
        )
      }
      guard let anyResult = encoder.resultAny(firestore: nil),
            let dict = anyResult as? [String: Any]
      else {
        throw EncodingError.invalidValue(
          value,
          EncodingError.Context(
            codingPath: [],
            debugDescription: "Top-level \(T.self) is not allowed."
          )
        )
      }
      return dict
    }
  }
}

// MARK: - Internal Direct FirestoreValue Encoder

final class _FirestoreValueEncoder: Swift.Encoder {
  let state: _FirestoreEncodeState
  let codingPath: [any CodingKey]
  let fieldPathSegments: [String]
  let userInfo: [CodingUserInfoKey: Any]
  let inArray: Bool
  let isDirectArrayElement: Bool
  let depth: Int
  let defaultToEmptyMapIfUnused: Bool

  enum Storage {
    case empty
    case value(FirestoreValue)
    case passthrough(Any)
    case map(_MapBox)
    case array(_ArrayBox)
    case omitted
    case fieldDelete
    case fieldTransform(FieldTransformOperation)
  }

  final class _MapBox {
    var entries: [RawUTF8Key: _FirestoreValueEncoder] = [:]
  }

  final class _ArrayBox {
    var items: [_FirestoreValueEncoder] = []
  }

  var storage: Storage = .empty

  init(state: _FirestoreEncodeState,
       codingPath: [any CodingKey],
       fieldPathSegments: [String],
       userInfo: [CodingUserInfoKey: Any],
       inArray: Bool = false,
       isDirectArrayElement: Bool = false,
       depth: Int = 0,
       defaultToEmptyMapIfUnused: Bool = false) {
    self.state = state
    self.codingPath = codingPath
    self.fieldPathSegments = fieldPathSegments
    self.userInfo = userInfo
    self.inArray = inArray
    self.isDirectArrayElement = isDirectArrayElement
    self.depth = depth
    self.defaultToEmptyMapIfUnused = defaultToEmptyMapIfUnused
  }

  var isEmptyOrOmitted: Bool {
    switch storage {
    case .empty, .omitted:
      return true
    default:
      return false
    }
  }

  var isMapOrEmpty: Bool {
    switch storage {
    case .map, .empty:
      return true
    default:
      return false
    }
  }

  var isArrayOrEmpty: Bool {
    switch storage {
    case .array, .empty:
      return true
    default:
      return false
    }
  }

  func ensureMapBox() -> _MapBox {
    if case let .map(existing) = storage {
      return existing
    }
    let mapBox = _MapBox()
    storage = .map(mapBox)
    return mapBox
  }

  /// Finalizes this encoder tree in post-order, collecting field-mask paths and field transforms
  /// strictly from surviving nodes so overwritten keys and caught encode failures leave no stale
  /// mutations.
  func finalizeToValue(mask: inout Set<FirestoreCore.FieldPath>,
                       transforms: inout [FieldTransform]) -> (value: FirestoreValue?,
                                                               containsSentinel: Bool) {
    switch storage {
    case .empty:
      if defaultToEmptyMapIfUnused {
        if state.collectMask && !fieldPathSegments.isEmpty && !inArray {
          mask.insert(FirestoreCore.FieldPath(fieldPathSegments))
        }
        return (.map([:]), false)
      }
      return (nil, false)
    case .omitted:
      return (nil, false)
    case .fieldDelete:
      if !fieldPathSegments.isEmpty && !inArray {
        mask.insert(FirestoreCore.FieldPath(fieldPathSegments))
      }
      return (nil, true)
    case let .fieldTransform(op):
      if !fieldPathSegments.isEmpty && !inArray {
        transforms.append(
          FieldTransform(fieldPath: FirestoreCore.FieldPath(fieldPathSegments), operation: op)
        )
      }
      return (nil, true)
    case let .value(v):
      if state.collectMask && !fieldPathSegments.isEmpty && !inArray {
        mask.insert(FirestoreCore.FieldPath(fieldPathSegments))
      }
      return (v, false)
    case .passthrough:
      return (nil, false)
    case let .map(box):
      if box.entries.isEmpty {
        if state.collectMask && !fieldPathSegments.isEmpty && !inArray {
          mask.insert(FirestoreCore.FieldPath(fieldPathSegments))
        }
        return (.map([:]), false)
      }
      var out: [RawUTF8Key: FirestoreValue] = [:]
      out.reserveCapacity(box.entries.count)
      var anyChildSentinel = false
      for (k, child) in box.entries {
        let (childValue, childHasSentinel) = child.finalizeToValue(
          mask: &mask,
          transforms: &transforms
        )
        if childHasSentinel {
          anyChildSentinel = true
        }
        if let childValue {
          out[k] = childValue
        }
      }
      // Sentinel-only nested structs must be omitted from the data map and fieldMask so merge:true
      // preserves sibling fields. Non-sentinel maps (such as omitted @DocumentID wrappers) and
      // maps inside arrays must remain as empty maps.
      if out.isEmpty && anyChildSentinel && !inArray && !fieldPathSegments.isEmpty {
        return (nil, true)
      }
      if out.isEmpty && state.collectMask && !fieldPathSegments.isEmpty && !inArray {
        mask.insert(FirestoreCore.FieldPath(fieldPathSegments))
      }
      return (.map(out), anyChildSentinel)
    case let .array(box):
      var arr: [FirestoreValue] = []
      arr.reserveCapacity(box.items.count)
      for child in box.items {
        let (childValue, _) = child.finalizeToValue(mask: &mask, transforms: &transforms)
        if let childValue {
          arr.append(childValue)
        }
      }
      if state.collectMask && !fieldPathSegments.isEmpty && !inArray {
        mask.insert(FirestoreCore.FieldPath(fieldPathSegments))
      }
      return (.array(arr), false)
    }
  }

  func resultAny(firestore: Firestore?) -> Any? {
    switch storage {
    case .empty:
      return defaultToEmptyMapIfUnused ? [String: Any]() : nil
    case .omitted, .fieldDelete, .fieldTransform:
      return nil
    case let .value(v):
      return UserDataConverter.toSwiftValue(v, firestore: firestore)
    case let .passthrough(obj):
      return obj
    case let .map(box):
      var out: [String: Any] = [:]
      out.reserveCapacity(box.entries.count)
      for (k, child) in box.entries {
        if let v = child.resultAny(firestore: firestore) {
          out[k.rawValue] = v
        }
      }
      return out
    case let .array(box):
      var arr: [Any] = []
      arr.reserveCapacity(box.items.count)
      for child in box.items {
        if let v = child.resultAny(firestore: firestore) {
          arr.append(v)
        }
      }
      return arr
    }
  }

  func box(_ value: FirestoreValue) {
    storage = .value(value)
  }

  func boxTimestamp(_ coreTS: FirestoreCore.Timestamp) {
    if state.passthroughMode {
      box(.timestamp(coreTS))
    } else {
      box(.timestamp(truncateTimestampToMicroseconds(coreTS)))
    }
  }

  func boxDouble(_ value: Double) throws {
    guard !value.isInfinite && !value.isNaN else {
      switch state.nonConformingFloatEncodingStrategy {
      case .throw:
        throw EncodingError.invalidValue(
          value,
          EncodingError.Context(
            codingPath: codingPath,
            debugDescription: "Unable to encode Double.\(value) directly in Firestore. Use Firestore.Encoder.NonConformingFloatEncodingStrategy.convertToString to specify how the value should be encoded."
          )
        )
      case let .convertToString(positiveInfinity, negativeInfinity, nan):
        if value == .infinity {
          box(.string(positiveInfinity))
        } else if value == -.infinity {
          box(.string(negativeInfinity))
        } else {
          box(.string(nan))
        }
        return
      }
    }
    box(.double(value))
  }

  func boxFloat(_ value: Float) throws {
    guard !value.isInfinite && !value.isNaN else {
      switch state.nonConformingFloatEncodingStrategy {
      case .throw:
        throw EncodingError.invalidValue(
          value,
          EncodingError.Context(
            codingPath: codingPath,
            debugDescription: "Unable to encode Float.\(value) directly in Firestore. Use Firestore.Encoder.NonConformingFloatEncodingStrategy.convertToString to specify how the value should be encoded."
          )
        )
      case let .convertToString(positiveInfinity, negativeInfinity, nan):
        if value == .infinity {
          box(.string(positiveInfinity))
        } else if value == -.infinity {
          box(.string(negativeInfinity))
        } else {
          box(.string(nan))
        }
        return
      }
    }
    box(.double(Double(value)))
  }

  func boxDocumentReference(_ docRef: DocumentReference) throws {
    if state.passthroughMode {
      storage = .passthrough(docRef)
      return
    }
    if docRef.firestore.databaseID != state.databaseID {
      throw EncodingError.invalidValue(
        docRef,
        EncodingError.Context(
          codingPath: codingPath,
          debugDescription: "Document Reference is for database \(docRef.firestore.databaseID.projectID)/\(docRef.firestore.databaseID.databaseID) but should be for database \(state.databaseID.projectID)/\(state.databaseID.databaseID)."
        )
      )
    }
    box(.reference(DocumentReferenceValue(
      databaseID: docRef.firestore.databaseID,
      key: docRef.key
    )))
  }

  func boxBlob(_ blob: Blob) {
    if state.passthroughMode {
      storage = .passthrough(blob)
      return
    }
    box(UserDataConverter.encodeBlob(blob))
  }

  func boxMinKey(_ minKey: MinKey) {
    if state.passthroughMode {
      storage = .passthrough(minKey)
      return
    }
    box(.minKey())
  }

  func boxMaxKey(_ maxKey: MaxKey) {
    if state.passthroughMode {
      storage = .passthrough(maxKey)
      return
    }
    box(.maxKey())
  }

  func boxInt32Value(_ int32Value: Int32Value) {
    if state.passthroughMode {
      storage = .passthrough(int32Value)
      return
    }
    box(.int32(int32Value.value))
  }

  func boxDecimal128Value(_ decimal128Value: Decimal128Value) {
    if state.passthroughMode {
      storage = .passthrough(decimal128Value)
      return
    }
    box(.decimal128(decimal128Value.value))
  }

  func boxBSONObjectId(_ objectId: BSONObjectId) {
    if state.passthroughMode {
      storage = .passthrough(objectId)
      return
    }
    box(.bsonObjectId(objectId.value))
  }

  func boxBSONTimestamp(_ timestamp: BSONTimestamp) {
    if state.passthroughMode {
      storage = .passthrough(timestamp)
      return
    }
    box(.bsonTimestamp(seconds: timestamp.seconds, increment: timestamp.increment))
  }

  func boxRegexValue(_ regexValue: RegexValue) {
    if state.passthroughMode {
      storage = .passthrough(regexValue)
      return
    }
    box(.regex(pattern: regexValue.pattern, options: regexValue.options))
  }

  func boxOmitted() {
    storage = .omitted
  }

  func boxFieldValue(_ fv: FieldValue) throws {
    if state.passthroughMode {
      storage = .passthrough(fv)
      return
    }
    guard !fieldPathSegments.isEmpty else {
      throw EncodingError.invalidValue(
        fv,
        EncodingError.Context(
          codingPath: codingPath,
          debugDescription: "Top-level \(fv.methodName) is not allowed."
        )
      )
    }
    guard !inArray else {
      throw EncodingError.invalidValue(
        fv,
        EncodingError.Context(
          codingPath: codingPath,
          debugDescription: "FieldValue sentinels are not supported inside arrays."
        )
      )
    }
    switch try UserDataConverter.parseFieldValueSentinelKind(fv, databaseID: state.databaseID) {
    case .delete:
      guard state.allowDelete else {
        throw EncodingError.invalidValue(
          fv,
          EncodingError.Context(
            codingPath: codingPath,
            debugDescription: "FieldValue.delete() can only be used with updateData() or setData() with merge."
          )
        )
      }
      storage = .fieldDelete
    case let .transform(op):
      storage = .fieldTransform(op)
    }
  }

  func encodeValue<T: Encodable>(_ value: T) throws {
    if depth > UserDataConverter.maxNestingDepth
      || state.activeEncodeDepth >= UserDataConverter.maxNestingDepth * 2 {
      try throwDepthExceeded(value)
    }
    state.activeEncodeDepth += 1
    do {
      if try !tryEncodeSpecialValue(value) {
        try value.encode(to: self)
        boxEmptyMapIfNeeded()
      }
      state.activeEncodeDepth -= 1
    } catch {
      state.activeEncodeDepth -= 1
      throw error
    }
  }

  @inline(never)
  private func boxEmptyMapIfNeeded() {
    if case .empty = storage, !codingPath.isEmpty {
      box(.map([:]))
    }
  }

  @inline(never)
  private func throwDepthExceeded<T>(_ value: T) throws -> Never {
    throw state.makeDepthExceededError(value, codingPath: codingPath)
  }

  /// `@inline(never)` helper so the 20+ type-cast temporaries are popped off the stack before
  /// `value.encode(to: self)` recurses (keeps recursive stack frames small on 512 KiB Swift
  /// Concurrency cooperative threads, including under AddressSanitizer).
  @inline(never)
  private func tryEncodeSpecialValue<T>(_ value: T) throws -> Bool {
    if T.self is any DocumentIDIgnoredOnEncode.Type {
      if isDirectArrayElement || fieldPathSegments.isEmpty {
        throw FirestoreEncodingError.encodingIsNotSupported(
          "DocumentID values cannot be encoded as top-level values or array elements."
        )
      }
      boxOmitted()
      return true
    }
    if let date = value as? Date {
      try encodeDate(date)
      return true
    }
    if let data = value as? Data {
      try encodeData(data)
      return true
    }
    if let url = value as? URL {
      box(.string(url.absoluteString))
      return true
    }
    if let dec = value as? Decimal {
      try boxDouble(NSDecimalNumber(decimal: dec).doubleValue)
      return true
    }
    if let decNum = value as? NSDecimalNumber {
      try boxDouble(decNum.doubleValue)
      return true
    }
    if let ts = value as? Timestamp {
      boxTimestamp(toCoreTimestamp(ts))
      return true
    }
    if let coreTS = value as? FirestoreCore.Timestamp {
      boxTimestamp(coreTS)
      return true
    }
    if let gp = value as? GeoPoint {
      box(.geoPoint(gp.coreGeoPoint))
      return true
    }
    if let vec = value as? VectorValue {
      box(.vector(vec.coreVector))
      return true
    }
    if let docRef = value as? DocumentReference {
      try boxDocumentReference(docRef)
      return true
    }
    if let fv = value as? FieldValue {
      try boxFieldValue(fv)
      return true
    }
    if let blob = value as? Blob {
      boxBlob(blob)
      return true
    }
    if let minKey = value as? MinKey {
      boxMinKey(minKey)
      return true
    }
    if let maxKey = value as? MaxKey {
      boxMaxKey(maxKey)
      return true
    }
    if let rx = value as? RegexValue {
      boxRegexValue(rx)
      return true
    }
    if let i32 = value as? Int32Value {
      boxInt32Value(i32)
      return true
    }
    if let dec = value as? Decimal128Value {
      boxDecimal128Value(dec)
      return true
    }
    if let oid = value as? BSONObjectId {
      boxBSONObjectId(oid)
      return true
    }
    if let bts = value as? BSONTimestamp {
      boxBSONTimestamp(bts)
      return true
    }
    if let stringDict = value as? any _FirestoreStringDictionaryEncodableMarker {
      try stringDict.encodePreservingKeys(to: self)
      return true
    }
    return false
  }

  private func encodeDate(_ date: Date) throws {
    switch state.dateEncodingStrategy {
    case .timestamp:
      boxTimestamp(toCoreTimestamp(Timestamp(date: date)))
    case .deferredToDate:
      try date.encode(to: self)
    case .secondsSince1970:
      try boxDouble(date.timeIntervalSince1970)
    case .millisecondsSince1970:
      try boxDouble(date.timeIntervalSince1970 * 1000.0)
    case .iso8601:
      box(.string(FirestoreISO8601Formatter.shared.string(from: date)))
    case let .formatted(formatter):
      box(.string(formatter.string(from: date)))
    case let .custom(closure):
      try closure(date, self)
      if case .empty = storage {
        box(.map([:]))
      }
    }
  }

  private func encodeData(_ data: Data) throws {
    switch state.dataEncodingStrategy {
    case .blob:
      box(.bytes(data))
    case .deferredToData:
      try data.encode(to: self)
    case .base64:
      box(.string(data.base64EncodedString()))
    case let .custom(closure):
      try closure(data, self)
      if case .empty = storage {
        box(.map([:]))
      }
    }
  }

  func container<Key: CodingKey>(keyedBy type: Key.Type) -> KeyedEncodingContainer<Key> {
    let mapBox = ensureMapBox()
    return KeyedEncodingContainer(
      _FirestoreKeyedEncodingContainer<Key>(encoder: self, mapBox: mapBox)
    )
  }

  func unkeyedContainer() -> any UnkeyedEncodingContainer {
    if isDirectArrayElement && !state.passthroughMode {
      state.recordError(
        EncodingError.invalidValue(
          [Any](),
          EncodingError.Context(
            codingPath: codingPath,
            debugDescription: "Nested arrays are not supported."
          )
        )
      )
    }
    let arrBox: _ArrayBox
    if case let .array(existing) = storage {
      arrBox = existing
    } else {
      arrBox = _ArrayBox()
      storage = .array(arrBox)
    }
    return _FirestoreUnkeyedEncodingContainer(encoder: self, arrayBox: arrBox)
  }

  func singleValueContainer() -> any SingleValueEncodingContainer {
    _FirestoreSingleValueEncodingContainer(encoder: self)
  }
}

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
    if T.self is any DocumentIDIgnoredOnEncode.Type {
      return
    }
    let (rawKey, childEnc) = try makeChild(forKey: key)
    try childEnc.encodeValue(value)
    mapBox.entries[rawKey] = childEnc
  }

  mutating func encodeIfPresent<T: Encodable>(_ value: T?, forKey key: Key) throws {
    guard let value else { return }
    if T.self is any DocumentIDIgnoredOnEncode.Type {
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
