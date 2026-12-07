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
    guard depth <= UserDataConverter.maxNestingDepth else {
      throw state.makeDepthExceededError(value, codingPath: codingPath)
    }
    state.activeEncodeDepth += 1
    defer { state.activeEncodeDepth -= 1 }
    guard state.activeEncodeDepth <= UserDataConverter.maxNestingDepth * 2 else {
      throw state.makeDepthExceededError(value, codingPath: codingPath)
    }
    if value is any DocumentIDIgnoredOnEncode {
      if isDirectArrayElement || fieldPathSegments.isEmpty {
        throw FirestoreEncodingError.encodingIsNotSupported(
          "DocumentID values cannot be encoded as top-level values or array elements."
        )
      }
      boxOmitted()
      return
    }
    if let date = value as? Date {
      try encodeDate(date)
      return
    }
    if let data = value as? Data {
      try encodeData(data)
      return
    }
    if let url = value as? URL {
      box(.string(url.absoluteString))
      return
    }
    if let dec = value as? Decimal {
      try boxDouble(NSDecimalNumber(decimal: dec).doubleValue)
      return
    }
    if let decNum = value as? NSDecimalNumber {
      try boxDouble(decNum.doubleValue)
      return
    }
    if let ts = value as? Timestamp {
      boxTimestamp(toCoreTimestamp(ts))
      return
    }
    if let coreTS = value as? FirestoreCore.Timestamp {
      boxTimestamp(coreTS)
      return
    }
    if let gp = value as? GeoPoint {
      box(.geoPoint(gp.coreGeoPoint))
      return
    }
    if let vec = value as? VectorValue {
      box(.vector(vec.coreVector))
      return
    }
    if let docRef = value as? DocumentReference {
      try boxDocumentReference(docRef)
      return
    }
    if let fv = value as? FieldValue {
      try boxFieldValue(fv)
      return
    }
    if let blob = value as? Blob {
      boxBlob(blob)
      return
    }
    if value is MinKey || value is MaxKey || value is RegexValue || value is Int32Value
      || value is Decimal128Value || value is BSONObjectId || value is BSONTimestamp {
      if state.passthroughMode {
        storage = .passthrough(value)
        return
      }
      throw EncodingError.invalidValue(
        value,
        EncodingError.Context(
          codingPath: codingPath,
          debugDescription: "\(type(of: value)) is not supported in standard Firestore edition."
        )
      )
    }
    if let stringDict = value as? any _FirestoreStringDictionaryEncodableMarker {
      try stringDict.encodePreservingKeys(to: self)
      return
    }
    try value.encode(to: self)
    if case .empty = storage, !codingPath.isEmpty {
      box(.map([:]))
    }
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
