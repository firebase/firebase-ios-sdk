import CoreFoundation
#if canImport(FirebaseCore)
@_exported import class FirebaseCore.Timestamp
#endif
internal import FirestoreCore
import Foundation


// MARK: - UserDataConverter (Public Swift/ObjC Values <-> FirestoreValue / Mutations)

struct ParsedSetData {
  let data: ObjectValue
  let fieldMask: Set<FirestoreCore.FieldPath>?
  let transforms: [FieldTransform]
}

enum UserDataConverter {
  private static func withFieldSuffix(_ message: String, path: [String]) -> String {
    guard !path.isEmpty else { return message }
    return "\(message) (found in field \(FirestoreCore.FieldPath(path).serverFormatString))"
  }

  static func parseDottedFieldPath(_ raw: String) throws -> FirestoreCore.FieldPath {
    if raw.isEmpty || raw.hasPrefix(".") || raw.hasSuffix(".") || raw.contains("..") {
      throw FirestoreErrorCode.invalidArgument.makeNSError(
        description: "Invalid field path (\(raw)). Paths must not be empty, begin with '.', end with '.', or contain '..'"
      )
    }
    if raw == "__name__" { return .keyFieldPath }
    let badChars = CharacterSet(charactersIn: "~*/[]")
    if raw.rangeOfCharacter(from: badChars) != nil {
      throw FirestoreErrorCode.invalidArgument.makeNSError(
        description: "Invalid field path (\(raw)). Paths must not contain '~', '*', '/', '[', or ']'"
      )
    }
    return FirestoreCore.FieldPath(raw.split(separator: ".", omittingEmptySubsequences: false).map(String.init))
  }

  static func parseSetData(
    _ input: [String: Any],
    databaseID: DatabaseID
  ) throws -> ParsedSetData {
    var transforms: [FieldTransform] = []
    var mask = Set<FirestoreCore.FieldPath>()
    let mapVal = try parseMap(
      input,
      path: [],
      allowDelete: false,
      collectMask: false,
      databaseID: databaseID,
      mask: &mask,
      transforms: &transforms
    )
    return ParsedSetData(data: ObjectValue(mapVal), fieldMask: nil, transforms: transforms)
  }

  static func parseMergeData(
    _ input: [String: Any],
    mergeFields: [Any]? = nil,
    databaseID: DatabaseID
  ) throws -> ParsedSetData {
    var transforms: [FieldTransform] = []
    var collectedMask = Set<FirestoreCore.FieldPath>()
    let mapVal = try parseMap(
      input,
      path: [],
      allowDelete: true,
      collectMask: true,
      databaseID: databaseID,
      mask: &collectedMask,
      transforms: &transforms
    )
    let fullObject = ObjectValue(mapVal)
    if let mergeFields {
      var explicitMask = Set<FirestoreCore.FieldPath>()
      for rawField in mergeFields {
        let fp: FirestoreCore.FieldPath
        if let s = rawField as? String {
          fp = try parseDottedFieldPath(s)
        } else if let f = rawField as? FieldPath {
          fp = f.corePath
        } else if let f = rawField as? FirestoreCore.FieldPath {
          fp = f
        } else {
          throw FirestoreErrorCode.invalidArgument.makeNSError(
            description: "mergeFields elements must be String or FieldPath."
          )
        }
        explicitMask.insert(fp)
      }
      // Keep only data fields and transforms covered by explicitMask.
      var filteredObj = ObjectValue()
      var filteredMask = Set<FirestoreCore.FieldPath>()
      for fp in explicitMask {
        if let val = fullObject.value(for: fp) {
          filteredObj.set(val, at: fp)
          filteredMask.insert(fp)
        } else if collectedMask.contains(fp) {
          // Delete sentinel at fp.
          filteredMask.insert(fp)
        } else if transforms.contains(where: { $0.fieldPath == fp }) {
          // Transform sentinel at fp (no mask entry needed unless also value).
        } else {
          throw FirestoreErrorCode.invalidArgument.makeNSError(
            description: "Field '\(fp.serverFormatString)' is specified in your field mask but missing from your input data."
          )
        }
      }
      let filteredTransforms = transforms.filter { tf in
        explicitMask.contains { maskPath in
          tf.fieldPath.segments.starts(with: maskPath.segments)
        }
      }
      return ParsedSetData(data: filteredObj, fieldMask: filteredMask, transforms: filteredTransforms)
    }
    return ParsedSetData(data: fullObject, fieldMask: collectedMask, transforms: transforms)
  }

  static func validateFieldName(_ name: String, path: [String]) throws {
    if name.isEmpty {
      throw FirestoreErrorCode.invalidArgument.makeNSError(
        description: "Invalid data. Document fields must not be empty (found in field ``)"
      )
    }
    if name.count >= 4 && name.hasPrefix("__") && name.hasSuffix("__") {
      let fullPath = FirestoreCore.FieldPath(path).serverFormatString
      throw FirestoreErrorCode.invalidArgument.makeNSError(
        description: "Invalid data. Document fields cannot begin and end with \"__\" (found in field \(fullPath))"
      )
    }
  }

  static func validateFieldPathForWrite(_ fp: FirestoreCore.FieldPath) throws {
    for seg in fp.segments {
      try validateFieldName(seg, path: fp.segments)
    }
  }

  static func parseUpdateData(
    _ input: [AnyHashable: Any],
    databaseID: DatabaseID
  ) throws -> (data: ObjectValue, mask: Set<FirestoreCore.FieldPath>, transforms: [FieldTransform]) {
    var obj = ObjectValue()
    var mask = Set<FirestoreCore.FieldPath>()
    var transforms: [FieldTransform] = []

    for (rawKey, rawValue) in input {
      let fp: FirestoreCore.FieldPath
      if let s = rawKey as? String {
        fp = try parseDottedFieldPath(s)
      } else if let f = rawKey as? FieldPath {
        fp = f.corePath
      } else if let f = rawKey as? FirestoreCore.FieldPath {
        fp = f
      } else {
        throw FirestoreErrorCode.invalidArgument.makeNSError(
          description: "Dictionary keys in updateData: must be NSStrings or FIRFieldPaths."
        )
      }
      try validateFieldPathForWrite(fp)

      if let fv = rawValue as? FieldValue {
        switch fv.kind {
        case .delete:
          mask.insert(fp)
        case .serverTimestamp:
          transforms.append(FieldTransform(fieldPath: fp, operation: .serverTimestamp))
        case .doubleIncrement(let d):
          transforms.append(FieldTransform(fieldPath: fp, operation: .increment(.double(d))))
        case .integerIncrement(let i):
          transforms.append(FieldTransform(fieldPath: fp, operation: .increment(.integer(i))))
        case .doubleMinimum(let d):
          transforms.append(FieldTransform(fieldPath: fp, operation: .minimum(.double(d))))
        case .integerMinimum(let i):
          transforms.append(FieldTransform(fieldPath: fp, operation: .minimum(.integer(i))))
        case .doubleMaximum(let d):
          transforms.append(FieldTransform(fieldPath: fp, operation: .maximum(.double(d))))
        case .integerMaximum(let i):
          transforms.append(FieldTransform(fieldPath: fp, operation: .maximum(.integer(i))))
        case .arrayUnion(let elems):
          let vals = try elems.map { try parseArrayTransformElement($0.value, databaseID: databaseID) }
          transforms.append(FieldTransform(fieldPath: fp, operation: .arrayUnion(vals)))
        case .arrayRemove(let elems):
          let vals = try elems.map { try parseArrayTransformElement($0.value, databaseID: databaseID) }
          transforms.append(FieldTransform(fieldPath: fp, operation: .arrayRemove(vals)))
        }
      } else {
        var nestedMask = Set<FirestoreCore.FieldPath>()
        if let parsed = try parseDataValue(
          rawValue,
          path: fp.segments,
          allowDelete: false,
          isNestedInUpdate: true,
          inQuery: false,
          collectMask: false,
          inArray: false,
          databaseID: databaseID,
          mask: &nestedMask,
          transforms: &transforms
        ) {
          obj.set(parsed, at: fp)
          mask.insert(fp)
        }
      }
    }
    return (obj, mask, transforms)
  }

  static func parseArrayTransformElement(_ raw: Any, databaseID: DatabaseID) throws -> FirestoreValue {
    var mask = Set<FirestoreCore.FieldPath>()
    var transforms: [FieldTransform] = []
    guard
      let val = try parseDataValue(
        raw,
        path: [],
        allowDelete: false,
        isNestedInUpdate: false,
        inQuery: false,
        collectMask: false,
        inArray: true,
        databaseID: databaseID,
        mask: &mask,
        transforms: &transforms
      ), transforms.isEmpty
    else {
      throw FirestoreErrorCode.invalidArgument.makeNSError(
        description: "FieldValue sentinels cannot be used inside array transforms."
      )
    }
    return val
  }

  static func parseQueryValue(_ raw: Any, databaseID: DatabaseID) throws -> FirestoreValue {
    var mask = Set<FirestoreCore.FieldPath>()
    var transforms: [FieldTransform] = []
    guard
      let val = try parseDataValue(
        raw,
        path: [],
        allowDelete: false,
        isNestedInUpdate: false,
        inQuery: true,
        collectMask: false,
        inArray: false,
        databaseID: databaseID,
        mask: &mask,
        transforms: &transforms
      ), transforms.isEmpty
    else {
      throw FirestoreErrorCode.invalidArgument.makeNSError(
        description: "FieldValue sentinels cannot be used inside queries or array transforms."
      )
    }
    return val
  }

  static func parseValueForDecoding(
    _ raw: Any,
    databaseID: DatabaseID,
    passthroughRefs: inout [DocumentReferenceValue: DocumentReference]
  ) throws -> FirestoreValue {
    if raw is NSNull {
      return .null
    }
    if type(of: raw) == Bool.self, let b = raw as? Bool {
      return .boolean(b)
    }
    if let num = raw as? NSNumber {
      if CFGetTypeID(num) == CFBooleanGetTypeID() {
        return .boolean(num.boolValue)
      }
      let objCType = String(cString: num.objCType)
      if objCType == "f" || objCType == "d" {
        return .double(num.doubleValue)
      }
      return .integer(num.int64Value)
    }
    if let i = raw as? Int { return .integer(Int64(i)) }
    if let i = raw as? Int64 { return .integer(i) }
    if let d = raw as? Double { return .double(d) }
    if let f = raw as? Float { return .double(Double(f)) }
    if let s = raw as? String { return .string(s) }
    if let data = raw as? Data { return .bytes(data) }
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
        try parseValueForDecoding($0, databaseID: databaseID, passthroughRefs: &passthroughRefs)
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
          passthroughRefs: &passthroughRefs
        )
      }
      return .map(out)
    }
    throw FirestoreDecodingError.decodingIsNotSupported(
      "Unsupported value type for Firestore.Decoder: \(type(of: raw))."
    )
  }

  static func parseDocumentKeyFilterValue(
    _ raw: Any,
    op: FilterOperator,
    databaseID: DatabaseID,
    collectionPath: ResourcePath,
    isCollectionGroup: Bool
  ) throws -> FirestoreValue {
    if op == .arrayContains || op == .arrayContainsAny {
      throw FirestoreErrorCode.invalidArgument.makeNSError(
        description: "Invalid query. You can't perform arrayContains queries on document ID since document IDs are not arrays."
      )
    }
    if op == .in || op == .notIn {
      let opLabel = (op == .in) ? "in" : "notIn"
      guard let arr = raw as? [Any], !arr.isEmpty else {
        throw FirestoreErrorCode.invalidArgument.makeNSError(
          description: "Invalid Query. A non-empty array is required for '\(opLabel)' filters."
        )
      }
      let refs = try arr.map {
        try parseSingleDocumentKeyValue(
          $0,
          databaseID: databaseID,
          collectionPath: collectionPath,
          isCollectionGroup: isCollectionGroup
        )
      }
      return .array(refs)
    }
    return try parseSingleDocumentKeyValue(
      raw,
      databaseID: databaseID,
      collectionPath: collectionPath,
      isCollectionGroup: isCollectionGroup
    )
  }

  static func parseSingleDocumentKeyValue(
    _ raw: Any,
    databaseID: DatabaseID,
    collectionPath: ResourcePath,
    isCollectionGroup: Bool,
    forOrderByBound: Bool = false
  ) throws -> FirestoreValue {
    if !forOrderByBound, let docRef = raw as? DocumentReference {
      return .reference(DocumentReferenceValue(databaseID: docRef.firestore.databaseID, key: docRef.key))
    }
    if let str = raw as? String {
      guard !str.isEmpty else {
        throw FirestoreErrorCode.invalidArgument.makeNSError(
          description: "Invalid query. When querying by document ID you must provide a valid document ID, but it was an empty string."
        )
      }
      if isCollectionGroup {
        let rp = try ResourcePath.parse(str)
        guard rp.segments.count % 2 == 0, !rp.segments.isEmpty else {
          if forOrderByBound {
            throw FirestoreErrorCode.invalidArgument.makeNSError(
              description: "Invalid query. When querying a collection group and ordering by document ID, you must pass a value that results in a valid document path, but '\(str)' is not because it contains an odd number of segments."
            )
          }
          throw FirestoreErrorCode.invalidArgument.makeNSError(
            description: "Invalid query. When querying a collection group by document ID, the value provided must result in a valid document path, but '\(str)' is not because it has an odd number of segments."
          )
        }
        return .reference(DocumentReferenceValue(databaseID: databaseID, key: DocumentKey(path: rp)))
      } else {
        if str.contains("/") {
          if forOrderByBound {
            throw FirestoreErrorCode.invalidArgument.makeNSError(
              description: "Invalid query. When querying a collection and ordering by document ID, you must pass a plain document ID, but '\(str)' contains a slash."
            )
          }
          throw FirestoreErrorCode.invalidArgument.makeNSError(
            description: "Invalid query. When querying a collection by document ID you must provide a plain document ID, but '\(str)' contains a '/' character."
          )
        }
        let rp = ResourcePath(collectionPath.segments + [str])
        return .reference(DocumentReferenceValue(databaseID: databaseID, key: DocumentKey(path: rp)))
      }
    }
    if forOrderByBound {
      throw FirestoreErrorCode.invalidArgument.makeNSError(
        description: "Invalid query. Expected a string for the document ID."
      )
    }
    throw FirestoreErrorCode.invalidArgument.makeNSError(
      description: "Invalid query. When querying by document ID you must provide a valid string or DocumentReference, but it was of type: \(type(of: raw))"
    )
  }

  private static func parseMap(
    _ dict: [String: Any],
    path: [String],
    allowDelete: Bool,
    isNestedInUpdate: Bool = false,
    inQuery: Bool = false,
    collectMask: Bool,
    databaseID: DatabaseID,
    mask: inout Set<FirestoreCore.FieldPath>,
    transforms: inout [FieldTransform]
  ) throws -> [RawUTF8Key: FirestoreValue] {
    if dict.isEmpty && collectMask && !path.isEmpty {
      mask.insert(FirestoreCore.FieldPath(path))
      return [:]
    }
    var out: [RawUTF8Key: FirestoreValue] = [:]
    out.reserveCapacity(dict.count)
    for (k, v) in dict {
      let childPath = path + [k]
      if !inQuery {
        try validateFieldName(k, path: childPath)
      }
      if let parsed = try parseDataValue(
        v,
        path: childPath,
        allowDelete: allowDelete,
        isNestedInUpdate: isNestedInUpdate,
        inQuery: inQuery,
        collectMask: collectMask,
        inArray: false,
        databaseID: databaseID,
        mask: &mask,
        transforms: &transforms
      ) {
        out[RawUTF8Key(k)] = parsed
      }
    }
    return out
  }

  private static func parseDataValue(
    _ raw: Any,
    path: [String],
    allowDelete: Bool,
    isNestedInUpdate: Bool = false,
    inQuery: Bool = false,
    collectMask: Bool,
    inArray: Bool,
    databaseID: DatabaseID,
    mask: inout Set<FirestoreCore.FieldPath>,
    transforms: inout [FieldTransform]
  ) throws -> FirestoreValue? {
    if let fv = raw as? FieldValue {
      try parseFieldValueSentinel(
        fv,
        path: path,
        allowDelete: allowDelete,
        isNestedInUpdate: isNestedInUpdate,
        inQuery: inQuery,
        inArray: inArray,
        databaseID: databaseID,
        mask: &mask,
        transforms: &transforms
      )
      return nil
    }

    if let scalar = try parseScalarDataValue(raw, path: path, databaseID: databaseID) {
      if collectMask && !path.isEmpty { mask.insert(FirestoreCore.FieldPath(path)) }
      return scalar
    }

    if let arr = raw as? [Any] {
      guard !inArray else {
        throw FirestoreErrorCode.invalidArgument.makeNSError(
          description: "Nested arrays are not supported"
        )
      }
      var parsedElems: [FirestoreValue] = []
      parsedElems.reserveCapacity(arr.count)
      for elem in arr {
        if let v = try parseDataValue(
          elem,
          path: path,
          allowDelete: false,
          isNestedInUpdate: isNestedInUpdate,
          inQuery: inQuery,
          collectMask: false,
          inArray: true,
          databaseID: databaseID,
          mask: &mask,
          transforms: &transforms
        ) {
          parsedElems.append(v)
        }
      }
      if collectMask && !path.isEmpty { mask.insert(FirestoreCore.FieldPath(path)) }
      return .array(parsedElems)
    }

    if let dict = raw as? [String: Any] {
      let nested = try parseMap(
        dict,
        path: path,
        allowDelete: allowDelete,
        isNestedInUpdate: isNestedInUpdate,
        inQuery: inQuery,
        collectMask: collectMask,
        databaseID: databaseID,
        mask: &mask,
        transforms: &transforms
      )
      return .map(nested)
    }

    // Support Optional<Any> holding nil when passed via Swift dictionary literals.
    let mirror = Mirror(reflecting: raw)
    if mirror.displayStyle == .optional {
      if mirror.children.isEmpty {
        if collectMask && !path.isEmpty { mask.insert(FirestoreCore.FieldPath(path)) }
        return .null
      }
      if let unwrapped = mirror.children.first?.value {
        return try parseDataValue(
          unwrapped,
          path: path,
          allowDelete: allowDelete,
          isNestedInUpdate: isNestedInUpdate,
          inQuery: inQuery,
          collectMask: collectMask,
          inArray: inArray,
          databaseID: databaseID,
          mask: &mask,
          transforms: &transforms
        )
      }
    }

    throw FirestoreErrorCode.invalidArgument.makeNSError(
      description: withFieldSuffix("Unsupported type: \(type(of: raw))", path: path)
    )
  }

  private static func parseFieldValueSentinel(
    _ fv: FieldValue,
    path: [String],
    allowDelete: Bool,
    isNestedInUpdate: Bool,
    inQuery: Bool,
    inArray: Bool,
    databaseID: DatabaseID,
    mask: inout Set<FirestoreCore.FieldPath>,
    transforms: inout [FieldTransform]
  ) throws {
    if inQuery {
      throw FirestoreErrorCode.invalidArgument.makeNSError(
        description: withFieldSuffix("\(fv.methodName) can only be used with updateData() and setData()", path: path)
      )
    }
    guard !inArray else {
      throw FirestoreErrorCode.invalidArgument.makeNSError(
        description: withFieldSuffix("\(fv.methodName) cannot be used inside of an array", path: path)
      )
    }
    let fp = FirestoreCore.FieldPath(path)
    switch fv.kind {
    case .delete:
      guard allowDelete else {
        if isNestedInUpdate {
          throw FirestoreErrorCode.invalidArgument.makeNSError(
            description: withFieldSuffix("FieldValue.delete() can only appear at the top level of your update data", path: path)
          )
        }
        throw FirestoreErrorCode.invalidArgument.makeNSError(
          description: withFieldSuffix("FieldValue.delete() can only be used with updateData() and setData() with merge:true", path: path)
        )
      }
      mask.insert(fp)
    case .serverTimestamp:
      transforms.append(FieldTransform(fieldPath: fp, operation: .serverTimestamp))
    case .doubleIncrement(let d):
      transforms.append(FieldTransform(fieldPath: fp, operation: .increment(.double(d))))
    case .integerIncrement(let i):
      transforms.append(FieldTransform(fieldPath: fp, operation: .increment(.integer(i))))
    case .doubleMinimum(let d):
      transforms.append(FieldTransform(fieldPath: fp, operation: .minimum(.double(d))))
    case .integerMinimum(let i):
      transforms.append(FieldTransform(fieldPath: fp, operation: .minimum(.integer(i))))
    case .doubleMaximum(let d):
      transforms.append(FieldTransform(fieldPath: fp, operation: .maximum(.double(d))))
    case .integerMaximum(let i):
      transforms.append(FieldTransform(fieldPath: fp, operation: .maximum(.integer(i))))
    case .arrayUnion(let elems):
      let vals = try elems.map { try parseArrayTransformElement($0.value, databaseID: databaseID) }
      transforms.append(FieldTransform(fieldPath: fp, operation: .arrayUnion(vals)))
    case .arrayRemove(let elems):
      let vals = try elems.map { try parseArrayTransformElement($0.value, databaseID: databaseID) }
      transforms.append(FieldTransform(fieldPath: fp, operation: .arrayRemove(vals)))
    }
  }

  private static func parseScalarDataValue(
    _ raw: Any,
    path: [String],
    databaseID: DatabaseID
  ) throws -> FirestoreValue? {
    if raw is NSNull { return .null }
    // Check Swift Bool (exact dynamic type, not NSNumber(value: 0/1)) BEFORE NSNumber.
    if type(of: raw) == Bool.self, let b = raw as? Bool { return .boolean(b) }
    if let num = raw as? NSNumber {
      if CFGetTypeID(num) == CFBooleanGetTypeID() { return .boolean(num.boolValue) }
      let objCType = String(cString: num.objCType)
      if objCType == "f" || objCType == "d" { return .double(num.doubleValue) }
      if objCType == "Q" && num.uint64Value > UInt64(Int64.max) {
        throw FirestoreErrorCode.invalidArgument.makeNSError(
          description: withFieldSuffix("NSNumber (\(num)) is too large", path: path)
        )
      }
      return .integer(num.int64Value)
    }
    if let i = raw as? Int { return .integer(Int64(i)) }
    if let i = raw as? Int64 { return .integer(i) }
    if let d = raw as? Double { return .double(d) }
    if let f = raw as? Float { return .double(Double(f)) }
    if let s = raw as? String { return .string(s) }
    if let data = raw as? Data { return .bytes(data) }
    if let ts = raw as? Timestamp { return .timestamp(truncateTimestampToMicroseconds(toCoreTimestamp(ts))) }
    if let coreTS = raw as? FirestoreCore.Timestamp { return .timestamp(truncateTimestampToMicroseconds(coreTS)) }
    if let date = raw as? Date { return .timestamp(truncateTimestampToMicroseconds(toCoreTimestamp(Timestamp(date: date)))) }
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
      return .reference(DocumentReferenceValue(databaseID: docRef.firestore.databaseID, key: docRef.key))
    }
    return nil
  }

  static func toSwiftValue(
    _ value: FirestoreValue,
    firestore: Firestore,
    serverTimestampBehavior: ServerTimestampBehavior = .none
  ) -> Any {
    switch value {
    case .null:
      return NSNull()
    case .boolean(let b):
      return b
    case .integer(let i):
      return NSNumber(value: i)
    case .double(let d):
      return NSNumber(value: d)
    case .timestamp(let ts):
      return toPublicTimestamp(ts)
    case .serverTimestamp(let localWriteTime, let previousValue):
      switch serverTimestampBehavior {
      case .none:
        return NSNull()
      case .estimate:
        return toPublicTimestamp(localWriteTime)
      case .previous:
        if let prev = previousValue {
          return toSwiftValue(prev, firestore: firestore, serverTimestampBehavior: .previous)
        }
        return NSNull()
      }
    case .string(let s):
      return s
    case .bytes(let data):
      return data
    case .reference(let ref):
      return DocumentReference(firestore: firestore, key: ref.key)
    case .geoPoint(let gp):
      return GeoPoint(core: gp)
    case .array(let arr):
      return arr.map { toSwiftValue($0, firestore: firestore, serverTimestampBehavior: serverTimestampBehavior) }
    case .vector(let vec):
      return VectorValue(core: vec)
    case .map(let map):
      var out: [String: Any] = [:]
      out.reserveCapacity(map.count)
      for (k, v) in map {
        out[k.rawValue] = toSwiftValue(v, firestore: firestore, serverTimestampBehavior: serverTimestampBehavior)
      }
      return out
    }
  }
}
