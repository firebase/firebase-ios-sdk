import CoreFoundation
internal import FirestoreCore
import Foundation

// MARK: - UserDataConverter Scalar, Decoding & Swift Value Conversion

extension UserDataConverter {
  static let defaultDatabaseID = DatabaseID(projectID: "default", databaseID: "(default)")
  private static let bsonBinaryMapKey = RawUTF8Key("__binary__")

  /// Encodes `Blob` matching `FSTUserDataReader.mm:parseBlob:`: subtype 0 becomes raw `.bytes`,
  /// while non-zero BSON binary subtypes prepend the 1-byte subtype inside a `{"__binary__": ...}`
  /// map value.
  static func encodeBlob(_ blob: Blob) -> FirestoreValue {
    if blob.subtype == 0 {
      return .bytes(blob.bytes)
    }
    var concat = Data(capacity: 1 + blob.bytes.count)
    concat.append(blob.subtype)
    concat.append(blob.bytes)
    return .map([bsonBinaryMapKey: .bytes(concat)])
  }

  /// Decodes a `{"__binary__": <subtype + bytes>}` map matching
  /// `FSTUserDataWriter.mm:convertedBsonBinaryData:`.
  static func decodeBsonBinaryMap(_ map: [RawUTF8Key: FirestoreValue]) -> Blob? {
    guard map.count == 1,
          case let .bytes(concat) = map[bsonBinaryMapKey],
          let subtype = concat.first,
          subtype != 0 else {
      return nil
    }
    return Blob(bsonBinary: Data(concat.dropFirst()), subtype: subtype)
  }

  private static func parseNSNumber(_ num: NSNumber, path: [String]?) throws -> FirestoreValue {
    if CFGetTypeID(num) == CFBooleanGetTypeID() {
      return .boolean(num.boolValue)
    }
    if let decNum = num as? NSDecimalNumber {
      return .double(decNum.doubleValue)
    }
    let objCType = String(cString: num.objCType)
    if objCType == "f" || objCType == "d" {
      return .double(num.doubleValue)
    }
    if objCType == "Q" || objCType == "L" {
      let value = num.uint64Value
      if value > UInt64(Int64.max) {
        throw FirestoreErrorCode.invalidArgument.makeNSError(
          description: withFieldSuffix("NSNumber (\(value)) is too large", path: path)
        )
      }
    }
    return .integer(num.int64Value)
  }

  static func parseScalarDataValue(_ raw: Any,
                                   path: [String]?,
                                   databaseID: DatabaseID) throws -> FirestoreValue? {
    if raw is NSNull { return .null }
    // Check Swift Bool (exact dynamic type, not NSNumber(value: 0/1)) BEFORE NSNumber.
    if type(of: raw) == Bool.self, let b = raw as? Bool { return .boolean(b) }
    if let dec = raw as? Decimal {
      return .double(NSDecimalNumber(decimal: dec).doubleValue)
    }
    if let num = raw as? NSNumber {
      return try parseNSNumber(num, path: path)
    }
    if let i = raw as? Int { return .integer(Int64(i)) }
    if let i = raw as? Int64 { return .integer(i) }
    if let u = raw as? UInt {
      guard let i = Int64(exactly: u) else {
        throw FirestoreErrorCode.invalidArgument.makeNSError(
          description: withFieldSuffix("Integer (\(u)) is too large", path: path)
        )
      }
      return .integer(i)
    }
    if let u = raw as? UInt64 {
      guard let i = Int64(exactly: u) else {
        throw FirestoreErrorCode.invalidArgument.makeNSError(
          description: withFieldSuffix("Integer (\(u)) is too large", path: path)
        )
      }
      return .integer(i)
    }
    if let d = raw as? Double { return .double(d) }
    if let f = raw as? Float { return .double(Double(f)) }
    if let s = raw as? String { return .string(s) }
    if let data = raw as? Data { return .bytes(data) }
    if let blob = raw as? Blob {
      return encodeBlob(blob)
    }
    if let ts = raw as? Timestamp {
      return .timestamp(truncateTimestampToMicroseconds(toCoreTimestamp(ts)))
    }
    if let coreTS = raw as? FirestoreCore.Timestamp {
      return .timestamp(truncateTimestampToMicroseconds(coreTS))
    }
    if let date = raw as? Date {
      return .timestamp(toCoreTimestamp(Timestamp(date: date)))
    }
    if let gp = raw as? GeoPoint { return .geoPoint(gp.coreGeoPoint) }
    if let coreGP = raw as? FirestoreCore.GeoPoint { return .geoPoint(coreGP) }
    if let vec = raw as? VectorValue { return .vector(vec.coreVector) }
    if let coreVec = raw as? FirestoreCore.VectorValue { return .vector(coreVec) }
    if let docRef = raw as? DocumentReference {
      if docRef.firestore.databaseID != databaseID {
        throw FirestoreErrorCode.invalidArgument.makeNSError(
          description: withFieldSuffix(
            "Document Reference is for database \(docRef.firestore.databaseID.projectID)/\(docRef.firestore.databaseID.databaseID) but should be for database \(databaseID.projectID)/\(databaseID.databaseID)",
            path: path
          )
        )
      }
      return .reference(
        DocumentReferenceValue(databaseID: docRef.firestore.databaseID, key: docRef.key)
      )
    }
    return nil
  }

  typealias PassthroughReferenceMap = [DocumentReferenceValue: DocumentReference]

  static func parseValueForDecoding(_ raw: Any,
                                    databaseID: DatabaseID,
                                    passthroughRefs: inout PassthroughReferenceMap,
                                    depth: Int = 0) throws -> FirestoreValue {
    guard depth <= maxNestingDepth else {
      throw FirestoreErrorCode.invalidArgument.makeNSError(
        description: "Invalid data. Nested data exceeded maximum depth of \(maxNestingDepth)."
      )
    }
    if raw is NSNull {
      return .null
    }
    if type(of: raw) == Bool.self, let b = raw as? Bool {
      return .boolean(b)
    }
    if let dec = raw as? Decimal {
      return .double(NSDecimalNumber(decimal: dec).doubleValue)
    }
    if let num = raw as? NSNumber {
      return try parseNSNumber(num, path: nil)
    }
    if let i = raw as? Int { return .integer(Int64(i)) }
    if let i = raw as? Int64 { return .integer(i) }
    if let u = raw as? UInt {
      guard let i = Int64(exactly: u) else {
        throw FirestoreErrorCode.invalidArgument.makeNSError(
          description: "Integer (\(u)) is too large."
        )
      }
      return .integer(i)
    }
    if let u = raw as? UInt64 {
      guard let i = Int64(exactly: u) else {
        throw FirestoreErrorCode.invalidArgument.makeNSError(
          description: "Integer (\(u)) is too large."
        )
      }
      return .integer(i)
    }
    if let d = raw as? Double { return .double(d) }
    if let f = raw as? Float { return .double(Double(f)) }
    if let s = raw as? String { return .string(s) }
    if let data = raw as? Data { return .bytes(data) }
    if let blob = raw as? Blob {
      return encodeBlob(blob)
    }
    if let ts = raw as? Timestamp { return .timestamp(toCoreTimestamp(ts)) }
    if let coreTS = raw as? FirestoreCore.Timestamp { return .timestamp(coreTS) }
    if let date = raw as? Date { return .timestamp(toCoreTimestamp(Timestamp(date: date))) }
    if let gp = raw as? GeoPoint { return .geoPoint(gp.coreGeoPoint) }
    if let coreGP = raw as? FirestoreCore.GeoPoint { return .geoPoint(coreGP) }
    if let vec = raw as? VectorValue { return .vector(vec.coreVector) }
    if let coreVec = raw as? FirestoreCore.VectorValue { return .vector(coreVec) }
    if let docRef = raw as? DocumentReference {
      let refVal = DocumentReferenceValue(databaseID: docRef.firestore.databaseID, key: docRef.key)
      passthroughRefs[refVal] = docRef
      return .reference(refVal)
    }
    if let arr = raw as? [Any] {
      let mapped = try arr.map {
        try parseValueForDecoding(
          $0,
          databaseID: databaseID,
          passthroughRefs: &passthroughRefs,
          depth: depth + 1
        )
      }
      return .array(mapped)
    }
    if let dict = raw as? [String: Any] {
      var out: [RawUTF8Key: FirestoreValue] = [:]
      out.reserveCapacity(dict.count)
      for (k, v) in dict {
        out[RawUTF8Key(k)] = try parseValueForDecoding(
          v,
          databaseID: databaseID,
          passthroughRefs: &passthroughRefs,
          depth: depth + 1
        )
      }
      return .map(out)
    }
    let mirror = Mirror(reflecting: raw)
    if mirror.displayStyle == .optional {
      if mirror.children.isEmpty {
        return .null
      }
      if let unwrapped = mirror.children.first?.value {
        return try parseValueForDecoding(
          unwrapped,
          databaseID: databaseID,
          passthroughRefs: &passthroughRefs,
          depth: depth + 1
        )
      }
    }
    throw FirestoreDecodingError.decodingIsNotSupported(
      "Unsupported value type for Firestore.Decoder: \(type(of: raw))."
    )
  }

  static func toSwiftValue(_ value: FirestoreValue,
                           firestore: Firestore?,
                           serverTimestampBehavior: ServerTimestampBehavior = .none,
                           depth: Int = 0) -> Any {
    guard depth <= maxNestingDepth else {
      return NSNull()
    }
    switch value {
    case .null:
      return NSNull()
    case let .boolean(b):
      return b
    case let .integer(i):
      return NSNumber(value: i)
    case let .double(d):
      return NSNumber(value: d)
    case let .timestamp(ts):
      return toPublicTimestamp(ts)
    case let .serverTimestamp(localWriteTime, previousValue):
      switch serverTimestampBehavior {
      case .none:
        return NSNull()
      case .estimate:
        return toPublicTimestamp(localWriteTime)
      case .previous:
        if let prev = previousValue {
          return toSwiftValue(
            prev,
            firestore: firestore,
            serverTimestampBehavior: .previous,
            depth: depth + 1
          )
        }
        return NSNull()
      }
    case let .string(s):
      return s
    case let .bytes(data):
      return data
    case let .reference(ref):
      if let firestore {
        return DocumentReference(firestore: firestore, key: ref.key)
      }
      return ref.key.canonicalString
    case let .geoPoint(gp):
      return GeoPoint(core: gp)
    case let .array(arr):
      return arr.map {
        toSwiftValue(
          $0,
          firestore: firestore,
          serverTimestampBehavior: serverTimestampBehavior,
          depth: depth + 1
        )
      }
    case let .vector(vec):
      return VectorValue(core: vec)
    case let .map(map):
      if let bsonBlob = decodeBsonBinaryMap(map) {
        return bsonBlob
      }
      var out: [String: Any] = [:]
      out.reserveCapacity(map.count)
      for (k, v) in map {
        out[k.rawValue] = toSwiftValue(
          v,
          firestore: firestore,
          serverTimestampBehavior: serverTimestampBehavior,
          depth: depth + 1
        )
      }
      return out
    }
  }
}
