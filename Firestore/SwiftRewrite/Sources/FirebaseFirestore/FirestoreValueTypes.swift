import CoreFoundation
import FirestoreCore
import Foundation
#if canImport(FirebaseCore)
@_exported import class FirebaseCore.Timestamp
#endif

// MARK: - Re-exported Core Value Types

public let FirestoreCacheSizeUnlimited: Int64 = -1

#if !canImport(FirebaseCore)
public typealias Timestamp = FirestoreCore.Timestamp

extension FirestoreCore.Timestamp {
  public init(date: Date) {
    let interval = date.timeIntervalSince1970
    let secs = floor(interval)
    let nanos = Int32(((interval - secs) * 1_000_000_000.0).rounded())
    if nanos >= 1_000_000_000 {
      self.init(seconds: Int64(secs) + 1, nanoseconds: nanos - 1_000_000_000)
    } else if nanos < 0 {
      self.init(seconds: Int64(secs) - 1, nanoseconds: nanos + 1_000_000_000)
    } else {
      self.init(seconds: Int64(secs), nanoseconds: nanos)
    }
  }

  public func dateValue() -> Date {
    Date(timeIntervalSince1970: Double(seconds) + Double(nanoseconds) / 1_000_000_000.0)
  }
}
#endif

@inline(__always)
func toCoreTimestamp(_ ts: Timestamp) -> FirestoreCore.Timestamp {
  #if canImport(FirebaseCore)
  return FirestoreCore.Timestamp(seconds: ts.seconds, nanoseconds: ts.nanoseconds)
  #else
  return ts
  #endif
}

@inline(__always)
func toPublicTimestamp(_ ts: FirestoreCore.Timestamp) -> Timestamp {
  #if canImport(FirebaseCore)
  return Timestamp(seconds: ts.seconds, nanoseconds: ts.nanoseconds)
  #else
  return ts
  #endif
}

public typealias GeoPoint = FirestoreCore.GeoPoint
public typealias VectorValue = FirestoreCore.VectorValue
public typealias FieldPath = FirestoreCore.FieldPath

extension FirestoreCore.VectorValue {
  public var array: [Double] { values }
}

extension FirestoreCore.FieldPath {
  public static func documentID() -> FieldPath {
    .keyFieldPath
  }
}

// MARK: - Public Enums & Metadata

@objc(FIRFirestoreSource)
public enum FirestoreSource: Int, Sendable, Equatable {
  case `default` = 0
  case server = 1
  case cache = 2

  var coreSource: GetSource {
    switch self {
    case .default: return .default
    case .server: return .server
    case .cache: return .cache
    }
  }
}

@objc(FIRServerTimestampBehavior)
public enum ServerTimestampBehavior: Int, Sendable, Equatable {
  case none = 0
  case estimate = 1
  case previous = 2
}

@objc(FIRDocumentChangeType)
public enum DocumentChangeType: Int, Sendable, Equatable {
  case added = 0
  case modified = 1
  case removed = 2
}

@objc(FIRAggregateSource)
public enum AggregateSource: Int, Sendable, Equatable {
  case server = 0
}

@objc(FIRLoadBundleTaskState)
public enum LoadBundleTaskState: Int, Sendable, Equatable {
  case error = 0
  case inProgress = 1
  case success = 2
}

@objc(FIRSnapshotMetadata)
public final class SnapshotMetadata: NSObject, @unchecked Sendable {
  @objc public let hasPendingWrites: Bool
  @objc public let isFromCache: Bool

  init(hasPendingWrites: Bool, isFromCache: Bool) {
    self.hasPendingWrites = hasPendingWrites
    self.isFromCache = isFromCache
    super.init()
  }

  public override func isEqual(_ object: Any?) -> Bool {
    guard let other = object as? SnapshotMetadata else { return false }
    return hasPendingWrites == other.hasPendingWrites && isFromCache == other.isFromCache
  }

  public override var hash: Int {
    var hasher = Hasher()
    hasher.combine(hasPendingWrites)
    hasher.combine(isFromCache)
    return hasher.finalize()
  }
}

@objc(FIRListenerRegistration)
public protocol ListenerRegistration: NSObjectProtocol {
  @objc func remove()
}

// MARK: - FieldValue Sentinels

@objc(FIRFieldValue)
public final class FieldValue: NSObject, @unchecked Sendable {
  enum Kind: Sendable {
    case delete
    case serverTimestamp
    case arrayUnion([AnySendableBox])
    case arrayRemove([AnySendableBox])
    case doubleIncrement(Double)
    case integerIncrement(Int64)
  }

  let kind: Kind

  init(_ kind: Kind) {
    self.kind = kind
    super.init()
  }

  @objc(fieldValueForDelete)
  public class func delete() -> FieldValue {
    FieldValue(.delete)
  }

  @objc(fieldValueForServerTimestamp)
  public class func serverTimestamp() -> FieldValue {
    FieldValue(.serverTimestamp)
  }

  @objc(fieldValueForArrayUnion:)
  public class func arrayUnion(_ elements: [Any]) -> FieldValue {
    FieldValue(.arrayUnion(elements.map(AnySendableBox.init)))
  }

  @objc(fieldValueForArrayRemove:)
  public class func arrayRemove(_ elements: [Any]) -> FieldValue {
    FieldValue(.arrayRemove(elements.map(AnySendableBox.init)))
  }

  @objc(fieldValueForDoubleIncrement:)
  public class func increment(_ d: Double) -> FieldValue {
    FieldValue(.doubleIncrement(d))
  }

  @objc(fieldValueForIntegerIncrement:)
  public class func increment(_ l: Int64) -> FieldValue {
    FieldValue(.integerIncrement(l))
  }

  public class func vector(_ array: [Double]) -> VectorValue {
    VectorValue(array)
  }

  public override func isEqual(_ object: Any?) -> Bool {
    guard let other = object as? FieldValue else { return false }
    switch (kind, other.kind) {
    case (.delete, .delete), (.serverTimestamp, .serverTimestamp):
      return true
    case (.doubleIncrement(let a), .doubleIncrement(let b)):
      return a == b
    case (.integerIncrement(let a), .integerIncrement(let b)):
      return a == b
    case (.arrayUnion(let a), .arrayUnion(let b)):
      return (a.map(\.value) as NSArray).isEqual(b.map(\.value) as NSArray)
    case (.arrayRemove(let a), .arrayRemove(let b)):
      return (a.map(\.value) as NSArray).isEqual(b.map(\.value) as NSArray)
    default:
      return false
    }
  }

  public override var hash: Int {
    var hasher = Hasher()
    switch kind {
    case .delete: hasher.combine(0)
    case .serverTimestamp: hasher.combine(1)
    case .doubleIncrement(let d):
      hasher.combine(2)
      hasher.combine(d)
    case .integerIncrement(let i):
      hasher.combine(3)
      hasher.combine(i)
    case .arrayUnion(let elems):
      hasher.combine(4)
      hasher.combine(elems.count)
    case .arrayRemove(let elems):
      hasher.combine(5)
      hasher.combine(elems.count)
    }
    return hasher.finalize()
  }
}

/// Internal box carrying validated Foundation/Swift values across `@objc` boundaries.
struct AnySendableBox: @unchecked Sendable {
  let value: Any
}

// MARK: - Public Composite & Field Filters

@objc(FIRFilter)
public final class Filter: NSObject, @unchecked Sendable {
  enum Storage: Sendable {
    case field(FieldPath, FilterOperator, AnySendableBox)
    case and([Filter])
    case or([Filter])
  }

  let storage: Storage

  init(_ storage: Storage) {
    self.storage = storage
    super.init()
  }

  private static func parseDottedFieldPath(_ field: String) -> FieldPath {
    if field == "__name__" { return .keyFieldPath }
    return FieldPath(dotted: field)
  }

  // String field overloads
  @objc(filterWhereField:isEqualTo:)
  public class func whereField(_ field: String, isEqualTo value: Any) -> Filter {
    Filter(.field(parseDottedFieldPath(field), .equal, AnySendableBox(value: value)))
  }

  @objc(filterWhereField:isNotEqualTo:)
  public class func whereField(_ field: String, isNotEqualTo value: Any) -> Filter {
    Filter(.field(parseDottedFieldPath(field), .notEqual, AnySendableBox(value: value)))
  }

  @objc(filterWhereField:isLessThan:)
  public class func whereField(_ field: String, isLessThan value: Any) -> Filter {
    Filter(.field(parseDottedFieldPath(field), .lessThan, AnySendableBox(value: value)))
  }

  @objc(filterWhereField:isLessThanOrEqualTo:)
  public class func whereField(_ field: String, isLessThanOrEqualTo value: Any) -> Filter {
    Filter(.field(parseDottedFieldPath(field), .lessThanOrEqual, AnySendableBox(value: value)))
  }

  @objc(filterWhereField:isGreaterThan:)
  public class func whereField(_ field: String, isGreaterThan value: Any) -> Filter {
    Filter(.field(parseDottedFieldPath(field), .greaterThan, AnySendableBox(value: value)))
  }

  @objc(filterWhereField:isGreaterThanOrEqualTo:)
  public class func whereField(_ field: String, isGreaterOrEqualTo value: Any) -> Filter {
    Filter(.field(parseDottedFieldPath(field), .greaterThanOrEqual, AnySendableBox(value: value)))
  }

  public class func whereField(_ field: String, isGreaterThanOrEqualTo value: Any) -> Filter {
    whereField(field, isGreaterOrEqualTo: value)
  }

  @objc(filterWhereField:arrayContains:)
  public class func whereField(_ field: String, arrayContains value: Any) -> Filter {
    Filter(.field(parseDottedFieldPath(field), .arrayContains, AnySendableBox(value: value)))
  }

  @objc(filterWhereField:arrayContainsAny:)
  public class func whereField(_ field: String, arrayContainsAny values: [Any]) -> Filter {
    Filter(.field(parseDottedFieldPath(field), .arrayContainsAny, AnySendableBox(value: values)))
  }

  @objc(filterWhereField:in:)
  public class func whereField(_ field: String, in values: [Any]) -> Filter {
    Filter(.field(parseDottedFieldPath(field), .in, AnySendableBox(value: values)))
  }

  @objc(filterWhereField:notIn:)
  public class func whereField(_ field: String, notIn values: [Any]) -> Filter {
    Filter(.field(parseDottedFieldPath(field), .notIn, AnySendableBox(value: values)))
  }

  // FieldPath overloads
  public class func whereField(_ path: FieldPath, isEqualTo value: Any) -> Filter {
    Filter(.field(path, .equal, AnySendableBox(value: value)))
  }

  public class func whereField(_ path: FieldPath, isNotEqualTo value: Any) -> Filter {
    Filter(.field(path, .notEqual, AnySendableBox(value: value)))
  }

  public class func whereField(_ path: FieldPath, isLessThan value: Any) -> Filter {
    Filter(.field(path, .lessThan, AnySendableBox(value: value)))
  }

  public class func whereField(_ path: FieldPath, isLessThanOrEqualTo value: Any) -> Filter {
    Filter(.field(path, .lessThanOrEqual, AnySendableBox(value: value)))
  }

  public class func whereField(_ path: FieldPath, isGreaterThan value: Any) -> Filter {
    Filter(.field(path, .greaterThan, AnySendableBox(value: value)))
  }

  public class func whereField(_ path: FieldPath, isGreaterOrEqualTo value: Any) -> Filter {
    Filter(.field(path, .greaterThanOrEqual, AnySendableBox(value: value)))
  }

  public class func whereField(_ path: FieldPath, isGreaterThanOrEqualTo value: Any) -> Filter {
    whereField(path, isGreaterOrEqualTo: value)
  }

  public class func whereField(_ path: FieldPath, arrayContains value: Any) -> Filter {
    Filter(.field(path, .arrayContains, AnySendableBox(value: value)))
  }

  public class func whereField(_ path: FieldPath, arrayContainsAny values: [Any]) -> Filter {
    Filter(.field(path, .arrayContainsAny, AnySendableBox(value: values)))
  }

  public class func whereField(_ path: FieldPath, in values: [Any]) -> Filter {
    Filter(.field(path, .in, AnySendableBox(value: values)))
  }

  public class func whereField(_ path: FieldPath, notIn values: [Any]) -> Filter {
    Filter(.field(path, .notIn, AnySendableBox(value: values)))
  }

  @objc(andFilterWithFilters:)
  public class func andFilter(_ filters: [Filter]) -> Filter {
    Filter(.and(filters))
  }

  @objc(orFilterWithFilters:)
  public class func orFilter(_ filters: [Filter]) -> Filter {
    Filter(.or(filters))
  }

  func toCoreFilter(databaseID: DatabaseID, collectionPath: ResourcePath, isCollectionGroup: Bool) throws -> FirestoreCore.Filter {
    switch storage {
    case .and(let sub):
      let mapped = try sub.map {
        try $0.toCoreFilter(databaseID: databaseID, collectionPath: collectionPath, isCollectionGroup: isCollectionGroup)
      }
      return mapped.count == 1 ? mapped[0] : .and(mapped)
    case .or(let sub):
      let mapped = try sub.map {
        try $0.toCoreFilter(databaseID: databaseID, collectionPath: collectionPath, isCollectionGroup: isCollectionGroup)
      }
      return mapped.count == 1 ? mapped[0] : .or(mapped)
    case .field(let fp, let op, let boxed):
      let coreVal: FirestoreValue
      if fp.isKeyFieldPath {
        coreVal = try UserDataConverter.parseDocumentKeyFilterValue(
          boxed.value,
          op: op,
          databaseID: databaseID,
          collectionPath: collectionPath,
          isCollectionGroup: isCollectionGroup
        )
      } else {
        coreVal = try UserDataConverter.parseQueryValue(boxed.value, databaseID: databaseID)
      }
      return .field(fp, op, coreVal)
    }
  }
}

// MARK: - UserDataConverter (Public Swift/ObjC Values <-> FirestoreValue / Mutations)

struct ParsedSetData {
  let data: ObjectValue
  let fieldMask: Set<FieldPath>?
  let transforms: [FieldTransform]
}

enum UserDataConverter {
  static func parseDottedFieldPath(_ raw: String) throws -> FieldPath {
    guard !raw.isEmpty else {
      throw FirestoreErrorCode.invalidArgument.makeNSError(description: "Invalid field path (\"\"). Paths must not be empty.")
    }
    if raw == "__name__" { return .keyFieldPath }
    if raw.hasPrefix(".") || raw.hasSuffix(".") || raw.contains("..") {
      throw FirestoreErrorCode.invalidArgument.makeNSError(
        description: "Invalid field path (\(raw)). Paths must not start or end with '.' or contain '..'."
      )
    }
    let badChars = CharacterSet(charactersIn: "~*/[]")
    if raw.rangeOfCharacter(from: badChars) != nil {
      throw FirestoreErrorCode.invalidArgument.makeNSError(
        description: "Invalid field path (\(raw)). Paths must not contain '~', '*', '/', '[', or ']'."
      )
    }
    return FieldPath(raw.split(separator: ".", omittingEmptySubsequences: false).map(String.init))
  }

  static func parseSetData(
    _ input: [String: Any],
    databaseID: DatabaseID
  ) throws -> ParsedSetData {
    var transforms: [FieldTransform] = []
    var mask = Set<FieldPath>()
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
    var collectedMask = Set<FieldPath>()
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
      var explicitMask = Set<FieldPath>()
      for rawField in mergeFields {
        let fp: FieldPath
        if let s = rawField as? String {
          fp = try parseDottedFieldPath(s)
        } else if let f = rawField as? FieldPath {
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
      var filteredMask = Set<FieldPath>()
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

  static func parseUpdateData(
    _ input: [AnyHashable: Any],
    databaseID: DatabaseID
  ) throws -> (data: ObjectValue, mask: Set<FieldPath>, transforms: [FieldTransform]) {
    var obj = ObjectValue()
    var mask = Set<FieldPath>()
    var transforms: [FieldTransform] = []

    for (rawKey, rawValue) in input {
      let fp: FieldPath
      if let s = rawKey as? String {
        fp = try parseDottedFieldPath(s)
      } else if let f = rawKey as? FieldPath {
        fp = f
      } else {
        throw FirestoreErrorCode.invalidArgument.makeNSError(
          description: "Update data keys must be String or FieldPath."
        )
      }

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
        case .arrayUnion(let elems):
          let vals = try elems.map { try parseQueryValue($0.value, databaseID: databaseID) }
          transforms.append(FieldTransform(fieldPath: fp, operation: .arrayUnion(vals)))
        case .arrayRemove(let elems):
          let vals = try elems.map { try parseQueryValue($0.value, databaseID: databaseID) }
          transforms.append(FieldTransform(fieldPath: fp, operation: .arrayRemove(vals)))
        }
      } else {
        var nestedMask = Set<FieldPath>()
        if let parsed = try parseDataValue(
          rawValue,
          path: fp.segments,
          allowDelete: false,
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

  static func parseQueryValue(_ raw: Any, databaseID: DatabaseID) throws -> FirestoreValue {
    var mask = Set<FieldPath>()
    var transforms: [FieldTransform] = []
    guard
      let val = try parseDataValue(
        raw,
        path: [],
        allowDelete: false,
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
    if let gp = raw as? GeoPoint { return .geoPoint(gp) }
    if let vec = raw as? VectorValue { return .vector(vec) }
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
    if op == .in || op == .notIn {
      guard let arr = raw as? [Any] else {
        throw FirestoreErrorCode.invalidArgument.makeNSError(
          description: "in/notIn filter on FieldPath.documentID() requires an array of document IDs or DocumentReferences."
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
    isCollectionGroup: Bool
  ) throws -> FirestoreValue {
    if let docRef = raw as? DocumentReference {
      return .reference(DocumentReferenceValue(databaseID: docRef.firestore.databaseID, key: docRef.key))
    }
    if let str = raw as? String {
      guard !str.isEmpty else {
        throw FirestoreErrorCode.invalidArgument.makeNSError(
          description: "When querying with FieldPath.documentID(), document ID must be a non-empty String or DocumentReference."
        )
      }
      if isCollectionGroup {
        let rp = try ResourcePath.parse(str)
        guard rp.segments.count % 2 == 0, !rp.segments.isEmpty else {
          throw FirestoreErrorCode.invalidArgument.makeNSError(
            description: "When querying a collection group by FieldPath.documentID(), the value provided must result in a valid document path."
          )
        }
        return .reference(DocumentReferenceValue(databaseID: databaseID, key: DocumentKey(path: rp)))
      } else {
        if str.contains("/") {
          throw FirestoreErrorCode.invalidArgument.makeNSError(
            description: "When querying a collection by FieldPath.documentID(), you cannot provide a path with '/'."
          )
        }
        let rp = ResourcePath(collectionPath.segments + [str])
        return .reference(DocumentReferenceValue(databaseID: databaseID, key: DocumentKey(path: rp)))
      }
    }
    throw FirestoreErrorCode.invalidArgument.makeNSError(
      description: "FieldPath.documentID() filter requires a String or DocumentReference value."
    )
  }

  private static func parseMap(
    _ dict: [String: Any],
    path: [String],
    allowDelete: Bool,
    collectMask: Bool,
    databaseID: DatabaseID,
    mask: inout Set<FieldPath>,
    transforms: inout [FieldTransform]
  ) throws -> [RawUTF8Key: FirestoreValue] {
    if dict.isEmpty && collectMask && !path.isEmpty {
      mask.insert(FieldPath(path))
      return [:]
    }
    var out: [RawUTF8Key: FirestoreValue] = [:]
    out.reserveCapacity(dict.count)
    for (k, v) in dict {
      let childPath = path + [k]
      if let parsed = try parseDataValue(
        v,
        path: childPath,
        allowDelete: allowDelete,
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
    collectMask: Bool,
    inArray: Bool,
    databaseID: DatabaseID,
    mask: inout Set<FieldPath>,
    transforms: inout [FieldTransform]
  ) throws -> FirestoreValue? {
    if let fv = raw as? FieldValue {
      guard !inArray else {
        throw FirestoreErrorCode.invalidArgument.makeNSError(
          description: "FieldValue sentinels are not supported inside arrays."
        )
      }
      let fp = FieldPath(path)
      switch fv.kind {
      case .delete:
        guard allowDelete else {
          throw FirestoreErrorCode.invalidArgument.makeNSError(
            description: "FieldValue.delete() can only be used with updateData() or setData() with merge."
          )
        }
        mask.insert(fp)
        return nil
      case .serverTimestamp:
        transforms.append(FieldTransform(fieldPath: fp, operation: .serverTimestamp))
        return nil
      case .doubleIncrement(let d):
        transforms.append(FieldTransform(fieldPath: fp, operation: .increment(.double(d))))
        return nil
      case .integerIncrement(let i):
        transforms.append(FieldTransform(fieldPath: fp, operation: .increment(.integer(i))))
        return nil
      case .arrayUnion(let elems):
        let vals = try elems.map { try parseQueryValue($0.value, databaseID: databaseID) }
        transforms.append(FieldTransform(fieldPath: fp, operation: .arrayUnion(vals)))
        return nil
      case .arrayRemove(let elems):
        let vals = try elems.map { try parseQueryValue($0.value, databaseID: databaseID) }
        transforms.append(FieldTransform(fieldPath: fp, operation: .arrayRemove(vals)))
        return nil
      }
    }

    if raw is NSNull {
      if collectMask && !path.isEmpty { mask.insert(FieldPath(path)) }
      return .null
    }
    // Check Swift Bool (exact dynamic type, not NSNumber(value: 0/1)) BEFORE NSNumber.
    if type(of: raw) == Bool.self, let b = raw as? Bool {
      if collectMask && !path.isEmpty { mask.insert(FieldPath(path)) }
      return .boolean(b)
    }
    if let num = raw as? NSNumber {
      if CFGetTypeID(num) == CFBooleanGetTypeID() {
        if collectMask && !path.isEmpty { mask.insert(FieldPath(path)) }
        return .boolean(num.boolValue)
      }
      let objCType = String(cString: num.objCType)
      if objCType == "f" || objCType == "d" {
        if collectMask && !path.isEmpty { mask.insert(FieldPath(path)) }
        return .double(num.doubleValue)
      }
      if collectMask && !path.isEmpty { mask.insert(FieldPath(path)) }
      return .integer(num.int64Value)
    }
    if let i = raw as? Int {
      if collectMask && !path.isEmpty { mask.insert(FieldPath(path)) }
      return .integer(Int64(i))
    }
    if let i = raw as? Int64 {
      if collectMask && !path.isEmpty { mask.insert(FieldPath(path)) }
      return .integer(i)
    }
    if let d = raw as? Double {
      if collectMask && !path.isEmpty { mask.insert(FieldPath(path)) }
      return .double(d)
    }
    if let f = raw as? Float {
      if collectMask && !path.isEmpty { mask.insert(FieldPath(path)) }
      return .double(Double(f))
    }
    if let s = raw as? String {
      if collectMask && !path.isEmpty { mask.insert(FieldPath(path)) }
      return .string(s)
    }
    if let data = raw as? Data {
      if collectMask && !path.isEmpty { mask.insert(FieldPath(path)) }
      return .bytes(data)
    }
    if let ts = raw as? Timestamp {
      if collectMask && !path.isEmpty { mask.insert(FieldPath(path)) }
      return .timestamp(toCoreTimestamp(ts))
    }
    if let coreTS = raw as? FirestoreCore.Timestamp {
      if collectMask && !path.isEmpty { mask.insert(FieldPath(path)) }
      return .timestamp(coreTS)
    }
    if let date = raw as? Date {
      if collectMask && !path.isEmpty { mask.insert(FieldPath(path)) }
      return .timestamp(toCoreTimestamp(Timestamp(date: date)))
    }
    if let gp = raw as? GeoPoint {
      if collectMask && !path.isEmpty { mask.insert(FieldPath(path)) }
      return .geoPoint(gp)
    }
    if let vec = raw as? VectorValue {
      if collectMask && !path.isEmpty { mask.insert(FieldPath(path)) }
      return .vector(vec)
    }
    if let docRef = raw as? DocumentReference {
      if collectMask && !path.isEmpty { mask.insert(FieldPath(path)) }
      return .reference(DocumentReferenceValue(databaseID: docRef.firestore.databaseID, key: docRef.key))
    }
    if let arr = raw as? [Any] {
      guard !inArray else {
        throw FirestoreErrorCode.invalidArgument.makeNSError(
          description: "Nested arrays are not supported."
        )
      }
      var parsedElems: [FirestoreValue] = []
      parsedElems.reserveCapacity(arr.count)
      for elem in arr {
        if let v = try parseDataValue(
          elem,
          path: path,
          allowDelete: false,
          collectMask: false,
          inArray: true,
          databaseID: databaseID,
          mask: &mask,
          transforms: &transforms
        ) {
          parsedElems.append(v)
        }
      }
      if collectMask && !path.isEmpty { mask.insert(FieldPath(path)) }
      return .array(parsedElems)
    }
    if let dict = raw as? [String: Any] {
      let nested = try parseMap(
        dict,
        path: path,
        allowDelete: allowDelete,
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
        if collectMask && !path.isEmpty { mask.insert(FieldPath(path)) }
        return .null
      }
      if let unwrapped = mirror.children.first?.value {
        return try parseDataValue(
          unwrapped,
          path: path,
          allowDelete: allowDelete,
          collectMask: collectMask,
          inArray: inArray,
          databaseID: databaseID,
          mask: &mask,
          transforms: &transforms
        )
      }
    }

    throw FirestoreErrorCode.invalidArgument.makeNSError(
      description: "Unsupported Firestore data type: \(type(of: raw))."
    )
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
      return gp
    case .array(let arr):
      return arr.map { toSwiftValue($0, firestore: firestore, serverTimestampBehavior: serverTimestampBehavior) }
    case .vector(let vec):
      return vec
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
