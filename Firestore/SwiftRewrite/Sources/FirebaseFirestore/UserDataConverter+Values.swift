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
import os

private let userDataLogger = Logger(
  subsystem: "com.google.firebase.firestore",
  category: "Firestore"
)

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
        if ref.databaseID != firestore.databaseID {
          let refProject = ref.databaseID.projectID
          let refDB = ref.databaseID.databaseID
          let curProject = firestore.databaseID.projectID
          let curDB = firestore.databaseID.databaseID
          userDataLogger.warning(
            "Document reference is for a different database (\(refProject, privacy: .public)/\(refDB, privacy: .public)) which is not supported. It will be treated as a reference within the current database (\(curProject, privacy: .public)/\(curDB, privacy: .public)) instead."
          )
        }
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
