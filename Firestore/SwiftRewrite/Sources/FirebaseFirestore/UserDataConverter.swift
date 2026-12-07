import CoreFoundation
internal import FirestoreCore
import Foundation

// MARK: - UserDataConverter (Public Swift/ObjC Values <-> FirestoreValue / Mutations)

struct ParsedSetData {
  let data: ObjectValue
  let fieldMask: Set<FirestoreCore.FieldPath>?
  let transforms: [FieldTransform]
}

enum UserDataConverter {
  static let maxNestingDepth = 100

  static func withFieldSuffix(_ message: String, path: [String]?) -> String {
    guard let path, !path.isEmpty else { return message }
    return "\(message) (found in field \(FirestoreCore.FieldPath(path).serverFormatString))"
  }

  static func isUTF8Prefix(_ prefix: [String], of full: [String]) -> Bool {
    guard prefix.count <= full.count else { return false }
    for i in 0 ..< prefix.count where !FirestoreCompare.utf8Equal(prefix[i], full[i]) {
      return false
    }
    return true
  }

  static func parseDottedFieldPath(_ raw: String) throws -> FirestoreCore.FieldPath {
    if raw.isEmpty || raw.hasPrefix(".") || raw.hasSuffix(".") || raw.contains("..") {
      throw FirestoreErrorCode.invalidArgument.makeNSError(
        description: "Invalid field path (\(raw)). Paths must not be empty, begin with '.', end with '.', or contain '..'"
      )
    }
    if FirestoreCompare.utf8Equal(raw, "__name__") { return .keyFieldPath }
    let badChars = CharacterSet(charactersIn: "~*/[]")
    if raw.rangeOfCharacter(from: badChars) != nil {
      throw FirestoreErrorCode.invalidArgument.makeNSError(
        description: "Invalid field path (\(raw)). Paths must not contain '~', '*', '/', '[', or ']'"
      )
    }
    return FirestoreCore.FieldPath(
      raw.split(separator: ".", omittingEmptySubsequences: false).map(String.init)
    )
  }

  static func parseSetData(_ input: [String: Any],
                           databaseID: DatabaseID) throws -> ParsedSetData {
    var transforms: [FieldTransform] = []
    var mask = Set<FirestoreCore.FieldPath>()
    let mapVal = try parseMap(
      input,
      path: [],
      allowDelete: false,
      collectMask: false,
      databaseID: databaseID,
      depth: 0,
      mask: &mask,
      transforms: &transforms
    )
    return ParsedSetData(data: ObjectValue(mapVal), fieldMask: nil, transforms: transforms)
  }

  static func parseMergeData(_ input: [String: Any],
                             mergeFields: [Any]? = nil,
                             databaseID: DatabaseID) throws -> ParsedSetData {
    var transforms: [FieldTransform] = []
    var collectedMask = Set<FirestoreCore.FieldPath>()
    let mapVal = try parseMap(
      input,
      path: [],
      allowDelete: true,
      collectMask: true,
      databaseID: databaseID,
      depth: 0,
      mask: &collectedMask,
      transforms: &transforms
    )
    let fullObject = ObjectValue(mapVal)
    guard let mergeFields else {
      return ParsedSetData(data: fullObject, fieldMask: collectedMask, transforms: transforms)
    }
    return try applyExplicitMergeFields(
      mergeFields,
      fullObject: fullObject,
      collectedMask: collectedMask,
      transforms: transforms
    )
  }

  private static func applyExplicitMergeFields(_ mergeFields: [Any],
                                               fullObject: ObjectValue,
                                               collectedMask: Set<FirestoreCore.FieldPath>,
                                               transforms: [FieldTransform]) throws
    -> ParsedSetData {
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
    var filteredObj = ObjectValue()
    var filteredMask = Set<FirestoreCore.FieldPath>()
    for fp in explicitMask.sorted() {
      if let val = fullObject.value(for: fp) {
        filteredObj.set(val, at: fp)
        filteredMask.insert(fp)
      } else if collectedMask.contains(fp) {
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
        isUTF8Prefix(maskPath.segments, of: tf.fieldPath.segments)
      }
    }
    return ParsedSetData(
      data: filteredObj,
      fieldMask: filteredMask,
      transforms: filteredTransforms
    )
  }

  static func validateFieldName(_ name: String,
                                path: [String]?,
                                allowReserved: Bool = false) throws {
    if name.isEmpty {
      let fullPath: String =
        if let path, !path.isEmpty {
          FirestoreCore.FieldPath(path).serverFormatString
        } else {
          "``"
        }
      throw FirestoreErrorCode.invalidArgument.makeNSError(
        description: "Invalid data. Document fields must not be empty (found in field \(fullPath))"
      )
    }
    if !allowReserved, name.hasPrefix("__"), name.hasSuffix("__") {
      let fullPath: String =
        if let path, !path.isEmpty {
          FirestoreCore.FieldPath(path).serverFormatString
        } else {
          FirestoreCore.FieldPath([name]).serverFormatString
        }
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

  static func parseUpdateData(_ input: [AnyHashable: Any],
                              databaseID: DatabaseID) throws
    -> (data: ObjectValue, mask: Set<FirestoreCore.FieldPath>, transforms: [FieldTransform]) {
    var entries: [(fieldPath: FirestoreCore.FieldPath, value: Any)] = []
    entries.reserveCapacity(input.count)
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
      entries.append((fp, rawValue))
    }

    entries.sort { $0.fieldPath < $1.fieldPath }
    for idx in 1 ..< entries.count {
      let prev = entries[idx - 1].fieldPath
      let curr = entries[idx].fieldPath
      if isUTF8Prefix(prev.segments, of: curr.segments) {
        throw FirestoreErrorCode.invalidArgument.makeNSError(
          description: "Invalid data. Field '\(curr.serverFormatString)' was specified multiple times."
        )
      }
    }

    var obj = ObjectValue()
    var mask = Set<FirestoreCore.FieldPath>()
    var transforms: [FieldTransform] = []

    for entry in entries {
      let fp = entry.fieldPath
      if let fv = entry.value as? FieldValue {
        try parseTopLevelUpdateFieldValue(
          fv,
          fieldPath: fp,
          databaseID: databaseID,
          mask: &mask,
          transforms: &transforms
        )
      } else {
        var nestedMask = Set<FirestoreCore.FieldPath>()
        if let parsed = try parseDataValue(
          entry.value,
          path: fp.segments,
          allowDelete: false,
          isNestedInUpdate: true,
          inQuery: false,
          collectMask: false,
          isDirectArrayElement: false,
          databaseID: databaseID,
          depth: 0,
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

  private static func parseTopLevelUpdateFieldValue(_ fv: FieldValue,
                                                    fieldPath fp: FirestoreCore.FieldPath,
                                                    databaseID: DatabaseID,
                                                    mask: inout Set<FirestoreCore.FieldPath>,
                                                    transforms: inout [FieldTransform]) throws {
    switch fv.kind {
    case .delete:
      mask.insert(fp)
    case .serverTimestamp:
      transforms.append(FieldTransform(fieldPath: fp, operation: .serverTimestamp))
    case let .doubleIncrement(d):
      transforms.append(FieldTransform(fieldPath: fp, operation: .increment(.double(d))))
    case let .integerIncrement(i):
      transforms.append(FieldTransform(fieldPath: fp, operation: .increment(.integer(i))))
    case let .doubleMinimum(d):
      transforms.append(FieldTransform(fieldPath: fp, operation: .minimum(.double(d))))
    case let .integerMinimum(i):
      transforms.append(FieldTransform(fieldPath: fp, operation: .minimum(.integer(i))))
    case let .doubleMaximum(d):
      transforms.append(FieldTransform(fieldPath: fp, operation: .maximum(.double(d))))
    case let .integerMaximum(i):
      transforms.append(FieldTransform(fieldPath: fp, operation: .maximum(.integer(i))))
    case let .arrayUnion(elems):
      let vals = try elems.map {
        try parseArrayTransformElement($0.value, databaseID: databaseID)
      }
      transforms.append(FieldTransform(fieldPath: fp, operation: .arrayUnion(vals)))
    case let .arrayRemove(elems):
      let vals = try elems.map {
        try parseArrayTransformElement($0.value, databaseID: databaseID)
      }
      transforms.append(FieldTransform(fieldPath: fp, operation: .arrayRemove(vals)))
    }
  }

  static func parseArrayTransformElement(_ raw: Any,
                                         databaseID: DatabaseID) throws -> FirestoreValue {
    var mask = Set<FirestoreCore.FieldPath>()
    var transforms: [FieldTransform] = []
    guard
      let val = try parseDataValue(
        raw,
        path: nil,
        allowDelete: false,
        isNestedInUpdate: false,
        inQuery: false,
        collectMask: false,
        isDirectArrayElement: true,
        databaseID: databaseID,
        depth: 0,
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

  static func parseQueryValue(_ raw: Any,
                              databaseID: DatabaseID,
                              allowArrays: Bool = true) throws -> FirestoreValue {
    var mask = Set<FirestoreCore.FieldPath>()
    var transforms: [FieldTransform] = []
    guard
      let val = try parseDataValue(
        raw,
        path: allowArrays ? [] : nil,
        allowDelete: false,
        isNestedInUpdate: false,
        inQuery: true,
        collectMask: false,
        isDirectArrayElement: !allowArrays,
        databaseID: databaseID,
        depth: 0,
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

  static func parseDocumentKeyFilterValue(_ raw: Any,
                                          op: FilterOperator,
                                          databaseID: DatabaseID,
                                          collectionPath: ResourcePath,
                                          isCollectionGroup: Bool) throws -> FirestoreValue {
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

  static func parseSingleDocumentKeyValue(_ raw: Any,
                                          databaseID: DatabaseID,
                                          collectionPath: ResourcePath,
                                          isCollectionGroup: Bool,
                                          forOrderByBound: Bool = false) throws -> FirestoreValue {
    if !forOrderByBound, let docRef = raw as? DocumentReference {
      if docRef.firestore.databaseID != databaseID {
        throw FirestoreErrorCode.invalidArgument.makeNSError(
          description: "Invalid query. Document Reference is for database \(docRef.firestore.databaseID.projectID)/\(docRef.firestore.databaseID.databaseID) but should be for database \(databaseID.projectID)/\(databaseID.databaseID)"
        )
      }
      return .reference(
        DocumentReferenceValue(databaseID: docRef.firestore.databaseID, key: docRef.key)
      )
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
        return .reference(DocumentReferenceValue(
          databaseID: databaseID,
          key: DocumentKey(path: rp)
        ))
      }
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
    if forOrderByBound {
      throw FirestoreErrorCode.invalidArgument.makeNSError(
        description: "Invalid query. Expected a string for the document ID."
      )
    }
    throw FirestoreErrorCode.invalidArgument.makeNSError(
      description: "Invalid query. When querying by document ID you must provide a valid string or DocumentReference, but it was of type: \(type(of: raw))"
    )
  }

  static func parseMap(_ dict: [String: Any],
                       path: [String]?,
                       allowDelete: Bool,
                       isNestedInUpdate: Bool = false,
                       inQuery: Bool = false,
                       collectMask: Bool,
                       databaseID: DatabaseID,
                       depth: Int,
                       mask: inout Set<FirestoreCore.FieldPath>,
                       transforms: inout [FieldTransform]) throws -> [RawUTF8Key: FirestoreValue] {
    guard depth <= maxNestingDepth else {
      throw FirestoreErrorCode.invalidArgument.makeNSError(
        description: withFieldSuffix(
          "Invalid data. Nested data exceeded maximum depth of \(maxNestingDepth).",
          path: path
        )
      )
    }
    if dict.isEmpty, collectMask, let path, !path.isEmpty {
      mask.insert(FirestoreCore.FieldPath(path))
      return [:]
    }
    var out: [RawUTF8Key: FirestoreValue] = [:]
    out.reserveCapacity(dict.count)
    for (k, v) in dict {
      let childPath = path.map { $0 + [k] }
      try validateFieldName(k, path: childPath ?? [k], allowReserved: inQuery)
      if let parsed = try parseDataValue(
        v,
        path: childPath,
        allowDelete: allowDelete,
        isNestedInUpdate: isNestedInUpdate,
        inQuery: inQuery,
        collectMask: collectMask,
        isDirectArrayElement: false,
        databaseID: databaseID,
        depth: depth + 1,
        mask: &mask,
        transforms: &transforms
      ) {
        out[RawUTF8Key(k)] = parsed
      }
    }
    return out
  }

  static func parseDataValue(_ raw: Any,
                             path: [String]?,
                             allowDelete: Bool,
                             isNestedInUpdate: Bool = false,
                             inQuery: Bool = false,
                             collectMask: Bool,
                             isDirectArrayElement: Bool,
                             databaseID: DatabaseID,
                             depth: Int,
                             mask: inout Set<FirestoreCore.FieldPath>,
                             transforms: inout [FieldTransform]) throws -> FirestoreValue? {
    guard depth <= maxNestingDepth else {
      throw FirestoreErrorCode.invalidArgument.makeNSError(
        description: withFieldSuffix(
          "Invalid data. Nested data exceeded maximum depth of \(maxNestingDepth).",
          path: path
        )
      )
    }
    if let fv = raw as? FieldValue {
      try parseFieldValueSentinel(
        fv,
        path: path,
        allowDelete: allowDelete,
        isNestedInUpdate: isNestedInUpdate,
        inQuery: inQuery,
        databaseID: databaseID,
        mask: &mask,
        transforms: &transforms
      )
      return nil
    }

    if let scalar = try parseScalarDataValue(raw, path: path, databaseID: databaseID) {
      if collectMask, let path, !path.isEmpty {
        mask.insert(FirestoreCore.FieldPath(path))
      }
      return scalar
    }

    if let arr = raw as? [Any] {
      guard !isDirectArrayElement else {
        throw FirestoreErrorCode.invalidArgument.makeNSError(
          description: "Nested arrays are not supported"
        )
      }
      var parsedElems: [FirestoreValue] = []
      parsedElems.reserveCapacity(arr.count)
      for elem in arr {
        if let v = try parseDataValue(
          elem,
          path: nil,
          allowDelete: false,
          isNestedInUpdate: isNestedInUpdate,
          inQuery: inQuery,
          collectMask: false,
          isDirectArrayElement: true,
          databaseID: databaseID,
          depth: depth + 1,
          mask: &mask,
          transforms: &transforms
        ) {
          parsedElems.append(v)
        }
      }
      if collectMask, let path, !path.isEmpty {
        mask.insert(FirestoreCore.FieldPath(path))
      }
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
        depth: depth + 1,
        mask: &mask,
        transforms: &transforms
      )
      return .map(nested)
    }

    // Support Optional<Any> holding nil when passed via Swift dictionary literals.
    let mirror = Mirror(reflecting: raw)
    if mirror.displayStyle == .optional {
      if mirror.children.isEmpty {
        if collectMask, let path, !path.isEmpty {
          mask.insert(FirestoreCore.FieldPath(path))
        }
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
          isDirectArrayElement: isDirectArrayElement,
          databaseID: databaseID,
          depth: depth + 1,
          mask: &mask,
          transforms: &transforms
        )
      }
    }

    throw FirestoreErrorCode.invalidArgument.makeNSError(
      description: withFieldSuffix("Unsupported type: \(type(of: raw))", path: path)
    )
  }

  private static func parseFieldValueSentinel(_ fv: FieldValue,
                                              path: [String]?,
                                              allowDelete: Bool,
                                              isNestedInUpdate: Bool,
                                              inQuery: Bool,
                                              databaseID: DatabaseID,
                                              mask: inout Set<FirestoreCore.FieldPath>,
                                              transforms: inout [FieldTransform]) throws {
    if inQuery {
      throw FirestoreErrorCode.invalidArgument.makeNSError(
        description: withFieldSuffix(
          "\(fv.methodName) can only be used with updateData() and setData()",
          path: path
        )
      )
    }
    guard let path else {
      throw FirestoreErrorCode.invalidArgument.makeNSError(
        description: "\(fv.methodName) cannot be used inside of an array"
      )
    }
    let fp = FirestoreCore.FieldPath(path)
    switch fv.kind {
    case .delete:
      guard allowDelete else {
        if isNestedInUpdate {
          throw FirestoreErrorCode.invalidArgument.makeNSError(
            description: withFieldSuffix(
              "FieldValue.delete() can only appear at the top level of your update data",
              path: path
            )
          )
        }
        throw FirestoreErrorCode.invalidArgument.makeNSError(
          description: withFieldSuffix(
            "FieldValue.delete() can only be used with updateData() and setData() with merge:true",
            path: path
          )
        )
      }
      mask.insert(fp)
    case .serverTimestamp:
      transforms.append(FieldTransform(fieldPath: fp, operation: .serverTimestamp))
    case let .doubleIncrement(d):
      transforms.append(FieldTransform(fieldPath: fp, operation: .increment(.double(d))))
    case let .integerIncrement(i):
      transforms.append(FieldTransform(fieldPath: fp, operation: .increment(.integer(i))))
    case let .doubleMinimum(d):
      transforms.append(FieldTransform(fieldPath: fp, operation: .minimum(.double(d))))
    case let .integerMinimum(i):
      transforms.append(FieldTransform(fieldPath: fp, operation: .minimum(.integer(i))))
    case let .doubleMaximum(d):
      transforms.append(FieldTransform(fieldPath: fp, operation: .maximum(.double(d))))
    case let .integerMaximum(i):
      transforms.append(FieldTransform(fieldPath: fp, operation: .maximum(.integer(i))))
    case let .arrayUnion(elems):
      let vals = try elems.map {
        try parseArrayTransformElement($0.value, databaseID: databaseID)
      }
      transforms.append(FieldTransform(fieldPath: fp, operation: .arrayUnion(vals)))
    case let .arrayRemove(elems):
      let vals = try elems.map {
        try parseArrayTransformElement($0.value, databaseID: databaseID)
      }
      transforms.append(FieldTransform(fieldPath: fp, operation: .arrayRemove(vals)))
    }
  }
}
