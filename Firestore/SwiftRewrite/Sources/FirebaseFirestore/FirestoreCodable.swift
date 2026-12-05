#if canImport(FirebaseCore)
internal import FirestoreCore
#else
public import FirestoreCore
#endif
import Foundation

// MARK: - Codable Errors

public enum FirestoreDecodingError: Error {
  case decodingIsNotSupported(String)
  case fieldNameConflict(String)
}

public enum FirestoreEncodingError: Error {
  case encodingIsNotSupported(String)
}

// MARK: - Property Wrappers (@DocumentID, @ServerTimestamp, @ExplicitNull)

public protocol DocumentIDWrappable {
  static func wrap(_ documentReference: DocumentReference) throws -> Self
}

extension String: DocumentIDWrappable {
  public static func wrap(_ documentReference: DocumentReference) throws -> String {
    documentReference.documentID
  }
}

extension DocumentReference: DocumentIDWrappable {
  public static func wrap(_ documentReference: DocumentReference) throws -> Self {
    documentReference as! Self
  }
}

protocol DocumentIDMarker {
  static func decodeFromReference(_ reference: DocumentReference?) throws -> Self
}

protocol DocumentIDIgnoredOnEncode {}

/// Populates a `String?` or `DocumentReference?` property from the document's reference on decode,
/// and omits the field on encode (matching shipping `@DocumentID`).
@propertyWrapper
public struct DocumentID<Value: DocumentIDWrappable & Codable>: Codable, DocumentIDMarker, DocumentIDIgnoredOnEncode {
  public var wrappedValue: Value?

  public init(wrappedValue: Value?) {
    self.wrappedValue = wrappedValue
  }

  static func decodeFromReference(_ reference: DocumentReference?) throws -> DocumentID<Value> {
    guard let reference else {
      throw FirestoreDecodingError.decodingIsNotSupported(
        "Could not find DocumentReference. DocumentID values can only be decoded with Firestore.Decoder."
      )
    }
    return DocumentID(wrappedValue: try Value.wrap(reference))
  }

  public init(from decoder: any Decoder) throws {
    if let fsDecoder = decoder as? _FirestoreValueDecoder {
      guard let ref = fsDecoder.documentReference else {
        throw FirestoreDecodingError.decodingIsNotSupported(
          "Could not find DocumentReference. DocumentID values can only be decoded with Firestore.Decoder."
        )
      }
      self.wrappedValue = try Value.wrap(ref)
      return
    }
    throw FirestoreDecodingError.decodingIsNotSupported(
      "DocumentID values can only be decoded with Firestore.Decoder."
    )
  }

  public func encode(to encoder: any Encoder) throws {
    // Omitted when encoded by Firestore.Encoder (intercepted in keyed container).
    if encoder is _FirestoreValueEncoder {
      return
    }
    throw FirestoreEncodingError.encodingIsNotSupported(
      "DocumentID values can only be encoded with Firestore.Encoder."
    )
  }
}

extension DocumentID: Equatable where Value: Equatable {}
extension DocumentID: Hashable where Value: Hashable {}
extension DocumentID: Sendable where Value: Sendable {}

public protocol ServerTimestampWrappable {
  static func wrap(_ timestamp: Timestamp) throws -> Self
  static func unwrap(_ value: Self) throws -> Timestamp
}

extension Date: ServerTimestampWrappable {
  public static func wrap(_ timestamp: Timestamp) throws -> Date {
    timestamp.dateValue()
  }

  public static func unwrap(_ value: Date) throws -> Timestamp {
    Timestamp(date: value)
  }
}

extension Timestamp: ServerTimestampWrappable {
  public static func wrap(_ timestamp: Timestamp) throws -> Self {
    #if canImport(FirebaseCore)
    return timestamp as! Self
    #else
    return timestamp
    #endif
  }

  public static func unwrap(_ value: Timestamp) throws -> Timestamp {
    value
  }
}

/// Writes `FieldValue.serverTimestamp()` when `wrappedValue == nil`, or the timestamp value when non-nil.
@propertyWrapper
public struct ServerTimestamp<Value: ServerTimestampWrappable & Codable>: Codable {
  public var wrappedValue: Value?

  public init(wrappedValue: Value?) {
    self.wrappedValue = wrappedValue
  }

  public init(from decoder: any Decoder) throws {
    let container = try decoder.singleValueContainer()
    if container.decodeNil() {
      self.wrappedValue = nil
    } else {
      let ts = try container.decode(Timestamp.self)
      self.wrappedValue = try Value.wrap(ts)
    }
  }

  public func encode(to encoder: any Encoder) throws {
    var container = encoder.singleValueContainer()
    if let val = wrappedValue {
      try container.encode(try Value.unwrap(val))
    } else {
      try container.encode(FieldValue.serverTimestamp())
    }
  }
}

extension ServerTimestamp: Equatable where Value: Equatable {}
extension ServerTimestamp: Hashable where Value: Hashable {}
extension ServerTimestamp: Sendable where Value: Sendable {}

/// Encodes `nil` explicitly as Firestore `null` rather than omitting the key.
@propertyWrapper
public struct ExplicitNull<Value> {
  public var wrappedValue: Value?

  public init(wrappedValue: Value?) {
    self.wrappedValue = wrappedValue
  }
}

extension ExplicitNull: Equatable where Value: Equatable {}
extension ExplicitNull: Hashable where Value: Hashable {}
extension ExplicitNull: Sendable where Value: Sendable {}

extension ExplicitNull: Encodable where Value: Encodable {
  public func encode(to encoder: any Encoder) throws {
    var container = encoder.singleValueContainer()
    if let val = wrappedValue {
      try container.encode(val)
    } else {
      try container.encodeNil()
    }
  }
}

extension ExplicitNull: Decodable where Value: Decodable {
  public init(from decoder: any Decoder) throws {
    let container = try decoder.singleValueContainer()
    if container.decodeNil() {
      self.wrappedValue = nil
    } else {
      self.wrappedValue = try container.decode(Value.self)
    }
  }
}

// MARK: - Pass-through Codable Conformances for Native Firestore Types

#if canImport(FirebaseCore)
private protocol _CodableTimestamp: Codable {
  var seconds: Int64 { get }
  var nanoseconds: Int32 { get }
  init(seconds: Int64, nanoseconds: Int32)
}

private enum _TimestampCodingKeys: String, CodingKey {
  case seconds
  case nanoseconds
}

extension _CodableTimestamp {
  public init(from decoder: any Decoder) throws {
    if let fsDec = decoder as? _FirestoreValueDecoder {
      let ts = try fsDec.unboxTimestamp()
      self.init(seconds: ts.seconds, nanoseconds: ts.nanoseconds)
      return
    }
    let c = try decoder.container(keyedBy: _TimestampCodingKeys.self)
    self.init(
      seconds: try c.decode(Int64.self, forKey: .seconds),
      nanoseconds: try c.decode(Int32.self, forKey: .nanoseconds)
    )
  }

  public func encode(to encoder: any Encoder) throws {
    if let fsEnc = encoder as? _FirestoreValueEncoder {
      fsEnc.box(.timestamp(FirestoreCore.Timestamp(seconds: seconds, nanoseconds: nanoseconds)))
      return
    }
    var c = encoder.container(keyedBy: _TimestampCodingKeys.self)
    try c.encode(seconds, forKey: .seconds)
    try c.encode(nanoseconds, forKey: .nanoseconds)
  }
}

extension Timestamp: _CodableTimestamp {}
extension Timestamp: @retroactive Codable {}
#else
extension FirestoreCore.Timestamp: Codable {
  private enum CodingKeys: String, CodingKey { case seconds, nanoseconds }

  public init(from decoder: any Decoder) throws {
    if let fsDec = decoder as? _FirestoreValueDecoder {
      self = try fsDec.unboxTimestamp()
      return
    }
    let c = try decoder.container(keyedBy: CodingKeys.self)
    self.init(
      seconds: try c.decode(Int64.self, forKey: .seconds),
      nanoseconds: try c.decode(Int32.self, forKey: .nanoseconds)
    )
  }

  public func encode(to encoder: any Encoder) throws {
    if let fsEnc = encoder as? _FirestoreValueEncoder {
      fsEnc.box(.timestamp(self))
      return
    }
    var c = encoder.container(keyedBy: CodingKeys.self)
    try c.encode(seconds, forKey: .seconds)
    try c.encode(nanoseconds, forKey: .nanoseconds)
  }
}
#endif

private protocol _CodableGeoPoint: Codable {
  var latitude: Double { get }
  var longitude: Double { get }
  init(latitude: Double, longitude: Double)
}

private enum _GeoPointCodingKeys: String, CodingKey {
  case latitude
  case longitude
}

extension _CodableGeoPoint {
  public init(from decoder: any Decoder) throws {
    if let fsDec = decoder as? _FirestoreValueDecoder {
      let gp = try fsDec.unboxGeoPoint()
      self.init(latitude: gp.latitude, longitude: gp.longitude)
      return
    }
    let c = try decoder.container(keyedBy: _GeoPointCodingKeys.self)
    self.init(
      latitude: try c.decode(Double.self, forKey: .latitude),
      longitude: try c.decode(Double.self, forKey: .longitude)
    )
  }

  public func encode(to encoder: any Encoder) throws {
    if let fsEnc = encoder as? _FirestoreValueEncoder {
      fsEnc.box(.geoPoint(FirestoreCore.GeoPoint(latitude: latitude, longitude: longitude)))
      return
    }
    var c = encoder.container(keyedBy: _GeoPointCodingKeys.self)
    try c.encode(latitude, forKey: .latitude)
    try c.encode(longitude, forKey: .longitude)
  }
}

extension GeoPoint: _CodableGeoPoint {}

private protocol _CodableVectorValue: Codable {
  var array: [Double] { get }
  init(_ array: [Double])
}

extension _CodableVectorValue {
  public init(from decoder: any Decoder) throws {
    if let fsDec = decoder as? _FirestoreValueDecoder {
      let v = try fsDec.unboxVector()
      self.init(v.array)
      return
    }
    let c = try decoder.singleValueContainer()
    self.init(try c.decode([Double].self))
  }

  public func encode(to encoder: any Encoder) throws {
    if let fsEnc = encoder as? _FirestoreValueEncoder {
      fsEnc.box(.vector(FirestoreCore.VectorValue(array)))
      return
    }
    var c = encoder.singleValueContainer()
    try c.encode(array)
  }
}

extension VectorValue: _CodableVectorValue {}

private protocol _CodableDocumentReference: Codable {}

extension _CodableDocumentReference {
  public init(from decoder: any Decoder) throws {
    throw FirestoreDecodingError.decodingIsNotSupported(
      "DocumentReference values can only be decoded with Firestore.Decoder."
    )
  }

  public func encode(to encoder: any Encoder) throws {
    if let fsEnc = encoder as? _FirestoreValueEncoder, let docRef = self as? DocumentReference {
      fsEnc.boxDocumentReference(docRef)
      return
    }
    throw FirestoreEncodingError.encodingIsNotSupported(
      "DocumentReference values can only be encoded with Firestore.Encoder."
    )
  }
}

extension DocumentReference: _CodableDocumentReference {}

extension FieldValue: Encodable {
  public func encode(to encoder: any Encoder) throws {
    if let fsEnc = encoder as? _FirestoreValueEncoder {
      try fsEnc.boxFieldValue(self)
      return
    }
    throw FirestoreEncodingError.encodingIsNotSupported(
      "FieldValue values can only be encoded with Firestore.Encoder."
    )
  }
}

// MARK: - Firestore.Encoder (Direct Encodable -> ObjectValue + FieldTransforms)

extension Firestore {
  public final class Encoder: @unchecked Sendable {
    public enum DateEncodingStrategy {
      case timestamp
      case deferredToDate
      case secondsSince1970
      case millisecondsSince1970
      case iso8601
      case formatted(DateFormatter)
      case custom((Date, any Swift.Encoder) throws -> Void)
    }

    public enum DataEncodingStrategy {
      case blob
      case deferredToData
      case base64
      case custom((Data, any Swift.Encoder) throws -> Void)
    }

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

  public final class Decoder: @unchecked Sendable {
    public enum DateDecodingStrategy {
      case timestamp
      case deferredToDate
      case secondsSince1970
      case millisecondsSince1970
      case iso8601
      case formatted(DateFormatter)
      case custom((any Swift.Decoder) throws -> Date)
    }

    public enum DataDecodingStrategy {
      case blob
      case deferredToData
      case base64
      case custom((any Swift.Decoder) throws -> Data)
    }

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

private struct _StringCodingKey: CodingKey {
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

// MARK: - Codable Convenience APIs on DocumentReference, CollectionReference, DocumentSnapshot, WriteBatch, Transaction

extension DocumentReference {
  public func setData<T: Encodable>(
    from value: T,
    encoder: Firestore.Encoder = Firestore.Encoder(),
    completion: ((Error?) -> Void)? = nil
  ) throws {
    let parsed = try encoder.encodeToParsedData(
      value,
      databaseID: firestore.databaseID,
      allowDelete: false,
      collectMask: false
    )
    enqueueMutation(
      .set(key: key, data: parsed.data, precondition: .none, transforms: parsed.transforms),
      completion: completion
    )
  }

  public func setData<T: Encodable>(
    from value: T,
    merge: Bool,
    encoder: Firestore.Encoder = Firestore.Encoder(),
    completion: ((Error?) -> Void)? = nil
  ) throws {
    if !merge {
      try setData(from: value, encoder: encoder, completion: completion)
      return
    }
    let parsed = try encoder.encodeToParsedData(
      value,
      databaseID: firestore.databaseID,
      allowDelete: true,
      collectMask: true
    )
    enqueueMutation(
      .patch(
        key: key,
        data: parsed.data,
        mask: parsed.fieldMask ?? [],
        precondition: .none,
        transforms: parsed.transforms
      ),
      completion: completion
    )
  }

  public func setData<T: Encodable>(
    from value: T,
    mergeFields: [Any],
    encoder: Firestore.Encoder = Firestore.Encoder(),
    completion: ((Error?) -> Void)? = nil
  ) throws {
    let encoded = try encoder.encode(value)
    setData(encoded, mergeFields: mergeFields, completion: completion)
  }

  public func getDocument<T: Decodable>(
    as type: T.Type,
    with serverTimestampBehavior: ServerTimestampBehavior = .none,
    decoder: Firestore.Decoder = .init(),
    source: FirestoreSource = .default,
    completion: @escaping (Result<T, Error>) -> Void
  ) {
    getDocument(source: source) { snapshot, error in
      guard let snapshot else {
        completion(.failure(error ?? FirestoreErrorCode.unknown.makeNSError(description: "Unknown getDocument error.")))
        return
      }
      let result = Result {
        try snapshot.data(as: T.self, with: serverTimestampBehavior, decoder: decoder)
      }
      completion(result)
    }
  }

  public func getDocument<T: Decodable>(
    as type: T.Type,
    with serverTimestampBehavior: ServerTimestampBehavior = .none,
    decoder: Firestore.Decoder = .init(),
    source: FirestoreSource = .default
  ) async throws -> T {
    let snap = try await getDocument(source: source)
    return try snap.data(as: type, with: serverTimestampBehavior, decoder: decoder)
  }
}

extension CollectionReference {
  @discardableResult
  public func addDocument<T: Encodable>(
    from value: T,
    encoder: Firestore.Encoder = Firestore.Encoder(),
    completion: ((Error?) -> Void)? = nil
  ) throws -> DocumentReference {
    let ref = document()
    try ref.setData(from: value, encoder: encoder, completion: completion)
    return ref
  }
}

extension DocumentSnapshot {
  public func data<T: Decodable>(
    as type: T.Type,
    with serverTimestampBehavior: ServerTimestampBehavior = .none,
    decoder: Firestore.Decoder = Firestore.Decoder()
  ) throws -> T {
    guard let doc = document, doc.isFoundDocument else {
      throw DecodingError.valueNotFound(
        type,
        DecodingError.Context(
          codingPath: [],
          debugDescription: "Document \(key.canonicalString) does not exist."
        )
      )
    }
    return try decoder.decode(
      type,
      from: doc.data,
      firestore: firestore,
      documentReference: reference,
      serverTimestampBehavior: serverTimestampBehavior
    )
  }
}

extension WriteBatch {
  @discardableResult
  public func setData<T: Encodable>(
    from value: T,
    forDocument doc: DocumentReference,
    encoder: Firestore.Encoder = Firestore.Encoder()
  ) throws -> WriteBatch {
    let parsed = try encoder.encodeToParsedData(
      value,
      databaseID: doc.firestore.databaseID,
      allowDelete: false,
      collectMask: false
    )
    appendParsedMutation(
      .set(key: doc.key, data: parsed.data, precondition: .none, transforms: parsed.transforms)
    )
    return self
  }

  @discardableResult
  public func setData<T: Encodable>(
    from value: T,
    forDocument doc: DocumentReference,
    merge: Bool,
    encoder: Firestore.Encoder = Firestore.Encoder()
  ) throws -> WriteBatch {
    if !merge {
      return try setData(from: value, forDocument: doc, encoder: encoder)
    }
    let parsed = try encoder.encodeToParsedData(
      value,
      databaseID: doc.firestore.databaseID,
      allowDelete: true,
      collectMask: true
    )
    appendParsedMutation(
      .patch(
        key: doc.key,
        data: parsed.data,
        mask: parsed.fieldMask ?? [],
        precondition: .none,
        transforms: parsed.transforms
      )
    )
    return self
  }

  @discardableResult
  public func setData<T: Encodable>(
    from value: T,
    forDocument doc: DocumentReference,
    mergeFields: [Any],
    encoder: Firestore.Encoder = Firestore.Encoder()
  ) throws -> WriteBatch {
    let encoded = try encoder.encode(value)
    return setData(encoded, forDocument: doc, mergeFields: mergeFields)
  }
}

extension Transaction {
  @discardableResult
  public func setData<T: Encodable>(
    from value: T,
    forDocument doc: DocumentReference,
    encoder: Firestore.Encoder = Firestore.Encoder()
  ) throws -> Transaction {
    let parsed = try encoder.encodeToParsedData(
      value,
      databaseID: doc.firestore.databaseID,
      allowDelete: false,
      collectMask: false
    )
    recordSet(
      key: doc.key,
      data: parsed.data,
      mergeMask: nil,
      transforms: parsed.transforms
    )
    return self
  }

  @discardableResult
  public func setData<T: Encodable>(
    from value: T,
    forDocument doc: DocumentReference,
    merge: Bool,
    encoder: Firestore.Encoder = Firestore.Encoder()
  ) throws -> Transaction {
    if !merge {
      return try setData(from: value, forDocument: doc, encoder: encoder)
    }
    let parsed = try encoder.encodeToParsedData(
      value,
      databaseID: doc.firestore.databaseID,
      allowDelete: true,
      collectMask: true
    )
    recordSet(
      key: doc.key,
      data: parsed.data,
      mergeMask: parsed.fieldMask ?? [],
      transforms: parsed.transforms
    )
    return self
  }

  @discardableResult
  public func setData<T: Encodable>(
    from value: T,
    forDocument doc: DocumentReference,
    mergeFields: [Any],
    encoder: Firestore.Encoder = Firestore.Encoder()
  ) throws -> Transaction {
    let encoded = try encoder.encode(value)
    return setData(encoded, forDocument: doc, mergeFields: mergeFields)
  }
}
