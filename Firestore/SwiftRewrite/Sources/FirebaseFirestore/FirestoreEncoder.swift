internal import FirestoreCore
import Foundation


// MARK: - Firestore.Encoder (Direct Encodable -> ObjectValue + FieldTransforms)

extension Firestore {
  /// Encodes Swift `Encodable` types into Firestore document data.
  // SAFETY: Configuration properties (`dateEncodingStrategy`, `keyEncodingStrategy`, `userInfo`) are value-typed settings read per `encode` call.
  public final class Encoder: @unchecked Sendable {
    /// The strategy to use for encoding `Date` values into Firestore documents.
    public enum DateEncodingStrategy {
      case timestamp
      case deferredToDate
      case secondsSince1970
      case millisecondsSince1970
      case iso8601
      case formatted(DateFormatter)
      case custom((Date, any Swift.Encoder) throws -> Void)
    }

    /// The strategy to use for encoding `Data` values into Firestore documents.
    public enum DataEncodingStrategy {
      case blob
      case deferredToData
      case base64
      case custom((Data, any Swift.Encoder) throws -> Void)
    }

    /// The strategy to use for non-JSON-conforming floating-point values (`NaN`, `Infinity`).
    public enum NonConformingFloatEncodingStrategy {
      case `throw`
      case convertToString(positiveInfinity: String, negativeInfinity: String, nan: String)
    }

    public var dateEncodingStrategy: DateEncodingStrategy = .timestamp
    public var dataEncodingStrategy: DataEncodingStrategy = .blob
    public var nonConformingFloatEncodingStrategy: NonConformingFloatEncodingStrategy = .throw
    public var keyEncodingStrategy: JSONEncoder.KeyEncodingStrategy = .useDefaultKeys
    public var userInfo: [CodingUserInfoKey: Any] = [:]

    public init() {}

    func encodeToParsedData<T: Encodable>(
      _ value: T,
      databaseID: DatabaseID,
      allowDelete: Bool,
      collectMask: Bool
    ) throws -> ParsedSetData {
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
      let encoder = _FirestoreValueEncoder(state: state, codingPath: [], userInfo: userInfo)
      try encoder.encodeValue(value)
      guard let root = encoder.resultValue else {
        return ParsedSetData(data: ObjectValue(), fieldMask: collectMask ? state.mask : nil, transforms: state.transforms)
      }
      guard case .map(let dict) = root else {
        throw EncodingError.invalidValue(
          value,
          EncodingError.Context(
            codingPath: [],
            debugDescription: "Top-level Firestore document must encode as a keyed map."
          )
        )
      }
      return ParsedSetData(
        data: ObjectValue(dict),
        fieldMask: collectMask ? state.mask : nil,
        transforms: state.transforms
      )
    }

    public func encode<T: Encodable>(_ value: T) throws -> [String: Any] {
      let state = _FirestoreEncodeState(
        databaseID: DatabaseID(projectID: "default", databaseID: "(default)"),
        allowDelete: true,
        collectMask: false,
        passthroughMode: true,
        keyEncodingStrategy: keyEncodingStrategy,
        dateEncodingStrategy: dateEncodingStrategy,
        dataEncodingStrategy: dataEncodingStrategy,
        nonConformingFloatEncodingStrategy: nonConformingFloatEncodingStrategy
      )
      let encoder = _FirestoreValueEncoder(state: state, codingPath: [], userInfo: userInfo)
      try encoder.encodeValue(value)
      let dummyFS = Firestore(projectID: "default")
      guard let anyResult = encoder.resultAny(firestore: dummyFS) else {
        return [:]
      }
      guard let dict = anyResult as? [String: Any] else {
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

  init(
    databaseID: DatabaseID,
    allowDelete: Bool,
    collectMask: Bool,
    passthroughMode: Bool,
    keyEncodingStrategy: JSONEncoder.KeyEncodingStrategy,
    dateEncodingStrategy: Firestore.Encoder.DateEncodingStrategy = .timestamp,
    dataEncodingStrategy: Firestore.Encoder.DataEncodingStrategy = .blob,
    nonConformingFloatEncodingStrategy: Firestore.Encoder.NonConformingFloatEncodingStrategy = .throw
  ) {
    self.databaseID = databaseID
    self.allowDelete = allowDelete
    self.collectMask = collectMask
    self.passthroughMode = passthroughMode
    self.keyEncodingStrategy = keyEncodingStrategy
    self.dateEncodingStrategy = dateEncodingStrategy
    self.dataEncodingStrategy = dataEncodingStrategy
    self.nonConformingFloatEncodingStrategy = nonConformingFloatEncodingStrategy
  }

  func convertKey(_ key: any CodingKey, codingPath: [any CodingKey]) -> String {
    switch keyEncodingStrategy {
    case .useDefaultKeys:
      return key.stringValue
    case .convertToSnakeCase:
      return Self.toSnakeCase(key.stringValue)
    case .custom(let converter):
      return converter(codingPath + [key]).stringValue
    @unknown default:
      return key.stringValue
    }
  }

  private static func toSnakeCase(_ input: String) -> String {
    guard !input.isEmpty else { return input }
    var out = ""
    let chars = Array(input)
    for i in 0..<chars.count {
      let ch = chars[i]
      if ch.isUppercase {
        if i > 0 && !chars[i - 1].isUppercase {
          out.append("_")
        }
        out.append(ch.lowercased())
      } else {
        out.append(ch)
      }
    }
    return out
  }
}

final class _FirestoreValueEncoder: Swift.Encoder {
  let state: _FirestoreEncodeState
  let codingPath: [any CodingKey]
  let userInfo: [CodingUserInfoKey: Any]
  let inArray: Bool

  private enum Storage {
    case empty
    case value(FirestoreValue)
    case passthrough(Any)
    case map(_MapBox)
    case array(_ArrayBox)
    case omitted
  }

  final class _MapBox {
    var entries: [RawUTF8Key: _FirestoreValueEncoder] = [:]
  }

  final class _ArrayBox {
    var items: [_FirestoreValueEncoder] = []
  }

  private var storage: Storage = .empty

  init(
    state: _FirestoreEncodeState,
    codingPath: [any CodingKey],
    userInfo: [CodingUserInfoKey: Any],
    inArray: Bool = false
  ) {
    self.state = state
    self.codingPath = codingPath
    self.userInfo = userInfo
    self.inArray = inArray
  }

  var fieldPathSegments: [String] {
    codingPath.map(\.stringValue)
  }

  var resultValue: FirestoreValue? {
    switch storage {
    case .empty, .omitted:
      return nil
    case .value(let v):
      return v
    case .passthrough(let obj):
      if let docRef = obj as? DocumentReference {
        return .reference(DocumentReferenceValue(databaseID: docRef.firestore.databaseID, key: docRef.key))
      }
      return nil
    case .map(let box):
      var out: [RawUTF8Key: FirestoreValue] = [:]
      out.reserveCapacity(box.entries.count)
      for (k, child) in box.entries {
        if let v = child.resultValue {
          out[k] = v
        }
      }
      if out.isEmpty && state.collectMask && !codingPath.isEmpty {
        state.mask.insert(FirestoreCore.FieldPath(fieldPathSegments))
      }
      return .map(out)
    case .array(let box):
      var arr: [FirestoreValue] = []
      arr.reserveCapacity(box.items.count)
      for child in box.items {
        if let v = child.resultValue {
          arr.append(v)
        }
      }
      if state.collectMask && !codingPath.isEmpty && !inArray {
        state.mask.insert(FirestoreCore.FieldPath(fieldPathSegments))
      }
      return .array(arr)
    }
  }

  func resultAny(firestore: Firestore) -> Any? {
    switch storage {
    case .empty, .omitted:
      return nil
    case .value(let v):
      return UserDataConverter.toSwiftValue(v, firestore: firestore)
    case .passthrough(let obj):
      return obj
    case .map(let box):
      var out: [String: Any] = [:]
      out.reserveCapacity(box.entries.count)
      for (k, child) in box.entries {
        if let v = child.resultAny(firestore: firestore) {
          out[k.rawValue] = v
        }
      }
      return out
    case .array(let box):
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
    if state.collectMask && !codingPath.isEmpty && !inArray {
      state.mask.insert(FirestoreCore.FieldPath(fieldPathSegments))
    }
    storage = .value(value)
  }

  func boxDocumentReference(_ docRef: DocumentReference) {
    if state.passthroughMode {
      storage = .passthrough(docRef)
    } else {
      box(.reference(DocumentReferenceValue(databaseID: docRef.firestore.databaseID, key: docRef.key)))
    }
  }

  func boxOmitted() {
    storage = .omitted
  }

  func boxFieldValue(_ fv: FieldValue) throws {
    if state.passthroughMode {
      storage = .passthrough(fv)
      return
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
    let fp = FirestoreCore.FieldPath(fieldPathSegments)
    switch fv.kind {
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
      state.mask.insert(fp)
      storage = .omitted
    case .serverTimestamp:
      state.transforms.append(FieldTransform(fieldPath: fp, operation: .serverTimestamp))
      storage = .omitted
    case .doubleIncrement(let d):
      state.transforms.append(FieldTransform(fieldPath: fp, operation: .increment(.double(d))))
      storage = .omitted
    case .integerIncrement(let i):
      state.transforms.append(FieldTransform(fieldPath: fp, operation: .increment(.integer(i))))
      storage = .omitted
    case .doubleMinimum(let d):
      state.transforms.append(FieldTransform(fieldPath: fp, operation: .minimum(.double(d))))
      storage = .omitted
    case .integerMinimum(let i):
      state.transforms.append(FieldTransform(fieldPath: fp, operation: .minimum(.integer(i))))
      storage = .omitted
    case .doubleMaximum(let d):
      state.transforms.append(FieldTransform(fieldPath: fp, operation: .maximum(.double(d))))
      storage = .omitted
    case .integerMaximum(let i):
      state.transforms.append(FieldTransform(fieldPath: fp, operation: .maximum(.integer(i))))
      storage = .omitted
    case .arrayUnion(let elems):
      let vals = try elems.map { try UserDataConverter.parseQueryValue($0.value, databaseID: state.databaseID) }
      state.transforms.append(FieldTransform(fieldPath: fp, operation: .arrayUnion(vals)))
      storage = .omitted
    case .arrayRemove(let elems):
      let vals = try elems.map { try UserDataConverter.parseQueryValue($0.value, databaseID: state.databaseID) }
      state.transforms.append(FieldTransform(fieldPath: fp, operation: .arrayRemove(vals)))
      storage = .omitted
    }
  }

  func encodeValue<T: Encodable>(_ value: T) throws {
    if value is any DocumentIDIgnoredOnEncode {
      boxOmitted()
      return
    }
    if let date = value as? Date {
      switch state.dateEncodingStrategy {
      case .timestamp:
        box(.timestamp(toCoreTimestamp(Timestamp(date: date))))
      case .deferredToDate:
        try date.encode(to: self)
      case .secondsSince1970:
        box(.double(date.timeIntervalSince1970))
      case .millisecondsSince1970:
        box(.double(date.timeIntervalSince1970 * 1000.0))
      case .iso8601:
        let fmt = ISO8601DateFormatter()
        box(.string(fmt.string(from: date)))
      case .formatted(let formatter):
        box(.string(formatter.string(from: date)))
      case .custom(let closure):
        try closure(date, self)
      }
      return
    }
    if let data = value as? Data {
      switch state.dataEncodingStrategy {
      case .blob:
        box(.bytes(data))
      case .deferredToData:
        try data.encode(to: self)
      case .base64:
        box(.string(data.base64EncodedString()))
      case .custom(let closure):
        try closure(data, self)
      }
      return
    }
    if let url = value as? URL {
      box(.string(url.absoluteString))
      return
    }
    if let ts = value as? Timestamp {
      box(.timestamp(toCoreTimestamp(ts)))
      return
    }
    if let coreTS = value as? FirestoreCore.Timestamp {
      box(.timestamp(coreTS))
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
      boxDocumentReference(docRef)
      return
    }
    if let fv = value as? FieldValue {
      try boxFieldValue(fv)
      return
    }
    try value.encode(to: self)
  }

  func container<Key: CodingKey>(keyedBy type: Key.Type) -> KeyedEncodingContainer<Key> {
    let mapBox: _MapBox
    if case .map(let existing) = storage {
      mapBox = existing
    } else {
      mapBox = _MapBox()
      storage = .map(mapBox)
    }
    return KeyedEncodingContainer(_FirestoreKeyedEncodingContainer<Key>(encoder: self, mapBox: mapBox))
  }

  func unkeyedContainer() -> any UnkeyedEncodingContainer {
    let arrBox: _ArrayBox
    if case .array(let existing) = storage {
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

struct _StringCodingKey: CodingKey {
  var stringValue: String
  var intValue: Int?

  init(stringValue: String) {
    self.stringValue = stringValue
    self.intValue = nil
  }

  init(intValue: Int) {
    self.stringValue = String(intValue)
    self.intValue = intValue
  }
}

private struct _FirestoreKeyedEncodingContainer<Key: CodingKey>: KeyedEncodingContainerProtocol {
  let encoder: _FirestoreValueEncoder
  let mapBox: _FirestoreValueEncoder._MapBox

  var codingPath: [any CodingKey] { encoder.codingPath }

  private func child(forKey key: Key) -> _FirestoreValueEncoder {
    let keyStr = encoder.state.convertKey(key, codingPath: codingPath)
    return child(forKeyString: keyStr)
  }

  private func child(forKeyString keyStr: String) -> _FirestoreValueEncoder {
    let childEnc = _FirestoreValueEncoder(
      state: encoder.state,
      codingPath: codingPath + [_StringCodingKey(stringValue: keyStr)],
      userInfo: encoder.userInfo,
      inArray: encoder.inArray
    )
    mapBox.entries[RawUTF8Key(keyStr)] = childEnc
    return childEnc
  }

  mutating func encodeNil(forKey key: Key) throws {
    child(forKey: key).box(.null)
  }

  mutating func encode(_ value: Bool, forKey key: Key) throws { child(forKey: key).box(.boolean(value)) }
  mutating func encode(_ value: String, forKey key: Key) throws { child(forKey: key).box(.string(value)) }
  mutating func encode(_ value: Double, forKey key: Key) throws { child(forKey: key).box(.double(value)) }
  mutating func encode(_ value: Float, forKey key: Key) throws { child(forKey: key).box(.double(Double(value))) }
  mutating func encode(_ value: Int, forKey key: Key) throws { child(forKey: key).box(.integer(Int64(value))) }
  mutating func encode(_ value: Int8, forKey key: Key) throws { child(forKey: key).box(.integer(Int64(value))) }
  mutating func encode(_ value: Int16, forKey key: Key) throws { child(forKey: key).box(.integer(Int64(value))) }
  mutating func encode(_ value: Int32, forKey key: Key) throws { child(forKey: key).box(.integer(Int64(value))) }
  mutating func encode(_ value: Int64, forKey key: Key) throws { child(forKey: key).box(.integer(value)) }
  mutating func encode(_ value: UInt, forKey key: Key) throws {
    guard let i = Int64(exactly: value) else {
      throw EncodingError.invalidValue(
        value,
        EncodingError.Context(codingPath: codingPath + [key], debugDescription: "UInt exceeds Int64.max.")
      )
    }
    child(forKey: key).box(.integer(i))
  }
  mutating func encode(_ value: UInt8, forKey key: Key) throws { child(forKey: key).box(.integer(Int64(value))) }
  mutating func encode(_ value: UInt16, forKey key: Key) throws { child(forKey: key).box(.integer(Int64(value))) }
  mutating func encode(_ value: UInt32, forKey key: Key) throws { child(forKey: key).box(.integer(Int64(value))) }
  mutating func encode(_ value: UInt64, forKey key: Key) throws {
    guard let i = Int64(exactly: value) else {
      throw EncodingError.invalidValue(
        value,
        EncodingError.Context(codingPath: codingPath + [key], debugDescription: "UInt64 exceeds Int64.max.")
      )
    }
    child(forKey: key).box(.integer(i))
  }

  mutating func encode<T: Encodable>(_ value: T, forKey key: Key) throws {
    if value is any DocumentIDIgnoredOnEncode {
      return
    }
    let c = child(forKey: key)
    try c.encodeValue(value)
  }

  mutating func nestedContainer<NestedKey: CodingKey>(
    keyedBy keyType: NestedKey.Type,
    forKey key: Key
  ) -> KeyedEncodingContainer<NestedKey> {
    child(forKey: key).container(keyedBy: keyType)
  }

  mutating func nestedUnkeyedContainer(forKey key: Key) -> any UnkeyedEncodingContainer {
    child(forKey: key).unkeyedContainer()
  }

  mutating func superEncoder() -> any Swift.Encoder {
    child(forKeyString: "super")
  }

  mutating func superEncoder(forKey key: Key) -> any Swift.Encoder {
    child(forKey: key)
  }
}

private struct _FirestoreUnkeyedEncodingContainer: UnkeyedEncodingContainer {
  let encoder: _FirestoreValueEncoder
  let arrayBox: _FirestoreValueEncoder._ArrayBox

  var codingPath: [any CodingKey] { encoder.codingPath }
  var count: Int { arrayBox.items.count }

  private mutating func nextChild() -> _FirestoreValueEncoder {
    let c = _FirestoreValueEncoder(
      state: encoder.state,
      codingPath: codingPath + [_StringCodingKey(intValue: count)],
      userInfo: encoder.userInfo,
      inArray: true
    )
    arrayBox.items.append(c)
    return c
  }

  mutating func encodeNil() throws { nextChild().box(.null) }
  mutating func encode(_ value: Bool) throws { nextChild().box(.boolean(value)) }
  mutating func encode(_ value: String) throws { nextChild().box(.string(value)) }
  mutating func encode(_ value: Double) throws { nextChild().box(.double(value)) }
  mutating func encode(_ value: Float) throws { nextChild().box(.double(Double(value))) }
  mutating func encode(_ value: Int) throws { nextChild().box(.integer(Int64(value))) }
  mutating func encode(_ value: Int8) throws { nextChild().box(.integer(Int64(value))) }
  mutating func encode(_ value: Int16) throws { nextChild().box(.integer(Int64(value))) }
  mutating func encode(_ value: Int32) throws { nextChild().box(.integer(Int64(value))) }
  mutating func encode(_ value: Int64) throws { nextChild().box(.integer(value)) }
  mutating func encode(_ value: UInt) throws {
    guard let i = Int64(exactly: value) else {
      throw EncodingError.invalidValue(
        value,
        EncodingError.Context(codingPath: codingPath, debugDescription: "UInt exceeds Int64.max.")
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
        EncodingError.Context(codingPath: codingPath, debugDescription: "UInt64 exceeds Int64.max.")
      )
    }
    nextChild().box(.integer(i))
  }

  mutating func encode<T: Encodable>(_ value: T) throws {
    let c = nextChild()
    try c.encodeValue(value)
  }

  mutating func nestedContainer<NestedKey: CodingKey>(
    keyedBy keyType: NestedKey.Type
  ) -> KeyedEncodingContainer<NestedKey> {
    nextChild().container(keyedBy: keyType)
  }

  mutating func nestedUnkeyedContainer() -> any UnkeyedEncodingContainer {
    nextChild().unkeyedContainer()
  }

  mutating func superEncoder() -> any Swift.Encoder {
    nextChild()
  }
}

private struct _FirestoreSingleValueEncodingContainer: SingleValueEncodingContainer {
  let encoder: _FirestoreValueEncoder
  var codingPath: [any CodingKey] { encoder.codingPath }

  mutating func encodeNil() throws { encoder.box(.null) }
  mutating func encode(_ value: Bool) throws { encoder.box(.boolean(value)) }
  mutating func encode(_ value: String) throws { encoder.box(.string(value)) }
  mutating func encode(_ value: Double) throws { encoder.box(.double(value)) }
  mutating func encode(_ value: Float) throws { encoder.box(.double(Double(value))) }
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
        EncodingError.Context(codingPath: codingPath, debugDescription: "UInt64 exceeds Int64.max.")
      )
    }
    encoder.box(.integer(i))
  }

  mutating func encode<T: Encodable>(_ value: T) throws {
    try encoder.encodeValue(value)
  }
}

