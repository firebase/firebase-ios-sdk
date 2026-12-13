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

import CoreFoundation
internal import FirestoreCore
import Foundation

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
    let dot = UInt8(ascii: ".")
    let bytes = raw.utf8
    if bytes.isEmpty || bytes.first == dot || bytes.last == dot {
      throw FirestoreErrorCode.invalidArgument.makeNSError(
        description: "Invalid field path (\(raw)). Paths must not be empty, begin with '.', end with '.', or contain '..'"
      )
    }
    var prevWasDot = false
    for byte in bytes {
      if byte == dot {
        if prevWasDot {
          throw FirestoreErrorCode.invalidArgument.makeNSError(
            description: "Invalid field path (\(raw)). Paths must not be empty, begin with '.', end with '.', or contain '..'"
          )
        }
        prevWasDot = true
      } else {
        prevWasDot = false
      }
    }
    if FirestoreCompare.utf8Equal(raw, "__name__") { return .keyFieldPath }
    for byte in bytes {
      switch byte {
      case UInt8(ascii: "~"), UInt8(ascii: "*"), UInt8(ascii: "/"),
           UInt8(ascii: "["), UInt8(ascii: "]"):
        throw FirestoreErrorCode.invalidArgument.makeNSError(
          description: "Invalid field path (\(raw)). Paths must not contain '~', '*', '/', '[', or ']'"
        )
      default:
        break
      }
    }
    return FirestoreCore.FieldPath(
      raw.unicodeScalars.split(separator: ".", omittingEmptySubsequences: false).map(String.init)
    )
  }

  private struct ParseOptions {
    let allowDelete: Bool
    var isNestedInUpdate: Bool = false
    var inQuery: Bool = false
    var allowReservedFields: Bool = false
    let collectMask: Bool
    let databaseID: DatabaseID

    func forArrayElement() -> ParseOptions {
      ParseOptions(
        allowDelete: false,
        isNestedInUpdate: isNestedInUpdate,
        inQuery: inQuery,
        allowReservedFields: allowReservedFields,
        collectMask: false,
        databaseID: databaseID
      )
    }
  }

  static func parseSetData(_ input: [String: Any],
                           databaseID: DatabaseID) throws -> ParsedSetData {
    var transforms: [FieldTransform] = []
    var mask = Set<FirestoreCore.FieldPath>()
    var activeContainers = Set<ObjectIdentifier>()
    let options = ParseOptions(allowDelete: false, collectMask: false, databaseID: databaseID)
    let mapVal = try parseMap(
      input,
      path: [],
      options: options,
      depth: 0,
      mask: &mask,
      transforms: &transforms,
      activeContainers: &activeContainers
    )
    return ParsedSetData(data: ObjectValue(mapVal), fieldMask: nil, transforms: transforms)
  }

  static func parseMergeData(_ input: [String: Any],
                             mergeFields: [Any]? = nil,
                             databaseID: DatabaseID) throws -> ParsedSetData {
    var transforms: [FieldTransform] = []
    var collectedMask = Set<FirestoreCore.FieldPath>()
    var activeContainers = Set<ObjectIdentifier>()
    let options = ParseOptions(allowDelete: true, collectMask: true, databaseID: databaseID)
    let mapVal = try parseMap(
      input,
      path: [],
      options: options,
      depth: 0,
      mask: &collectedMask,
      transforms: &transforms,
      activeContainers: &activeContainers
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

  static func applyExplicitMergeFields(_ mergeFields: [Any],
                                       fullObject: ObjectValue,
                                       collectedMask: Set<FirestoreCore.FieldPath>,
                                       transforms: [FieldTransform]) throws -> ParsedSetData {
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
      } else {
        let matchingDeletes = collectedMask.filter {
          isUTF8Prefix(fp.segments, of: $0.segments)
        }
        let hasMatchingTransform = transforms.contains {
          isUTF8Prefix(fp.segments, of: $0.fieldPath.segments)
        }
        if !matchingDeletes.isEmpty || hasMatchingTransform {
          for delPath in matchingDeletes {
            filteredMask.insert(delPath)
          }
        } else {
          throw FirestoreErrorCode.invalidArgument.makeNSError(
            description: "Field '\(fp.serverFormatString)' is specified in your field mask but missing from your input data."
          )
        }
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
    let utf8 = name.utf8
    let isReserved = utf8.count >= 2
      && utf8.prefix(2).elementsEqual("__".utf8)
      && utf8.suffix(2).elementsEqual("__".utf8)
    if !allowReserved, isReserved {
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
        var activeContainers = Set<ObjectIdentifier>()
        let options = ParseOptions(
          allowDelete: false,
          isNestedInUpdate: true,
          collectMask: false,
          databaseID: databaseID
        )
        if let parsed = try parseDataValue(
          entry.value,
          path: fp.segments,
          options: options,
          isDirectArrayElement: false,
          depth: 0,
          mask: &nestedMask,
          transforms: &transforms,
          activeContainers: &activeContainers
        ) {
          obj.set(parsed, at: fp)
          mask.insert(fp)
        }
      }
    }
    return (obj, mask, transforms)
  }

  enum ParsedFieldValueSentinel {
    case delete
    case transform(FieldTransformOperation)
  }

  static func parseFieldValueSentinelKind(_ fv: FieldValue,
                                          databaseID: DatabaseID) throws
    -> ParsedFieldValueSentinel {
    switch fv.kind {
    case .delete:
      return .delete
    case .serverTimestamp:
      return .transform(.serverTimestamp)
    case let .doubleIncrement(d):
      return .transform(.increment(.double(d)))
    case let .integerIncrement(i):
      return .transform(.increment(.integer(i)))
    case let .doubleMinimum(d):
      return .transform(.minimum(.double(d)))
    case let .integerMinimum(i):
      return .transform(.minimum(.integer(i)))
    case let .doubleMaximum(d):
      return .transform(.maximum(.double(d)))
    case let .integerMaximum(i):
      return .transform(.maximum(.integer(i)))
    case let .arrayUnion(elems):
      let vals = try elems.map {
        try parseArrayTransformElement($0.value, databaseID: databaseID)
      }
      return .transform(.arrayUnion(vals))
    case let .arrayRemove(elems):
      let vals = try elems.map {
        try parseArrayTransformElement($0.value, databaseID: databaseID)
      }
      return .transform(.arrayRemove(vals))
    }
  }

  private static func parseTopLevelUpdateFieldValue(_ fv: FieldValue,
                                                    fieldPath fp: FirestoreCore.FieldPath,
                                                    databaseID: DatabaseID,
                                                    mask: inout Set<FirestoreCore.FieldPath>,
                                                    transforms: inout [FieldTransform]) throws {
    switch try parseFieldValueSentinelKind(fv, databaseID: databaseID) {
    case .delete:
      mask.insert(fp)
    case let .transform(op):
      transforms.append(FieldTransform(fieldPath: fp, operation: op))
    }
  }

  static func parseArrayTransformElement(_ raw: Any,
                                         databaseID: DatabaseID) throws -> FirestoreValue {
    var mask = Set<FirestoreCore.FieldPath>()
    var transforms: [FieldTransform] = []
    var activeContainers = Set<ObjectIdentifier>()
    let options = ParseOptions(
      allowDelete: false,
      allowReservedFields: true,
      collectMask: false,
      databaseID: databaseID
    )
    guard
      let val = try parseDataValue(
        raw,
        path: nil,
        options: options,
        isDirectArrayElement: true,
        depth: 0,
        mask: &mask,
        transforms: &transforms,
        activeContainers: &activeContainers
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
    var activeContainers = Set<ObjectIdentifier>()
    let options = ParseOptions(
      allowDelete: false,
      inQuery: true,
      allowReservedFields: true,
      collectMask: false,
      databaseID: databaseID
    )
    guard
      let val = try parseDataValue(
        raw,
        path: allowArrays ? [] : nil,
        options: options,
        isDirectArrayElement: !allowArrays,
        depth: 0,
        mask: &mask,
        transforms: &transforms,
        activeContainers: &activeContainers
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
        let rp: ResourcePath
        do {
          rp = try ResourcePath.parse(str)
        } catch let PathError.invalidResourcePath(message) {
          throw FirestoreErrorCode.invalidArgument.makeNSError(
            description: "Invalid query. \(message)"
          )
        } catch let PathError.invalidFieldPath(message) {
          throw FirestoreErrorCode.invalidArgument.makeNSError(
            description: "Invalid query. \(message)"
          )
        } catch {
          throw FirestoreErrorCode.invalidArgument.makeNSError(
            description: "Invalid query. Invalid document path '\(str)'."
          )
        }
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
      if str.utf8.contains(UInt8(ascii: "/")) {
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

  private static func parseMap(_ dict: [String: Any],
                               path: [String]?,
                               options: ParseOptions,
                               depth: Int,
                               mask: inout Set<FirestoreCore.FieldPath>,
                               transforms: inout [FieldTransform],
                               activeContainers: inout Set<ObjectIdentifier>) throws
    -> [RawUTF8Key: FirestoreValue] {
    guard depth <= maxNestingDepth else {
      throw FirestoreErrorCode.invalidArgument.makeNSError(
        description: withFieldSuffix(
          "Invalid data. Nested data exceeded maximum depth of \(maxNestingDepth).",
          path: path
        )
      )
    }
    if dict.isEmpty, options.collectMask, let path, !path.isEmpty {
      mask.insert(FirestoreCore.FieldPath(path))
      return [:]
    }
    var out: [RawUTF8Key: FirestoreValue] = [:]
    out.reserveCapacity(dict.count)
    for (k, v) in dict {
      let childPath = path.map { $0 + [k] }
      try validateFieldName(k, path: childPath ?? [k], allowReserved: options.allowReservedFields)
      if let parsed = try parseDataValue(
        v,
        path: childPath,
        options: options,
        isDirectArrayElement: false,
        depth: depth + 1,
        mask: &mask,
        transforms: &transforms,
        activeContainers: &activeContainers
      ) {
        out[RawUTF8Key(k)] = parsed
      }
    }
    return out
  }

  private static func parseNSDictionary(_ nsDict: NSDictionary,
                                        path: [String]?,
                                        options: ParseOptions,
                                        depth: Int,
                                        mask: inout Set<FirestoreCore.FieldPath>,
                                        transforms: inout [FieldTransform],
                                        activeContainers: inout Set<ObjectIdentifier>) throws
    -> [RawUTF8Key: FirestoreValue] {
    guard depth <= maxNestingDepth else {
      throw FirestoreErrorCode.invalidArgument.makeNSError(
        description: withFieldSuffix(
          "Invalid data. Nested data exceeded maximum depth of \(maxNestingDepth).",
          path: path
        )
      )
    }
    let containerID = ObjectIdentifier(nsDict)
    guard activeContainers.insert(containerID).inserted else {
      throw FirestoreErrorCode.invalidArgument.makeNSError(
        description: withFieldSuffix(
          "Invalid data. Cyclic dictionary reference detected.",
          path: path
        )
      )
    }
    defer { activeContainers.remove(containerID) }
    if nsDict.count == 0, options.collectMask, let path, !path.isEmpty {
      mask.insert(FirestoreCore.FieldPath(path))
      return [:]
    }
    var out: [RawUTF8Key: FirestoreValue] = [:]
    out.reserveCapacity(nsDict.count)
    let enumerator = nsDict.keyEnumerator()
    while let rawKey = enumerator.nextObject() {
      guard let k = rawKey as? String else {
        throw FirestoreErrorCode.invalidArgument.makeNSError(
          description: withFieldSuffix("Dictionary keys must be strings.", path: path)
        )
      }
      guard let v = nsDict.object(forKey: rawKey) else {
        continue
      }
      let childPath = path.map { $0 + [k] }
      try validateFieldName(k, path: childPath ?? [k], allowReserved: options.allowReservedFields)
      if let parsed = try parseDataValue(
        v,
        path: childPath,
        options: options,
        isDirectArrayElement: false,
        depth: depth + 1,
        mask: &mask,
        transforms: &transforms,
        activeContainers: &activeContainers
      ) {
        out[RawUTF8Key(k)] = parsed
      }
    }
    return out
  }

  private enum LeafParseOutcome {
    case value(FirestoreValue?)
    case container
  }

  /// `@inline(never)` leaf fast-path so scalar/sentinel temporaries are released from the stack
  /// before `parseDataValue` recurses into nested arrays or dictionaries.
  @inline(never)
  private static func tryParseLeafDataValue(_ raw: Any,
                                            path: [String]?,
                                            options: ParseOptions,
                                            mask: inout Set<FirestoreCore.FieldPath>,
                                            transforms: inout [FieldTransform]) throws
    -> LeafParseOutcome {
    if let fv = raw as? FieldValue {
      try parseFieldValueSentinel(
        fv,
        path: path,
        options: options,
        mask: &mask,
        transforms: &transforms
      )
      return .value(nil)
    }
    if let scalar = try parseScalarDataValue(raw, path: path, databaseID: options.databaseID) {
      if options.collectMask, let path, !path.isEmpty {
        mask.insert(FirestoreCore.FieldPath(path))
      }
      return .value(scalar)
    }
    return .container
  }

  private static func parseDataValue(_ raw: Any,
                                     path: [String]?,
                                     options: ParseOptions,
                                     isDirectArrayElement: Bool,
                                     depth: Int,
                                     mask: inout Set<FirestoreCore.FieldPath>,
                                     transforms: inout [FieldTransform],
                                     activeContainers: inout Set<ObjectIdentifier>) throws
    -> FirestoreValue? {
    guard depth <= maxNestingDepth else {
      throw FirestoreErrorCode.invalidArgument.makeNSError(
        description: withFieldSuffix(
          "Invalid data. Nested data exceeded maximum depth of \(maxNestingDepth).",
          path: path
        )
      )
    }
    var current = raw
    while let opt = current as? any _OptionalMarker {
      guard let unwrapped = opt._unwrappedOptional else {
        if options.collectMask, let path, !path.isEmpty {
          mask.insert(FirestoreCore.FieldPath(path))
        }
        return .null
      }
      current = unwrapped
    }
    if case let .value(leaf) = try tryParseLeafDataValue(
      current,
      path: path,
      options: options,
      mask: &mask,
      transforms: &transforms
    ) {
      return leaf
    }
    if let arr = current as? [Any] {
      guard !isDirectArrayElement else {
        throw FirestoreErrorCode.invalidArgument.makeNSError(
          description: "Nested arrays are not supported"
        )
      }
      let elemOptions = options.forArrayElement()
      var parsedElems: [FirestoreValue] = []
      parsedElems.reserveCapacity(arr.count)
      for elem in arr {
        if let v = try parseDataValue(
          elem,
          path: nil,
          options: elemOptions,
          isDirectArrayElement: true,
          depth: depth + 1,
          mask: &mask,
          transforms: &transforms,
          activeContainers: &activeContainers
        ) {
          parsedElems.append(v)
        }
      }
      if options.collectMask, let path, !path.isEmpty {
        mask.insert(FirestoreCore.FieldPath(path))
      }
      return .array(parsedElems)
    }
    if type(of: current) is NSDictionary.Type, let nsDict = current as? NSDictionary {
      let nested = try parseNSDictionary(
        nsDict,
        path: path,
        options: options,
        depth: depth,
        mask: &mask,
        transforms: &transforms,
        activeContainers: &activeContainers
      )
      return .map(nested)
    }
    if let dict = current as? [String: Any] {
      let nested = try parseMap(
        dict,
        path: path,
        options: options,
        depth: depth,
        mask: &mask,
        transforms: &transforms,
        activeContainers: &activeContainers
      )
      return .map(nested)
    }
    throw FirestoreErrorCode.invalidArgument.makeNSError(
      description: withFieldSuffix("Unsupported type: \(type(of: current))", path: path)
    )
  }

  private static func parseFieldValueSentinel(_ fv: FieldValue,
                                              path: [String]?,
                                              options: ParseOptions,
                                              mask: inout Set<FirestoreCore.FieldPath>,
                                              transforms: inout [FieldTransform]) throws {
    if options.inQuery {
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
    switch try parseFieldValueSentinelKind(fv, databaseID: options.databaseID) {
    case .delete:
      guard options.allowDelete else {
        if options.isNestedInUpdate {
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
    case let .transform(op):
      transforms.append(FieldTransform(fieldPath: fp, operation: op))
    }
  }
}

protocol _OptionalMarker {
  var _unwrappedOptional: Any? { get }
}

extension Optional: _OptionalMarker {
  var _unwrappedOptional: Any? {
    switch self {
    case .none:
      return nil
    case let .some(wrapped):
      return wrapped as Any
    }
  }
}

// MARK: - Deferred Decoding Node

/// Intermediate value tree used by `Firestore.Decoder.decode(_:from:in:)` so unsupported
/// non-Firestore fields that the target `Decodable` type never reads do not abort decoding.
enum _DecodingNode {
  case value(FirestoreValue)
  case map([RawUTF8Key: _DecodingNode])
  case array([_DecodingNode])
  case deferredError(any Error)

  func requireFirestoreValue() throws -> FirestoreValue {
    switch self {
    case let .value(v):
      return v
    case let .map(entries):
      var out: [RawUTF8Key: FirestoreValue] = [:]
      out.reserveCapacity(entries.count)
      for (k, child) in entries {
        out[k] = try child.requireFirestoreValue()
      }
      return .map(out)
    case let .array(items):
      return try .array(items.map { try $0.requireFirestoreValue() })
    case let .deferredError(error):
      throw error
    }
  }

  func isNull(behavior: ServerTimestampBehavior) -> Bool {
    guard case let .value(v) = self else { return false }
    return _FirestoreValueDecoder.resolveServerTimestamp(v, behavior: behavior) == .null
  }
}

// MARK: - UserDataConverter Scalar, Decoding & Swift Value Conversion

extension UserDataConverter {
  static let defaultDatabaseID = DatabaseID(projectID: "default", databaseID: "(default)")
  private static let bsonBinaryMapKey = RawUTF8Key("__binary__")

  /// Encodes `Blob`: subtype 0 becomes raw `.bytes`,
  /// while non-zero BSON binary subtypes prepend the 1-byte subtype inside a `{"__binary__": ...}`
  /// map value.
  static func encodeBlob(_ blob: Blob) -> FirestoreValue {
    FirestoreValue.bsonBinary(subtype: blob.subtype, payload: blob.bytes)
  }

  /// Decodes a `{"__binary__": <subtype + bytes>}` map matching
  /// BSON binary decoding in `UserDataWriter`.
  static func decodeBsonBinaryMap(_ map: [RawUTF8Key: FirestoreValue]) -> Blob? {
    guard map.count == 1,
          case let .bytes(concat) = map[bsonBinaryMapKey],
          let subtype = concat.first,
          subtype != 0 else {
      return nil
    }
    return Blob(bsonBinary: Data(concat.dropFirst()), subtype: subtype)
  }

  /// Decodes a `{"__binary__": <subtype + bytes>}` map stored in `_DecodingNode`.
  static func decodeBsonBinaryNodeMap(_ map: [RawUTF8Key: _DecodingNode]) -> Blob? {
    guard map.count == 1,
          let node = map[bsonBinaryMapKey],
          case let .value(.bytes(concat)) = node,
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
    if objCType == "B" {
      return .boolean(num.boolValue)
    }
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

  private static func parseNumericScalar(_ raw: Any, path: [String]?) throws -> FirestoreValue? {
    // Handle real NSNumber instances (including CFBoolean, NSDecimalNumber, and custom ObjC
    // subclasses) before Swift numeric casts so NSNumber(value: 0/1) never bridges as Swift Bool.
    let rawType = type(of: raw)
    if rawType is NSNumber.Type, let num = raw as? NSNumber {
      return try parseNSNumber(num, path: path)
    }
    if rawType == Bool.self, let b = raw as? Bool { return .boolean(b) }
    if rawType == Decimal.self, let dec = raw as? Decimal {
      return .double(NSDecimalNumber(decimal: dec).doubleValue)
    }
    if rawType == Int.self, let i = raw as? Int { return .integer(Int64(i)) }
    if rawType == Int64.self, let i = raw as? Int64 { return .integer(i) }
    if rawType == Int32.self, let i = raw as? Int32 { return .integer(Int64(i)) }
    if rawType == Int16.self, let i = raw as? Int16 { return .integer(Int64(i)) }
    if rawType == Int8.self, let i = raw as? Int8 { return .integer(Int64(i)) }
    if rawType == UInt.self, let u = raw as? UInt {
      guard let i = Int64(exactly: u) else {
        throw FirestoreErrorCode.invalidArgument.makeNSError(
          description: withFieldSuffix("Integer (\(u)) is too large", path: path)
        )
      }
      return .integer(i)
    }
    if rawType == UInt64.self, let u = raw as? UInt64 {
      guard let i = Int64(exactly: u) else {
        throw FirestoreErrorCode.invalidArgument.makeNSError(
          description: withFieldSuffix("Integer (\(u)) is too large", path: path)
        )
      }
      return .integer(i)
    }
    if rawType == UInt32.self, let u = raw as? UInt32 { return .integer(Int64(u)) }
    if rawType == UInt16.self, let u = raw as? UInt16 { return .integer(Int64(u)) }
    if rawType == UInt8.self, let u = raw as? UInt8 { return .integer(Int64(u)) }
    if rawType == Double.self, let d = raw as? Double { return .double(d) }
    if rawType == Float.self, let f = raw as? Float { return .double(Double(f)) }
    // Fallback for Foundation numeric structs that bridge to NSNumber (such as CGFloat).
    if let num = raw as? NSNumber {
      return try parseNSNumber(num, path: path)
    }
    return nil
  }

  private static func parseCommonScalarValue(_ raw: Any,
                                             path: [String]?,
                                             truncateTimestamps: Bool) throws -> FirestoreValue? {
    if raw is NSNull { return .null }
    if let numeric = try parseNumericScalar(raw, path: path) {
      return numeric
    }
    if let s = raw as? String { return .string(s) }
    if let data = raw as? Data { return .bytes(data) }
    if let blob = raw as? Blob {
      return encodeBlob(blob)
    }
    if raw is MinKey { return .minKey() }
    if raw is MaxKey { return .maxKey() }
    if let i32 = raw as? Int32Value { return .int32(i32.value) }
    if let dec = raw as? Decimal128Value { return .decimal128(dec.value) }
    if let oid = raw as? BSONObjectId { return .bsonObjectId(oid.value) }
    if let bts = raw as? BSONTimestamp {
      return .bsonTimestamp(seconds: bts.seconds, increment: bts.increment)
    }
    if let rx = raw as? RegexValue {
      return .regex(pattern: rx.pattern, options: rx.options)
    }
    if let ts = raw as? Timestamp {
      let coreTS = toCoreTimestamp(ts)
      return .timestamp(truncateTimestamps ? truncateTimestampToMicroseconds(coreTS) : coreTS)
    }
    if let coreTS = raw as? FirestoreCore.Timestamp {
      return .timestamp(truncateTimestamps ? truncateTimestampToMicroseconds(coreTS) : coreTS)
    }
    if let date = raw as? Date {
      return .timestamp(toCoreTimestamp(Timestamp(date: date)))
    }
    if let gp = raw as? GeoPoint { return .geoPoint(gp.coreGeoPoint) }
    if let coreGP = raw as? FirestoreCore.GeoPoint { return .geoPoint(coreGP) }
    if let vec = raw as? VectorValue { return .vector(vec.coreVector) }
    if let coreVec = raw as? FirestoreCore.VectorValue { return .vector(coreVec) }
    return nil
  }

  static func parseScalarDataValue(_ raw: Any,
                                   path: [String]?,
                                   databaseID: DatabaseID) throws -> FirestoreValue? {
    if let common = try parseCommonScalarValue(raw, path: path, truncateTimestamps: true) {
      return common
    }
    if let docRef = raw as? DocumentReference {
      if docRef.firestore.databaseID != databaseID {
        let refDB = docRef.firestore.databaseID
        throw FirestoreErrorCode.invalidArgument.makeNSError(
          description: withFieldSuffix(
            "Document Reference is for database \(refDB.projectID)/\(refDB.databaseID) "
              + "but should be for database \(databaseID.projectID)/\(databaseID.databaseID)",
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
    let node = try parseNodeForDecoding(
      raw,
      databaseID: databaseID,
      passthroughRefs: &passthroughRefs,
      depth: depth
    )
    return try node.requireFirestoreValue()
  }

  static func parseNodeForDecoding(_ raw: Any,
                                   databaseID: DatabaseID,
                                   passthroughRefs: inout PassthroughReferenceMap,
                                   depth: Int = 0) throws -> _DecodingNode {
    guard depth <= maxNestingDepth else {
      throw FirestoreErrorCode.invalidArgument.makeNSError(
        description: "Invalid data. Nested data exceeded maximum depth of \(maxNestingDepth)."
      )
    }
    if let opt = raw as? any _OptionalMarker {
      guard let unwrapped = opt._unwrappedOptional else {
        return .value(.null)
      }
      return try parseNodeForDecoding(
        unwrapped,
        databaseID: databaseID,
        passthroughRefs: &passthroughRefs,
        depth: depth
      )
    }
    do {
      if let common = try parseCommonScalarValue(raw, path: nil, truncateTimestamps: false) {
        return .value(common)
      }
    } catch {
      return .deferredError(error)
    }
    if let docRef = raw as? DocumentReference {
      let refVal = DocumentReferenceValue(databaseID: docRef.firestore.databaseID, key: docRef.key)
      passthroughRefs[refVal] = docRef
      return .value(.reference(refVal))
    }
    if let arr = raw as? [Any] {
      let mapped = try arr.map {
        try parseNodeForDecoding(
          $0,
          databaseID: databaseID,
          passthroughRefs: &passthroughRefs,
          depth: depth + 1
        )
      }
      return .array(mapped)
    }
    if type(of: raw) is NSDictionary.Type, let nsDict = raw as? NSDictionary {
      return try parseNSDictionaryForDecoding(
        nsDict,
        databaseID: databaseID,
        passthroughRefs: &passthroughRefs,
        depth: depth
      )
    }
    if let dict = raw as? [String: Any] {
      var out: [RawUTF8Key: _DecodingNode] = [:]
      out.reserveCapacity(dict.count)
      for (k, v) in dict {
        out[RawUTF8Key(k)] = try parseNodeForDecoding(
          v,
          databaseID: databaseID,
          passthroughRefs: &passthroughRefs,
          depth: depth + 1
        )
      }
      return .map(out)
    }
    return .deferredError(
      FirestoreDecodingError.decodingIsNotSupported(
        "Unsupported value type for Firestore.Decoder: \(type(of: raw))."
      )
    )
  }

  private static func parseNSDictionaryForDecoding(_ nsDict: NSDictionary,
                                                   databaseID: DatabaseID,
                                                   passthroughRefs: inout PassthroughReferenceMap,
                                                   depth: Int) throws -> _DecodingNode {
    var out: [RawUTF8Key: _DecodingNode] = [:]
    out.reserveCapacity(nsDict.count)
    let enumerator = nsDict.keyEnumerator()
    while let rawKey = enumerator.nextObject() {
      guard let keyStr = rawKey as? String else {
        return .deferredError(
          FirestoreErrorCode.invalidArgument.makeNSError(
            description: "Dictionary keys must be strings."
          )
        )
      }
      guard let rawVal = nsDict.object(forKey: rawKey) else {
        continue
      }
      out[RawUTF8Key(keyStr)] = try parseNodeForDecoding(
        rawVal,
        databaseID: databaseID,
        passthroughRefs: &passthroughRefs,
        depth: depth + 1
      )
    }
    return .map(out)
  }
}
