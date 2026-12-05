import CoreFoundation
#if canImport(FirebaseCore)
internal import FirestoreCore
@_exported import class FirebaseCore.Timestamp
#else
public import FirestoreCore
#endif
import Foundation

// MARK: - Re-exported Core Value Types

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
func truncateTimestampToMicroseconds(_ ts: FirestoreCore.Timestamp) -> FirestoreCore.Timestamp {
  // Mirrors FSTUserDataReader.mm:730 (`TimestampInternal::Truncate`):
  // Firestore backend stores timestamps with microsecond precision.
  FirestoreCore.Timestamp(seconds: ts.seconds, nanoseconds: (ts.nanoseconds / 1000) * 1000)
}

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

@objc(FIRGeoPoint)
public final class GeoPoint: NSObject, NSCopying, @unchecked Sendable {
  @objc public let latitude: Double
  @objc public let longitude: Double

  @objc(initWithLatitude:longitude:)
  public init(latitude: Double, longitude: Double) {
    if latitude.isNaN || latitude < -90.0 || latitude > 90.0 {
      throwInvalidArgument(
        String(format: "GeoPoint requires a latitude value in the range of [-90, 90], but was %g", latitude)
      )
    }
    if longitude.isNaN || longitude < -180.0 || longitude > 180.0 {
      throwInvalidArgument(
        String(format: "GeoPoint requires a longitude value in the range of [-180, 180], but was %g", longitude)
      )
    }
    self.latitude = latitude
    self.longitude = longitude
    super.init()
  }

  convenience init(core: FirestoreCore.GeoPoint) {
    self.init(latitude: core.latitude, longitude: core.longitude)
  }

  var coreGeoPoint: FirestoreCore.GeoPoint {
    FirestoreCore.GeoPoint(latitude: latitude, longitude: longitude)
  }

  public func copy(with zone: NSZone? = nil) -> Any {
    GeoPoint(latitude: latitude, longitude: longitude)
  }

  @objc(compare:)
  public func compare(_ other: GeoPoint) -> ComparisonResult {
    if latitude < other.latitude { return .orderedAscending }
    if latitude > other.latitude { return .orderedDescending }
    if longitude < other.longitude { return .orderedAscending }
    if longitude > other.longitude { return .orderedDescending }
    return .orderedSame
  }

  public override func isEqual(_ object: Any?) -> Bool {
    guard let other = object as? GeoPoint else { return false }
    return latitude == other.latitude && longitude == other.longitude
  }

  public override var hash: Int {
    var hasher = Hasher()
    hasher.combine(latitude)
    hasher.combine(longitude)
    return hasher.finalize()
  }
}

@objc(FIRVectorValue)
public final class VectorValue: NSObject, NSCopying, @unchecked Sendable {
  let coreVector: FirestoreCore.VectorValue

  public init(_ array: [Double]) {
    self.coreVector = FirestoreCore.VectorValue(array)
    super.init()
  }

  @objc(initWithArray:)
  public init(objcArray array: [NSNumber]) {
    self.coreVector = FirestoreCore.VectorValue(array.map(\.doubleValue))
    super.init()
  }

  init(core: FirestoreCore.VectorValue) {
    self.coreVector = core
    super.init()
  }

  public var array: [Double] { coreVector.values }

  @objc(array)
  public var objcArray: [NSNumber] {
    coreVector.values.map(NSNumber.init(value:))
  }

  public func copy(with zone: NSZone? = nil) -> Any {
    VectorValue(core: coreVector)
  }

  public override func isEqual(_ object: Any?) -> Bool {
    guard let other = object as? VectorValue else { return false }
    return coreVector == other.coreVector
  }

  public override var hash: Int {
    coreVector.hashValue
  }
}

@objc(FIRFieldPath)
public final class FieldPath: NSObject, NSCopying, @unchecked Sendable {
  let corePath: FirestoreCore.FieldPath

  @objc(initWithFields:)
  public init(_ fieldNames: [String]) {
    if fieldNames.isEmpty {
      throwInvalidArgument("Invalid field path. Provided names must not be empty.")
    }
    for (idx, name) in fieldNames.enumerated() {
      if name.isEmpty {
        throwInvalidArgument("Invalid field name at index \(idx). Field names must not be empty.")
      }
    }
    self.corePath = FirestoreCore.FieldPath(fieldNames)
    super.init()
  }

  init(core: FirestoreCore.FieldPath) {
    self.corePath = core
    super.init()
  }

  @objc(documentID)
  public class func documentID() -> FieldPath {
    FieldPath(core: .keyFieldPath)
  }

  public func copy(with zone: NSZone? = nil) -> Any {
    FieldPath(core: corePath)
  }

  public override func isEqual(_ object: Any?) -> Bool {
    guard let other = object as? FieldPath else { return false }
    return corePath == other.corePath
  }

  public override var hash: Int {
    corePath.hashValue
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
    case arrayUnion([UncheckedSendableBox<Any>])
    case arrayRemove([UncheckedSendableBox<Any>])
    case doubleIncrement(Double)
    case integerIncrement(Int64)
    case doubleMinimum(Double)
    case integerMinimum(Int64)
    case doubleMaximum(Double)
    case integerMaximum(Int64)
  }

  let kind: Kind

  var methodName: String {
    switch kind {
    case .delete: return "FieldValue.delete()"
    case .serverTimestamp: return "FieldValue.serverTimestamp()"
    case .arrayUnion: return "FieldValue.arrayUnion()"
    case .arrayRemove: return "FieldValue.arrayRemove()"
    case .doubleIncrement, .integerIncrement: return "FieldValue.increment()"
    case .doubleMinimum, .integerMinimum: return "FieldValue.minimum()"
    case .doubleMaximum, .integerMaximum: return "FieldValue.maximum()"
    }
  }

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
    FieldValue(.arrayUnion(elements.map(UncheckedSendableBox.init)))
  }

  @objc(fieldValueForArrayRemove:)
  public class func arrayRemove(_ elements: [Any]) -> FieldValue {
    FieldValue(.arrayRemove(elements.map(UncheckedSendableBox.init)))
  }

  @objc(fieldValueForDoubleIncrement:)
  public class func increment(_ d: Double) -> FieldValue {
    FieldValue(.doubleIncrement(d))
  }

  @objc(fieldValueForIntegerIncrement:)
  public class func increment(_ l: Int64) -> FieldValue {
    FieldValue(.integerIncrement(l))
  }

  @objc(fieldValueForDoubleMinimum:)
  public class func minimum(_ d: Double) -> FieldValue {
    FieldValue(.doubleMinimum(d))
  }

  @objc(fieldValueForIntegerMinimum:)
  public class func minimum(_ l: Int64) -> FieldValue {
    FieldValue(.integerMinimum(l))
  }

  @objc(fieldValueForDoubleMaximum:)
  public class func maximum(_ d: Double) -> FieldValue {
    FieldValue(.doubleMaximum(d))
  }

  @objc(fieldValueForIntegerMaximum:)
  public class func maximum(_ l: Int64) -> FieldValue {
    FieldValue(.integerMaximum(l))
  }

  public class func vector(_ array: [Double]) -> VectorValue {
    VectorValue(array)
  }

  @objc(vectorWithArray:)
  public class func _objcVector(_ array: [NSNumber]) -> VectorValue {
    VectorValue(objcArray: array)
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
    case (.doubleMinimum(let a), .doubleMinimum(let b)):
      return a == b
    case (.integerMinimum(let a), .integerMinimum(let b)):
      return a == b
    case (.doubleMaximum(let a), .doubleMaximum(let b)):
      return a == b
    case (.integerMaximum(let a), .integerMaximum(let b)):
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
    case .doubleMinimum(let d):
      hasher.combine(6)
      hasher.combine(d)
    case .integerMinimum(let i):
      hasher.combine(7)
      hasher.combine(i)
    case .doubleMaximum(let d):
      hasher.combine(8)
      hasher.combine(d)
    case .integerMaximum(let i):
      hasher.combine(9)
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

/// Typed sendable wrapper for Objective-C values and callback closures whose cross-thread access
/// is synchronized by the owning Firestore dispatch queue or immutable value contract.
struct UncheckedSendableBox<Value>: @unchecked Sendable {
  // SAFETY: Closures are invoked exclusively on `FirestoreSettings.dispatchQueue` or the dedicated
  // transaction worker queue; boxed Foundation values are immutable at the point of capture.
  let value: Value
}

// MARK: - Public Composite & Field Filters

@objc(FIRFilter)
public final class Filter: NSObject, @unchecked Sendable {
  // SAFETY: `storage` is immutable after initialization.
  enum Storage: Sendable {
    case field(FirestoreCore.FieldPath, FilterOperator, UncheckedSendableBox<Any>)
    case and([Filter])
    case or([Filter])
  }

  let storage: Storage

  init(_ storage: Storage) {
    self.storage = storage
    super.init()
  }

  private static func parseDottedFieldPath(_ field: String) -> FirestoreCore.FieldPath {
    do {
      return try UserDataConverter.parseDottedFieldPath(field)
    } catch {
      throwInvalidArgument(error.localizedDescription)
    }
  }

  // String field overloads
  @objc(filterWhereField:isEqualTo:)
  public class func whereField(_ field: String, isEqualTo value: Any) -> Filter {
    Filter(.field(parseDottedFieldPath(field), .equal, UncheckedSendableBox(value: value)))
  }

  @objc(filterWhereField:isNotEqualTo:)
  public class func whereField(_ field: String, isNotEqualTo value: Any) -> Filter {
    Filter(.field(parseDottedFieldPath(field), .notEqual, UncheckedSendableBox(value: value)))
  }

  @objc(filterWhereField:isLessThan:)
  public class func whereField(_ field: String, isLessThan value: Any) -> Filter {
    Filter(.field(parseDottedFieldPath(field), .lessThan, UncheckedSendableBox(value: value)))
  }

  @objc(filterWhereField:isLessThanOrEqualTo:)
  public class func whereField(_ field: String, isLessThanOrEqualTo value: Any) -> Filter {
    Filter(.field(parseDottedFieldPath(field), .lessThanOrEqual, UncheckedSendableBox(value: value)))
  }

  @objc(filterWhereField:isGreaterThan:)
  public class func whereField(_ field: String, isGreaterThan value: Any) -> Filter {
    Filter(.field(parseDottedFieldPath(field), .greaterThan, UncheckedSendableBox(value: value)))
  }

  @objc(filterWhereField:isGreaterThanOrEqualTo:)
  public class func whereField(_ field: String, isGreaterOrEqualTo value: Any) -> Filter {
    Filter(.field(parseDottedFieldPath(field), .greaterThanOrEqual, UncheckedSendableBox(value: value)))
  }

  public class func whereField(_ field: String, isGreaterThanOrEqualTo value: Any) -> Filter {
    whereField(field, isGreaterOrEqualTo: value)
  }

  @objc(filterWhereField:arrayContains:)
  public class func whereField(_ field: String, arrayContains value: Any) -> Filter {
    Filter(.field(parseDottedFieldPath(field), .arrayContains, UncheckedSendableBox(value: value)))
  }

  @objc(filterWhereField:arrayContainsAny:)
  public class func whereField(_ field: String, arrayContainsAny values: [Any]) -> Filter {
    Filter(.field(parseDottedFieldPath(field), .arrayContainsAny, UncheckedSendableBox(value: values)))
  }

  @objc(filterWhereField:in:)
  public class func whereField(_ field: String, in values: [Any]) -> Filter {
    Filter(.field(parseDottedFieldPath(field), .in, UncheckedSendableBox(value: values)))
  }

  @objc(filterWhereField:notIn:)
  public class func whereField(_ field: String, notIn values: [Any]) -> Filter {
    Filter(.field(parseDottedFieldPath(field), .notIn, UncheckedSendableBox(value: values)))
  }

  // FieldPath overloads
  @objc(filterWhereFieldPath:isEqualTo:)
  public class func whereField(_ path: FieldPath, isEqualTo value: Any) -> Filter {
    Filter(.field(path.corePath, .equal, UncheckedSendableBox(value: value)))
  }

  @objc(filterWhereFieldPath:isNotEqualTo:)
  public class func whereField(_ path: FieldPath, isNotEqualTo value: Any) -> Filter {
    Filter(.field(path.corePath, .notEqual, UncheckedSendableBox(value: value)))
  }

  @objc(filterWhereFieldPath:isLessThan:)
  public class func whereField(_ path: FieldPath, isLessThan value: Any) -> Filter {
    Filter(.field(path.corePath, .lessThan, UncheckedSendableBox(value: value)))
  }

  @objc(filterWhereFieldPath:isLessThanOrEqualTo:)
  public class func whereField(_ path: FieldPath, isLessThanOrEqualTo value: Any) -> Filter {
    Filter(.field(path.corePath, .lessThanOrEqual, UncheckedSendableBox(value: value)))
  }

  @objc(filterWhereFieldPath:isGreaterThan:)
  public class func whereField(_ path: FieldPath, isGreaterThan value: Any) -> Filter {
    Filter(.field(path.corePath, .greaterThan, UncheckedSendableBox(value: value)))
  }

  @objc(filterWhereFieldPath:isGreaterThanOrEqualTo:)
  public class func whereField(_ path: FieldPath, isGreaterOrEqualTo value: Any) -> Filter {
    Filter(.field(path.corePath, .greaterThanOrEqual, UncheckedSendableBox(value: value)))
  }

  public class func whereField(_ path: FieldPath, isGreaterThanOrEqualTo value: Any) -> Filter {
    whereField(path, isGreaterOrEqualTo: value)
  }

  @objc(filterWhereFieldPath:arrayContains:)
  public class func whereField(_ path: FieldPath, arrayContains value: Any) -> Filter {
    Filter(.field(path.corePath, .arrayContains, UncheckedSendableBox(value: value)))
  }

  @objc(filterWhereFieldPath:arrayContainsAny:)
  public class func whereField(_ path: FieldPath, arrayContainsAny values: [Any]) -> Filter {
    Filter(.field(path.corePath, .arrayContainsAny, UncheckedSendableBox(value: values)))
  }

  @objc(filterWhereFieldPath:in:)
  public class func whereField(_ path: FieldPath, in values: [Any]) -> Filter {
    Filter(.field(path.corePath, .in, UncheckedSendableBox(value: values)))
  }

  @objc(filterWhereFieldPath:notIn:)
  public class func whereField(_ path: FieldPath, notIn values: [Any]) -> Filter {
    Filter(.field(path.corePath, .notIn, UncheckedSendableBox(value: values)))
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
      } else if op == .in || op == .notIn || op == .arrayContainsAny {
        let opLabel: String
        switch op {
        case .in: opLabel = "in"
        case .notIn: opLabel = "notIn"
        case .arrayContainsAny: opLabel = "arrayContainsAny"
        default: opLabel = op.rawValue
        }
        guard let arr = boxed.value as? [Any], !arr.isEmpty else {
          throw FirestoreErrorCode.invalidArgument.makeNSError(
            description: "Invalid Query. A non-empty array is required for '\(opLabel)' filters."
          )
        }
        let elems = try arr.map { try UserDataConverter.parseQueryValue($0, databaseID: databaseID) }
        coreVal = .array(elems)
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
      case .doubleMinimum(let d):
        transforms.append(FieldTransform(fieldPath: fp, operation: .minimum(.double(d))))
        return nil
      case .integerMinimum(let i):
        transforms.append(FieldTransform(fieldPath: fp, operation: .minimum(.integer(i))))
        return nil
      case .doubleMaximum(let d):
        transforms.append(FieldTransform(fieldPath: fp, operation: .maximum(.double(d))))
        return nil
      case .integerMaximum(let i):
        transforms.append(FieldTransform(fieldPath: fp, operation: .maximum(.integer(i))))
        return nil
      case .arrayUnion(let elems):
        let vals = try elems.map { try parseArrayTransformElement($0.value, databaseID: databaseID) }
        transforms.append(FieldTransform(fieldPath: fp, operation: .arrayUnion(vals)))
        return nil
      case .arrayRemove(let elems):
        let vals = try elems.map { try parseArrayTransformElement($0.value, databaseID: databaseID) }
        transforms.append(FieldTransform(fieldPath: fp, operation: .arrayRemove(vals)))
        return nil
      }
    }

    if raw is NSNull {
      if collectMask && !path.isEmpty { mask.insert(FirestoreCore.FieldPath(path)) }
      return .null
    }
    // Check Swift Bool (exact dynamic type, not NSNumber(value: 0/1)) BEFORE NSNumber.
    if type(of: raw) == Bool.self, let b = raw as? Bool {
      if collectMask && !path.isEmpty { mask.insert(FirestoreCore.FieldPath(path)) }
      return .boolean(b)
    }
    if let num = raw as? NSNumber {
      if CFGetTypeID(num) == CFBooleanGetTypeID() {
        if collectMask && !path.isEmpty { mask.insert(FirestoreCore.FieldPath(path)) }
        return .boolean(num.boolValue)
      }
      let objCType = String(cString: num.objCType)
      if objCType == "f" || objCType == "d" {
        if collectMask && !path.isEmpty { mask.insert(FirestoreCore.FieldPath(path)) }
        return .double(num.doubleValue)
      }
      if objCType == "Q" && num.uint64Value > UInt64(Int64.max) {
        throw FirestoreErrorCode.invalidArgument.makeNSError(
          description: withFieldSuffix("NSNumber (\(num)) is too large", path: path)
        )
      }
      if collectMask && !path.isEmpty { mask.insert(FirestoreCore.FieldPath(path)) }
      return .integer(num.int64Value)
    }
    if let i = raw as? Int {
      if collectMask && !path.isEmpty { mask.insert(FirestoreCore.FieldPath(path)) }
      return .integer(Int64(i))
    }
    if let i = raw as? Int64 {
      if collectMask && !path.isEmpty { mask.insert(FirestoreCore.FieldPath(path)) }
      return .integer(i)
    }
    if let d = raw as? Double {
      if collectMask && !path.isEmpty { mask.insert(FirestoreCore.FieldPath(path)) }
      return .double(d)
    }
    if let f = raw as? Float {
      if collectMask && !path.isEmpty { mask.insert(FirestoreCore.FieldPath(path)) }
      return .double(Double(f))
    }
    if let s = raw as? String {
      if collectMask && !path.isEmpty { mask.insert(FirestoreCore.FieldPath(path)) }
      return .string(s)
    }
    if let data = raw as? Data {
      if collectMask && !path.isEmpty { mask.insert(FirestoreCore.FieldPath(path)) }
      return .bytes(data)
    }
    if let ts = raw as? Timestamp {
      if collectMask && !path.isEmpty { mask.insert(FirestoreCore.FieldPath(path)) }
      return .timestamp(truncateTimestampToMicroseconds(toCoreTimestamp(ts)))
    }
    if let coreTS = raw as? FirestoreCore.Timestamp {
      if collectMask && !path.isEmpty { mask.insert(FirestoreCore.FieldPath(path)) }
      return .timestamp(truncateTimestampToMicroseconds(coreTS))
    }
    if let date = raw as? Date {
      if collectMask && !path.isEmpty { mask.insert(FirestoreCore.FieldPath(path)) }
      return .timestamp(truncateTimestampToMicroseconds(toCoreTimestamp(Timestamp(date: date))))
    }
    if let gp = raw as? GeoPoint {
      if collectMask && !path.isEmpty { mask.insert(FirestoreCore.FieldPath(path)) }
      return .geoPoint(gp.coreGeoPoint)
    }
    if let coreGP = raw as? FirestoreCore.GeoPoint {
      if collectMask && !path.isEmpty { mask.insert(FirestoreCore.FieldPath(path)) }
      return .geoPoint(coreGP)
    }
    if let vec = raw as? VectorValue {
      if collectMask && !path.isEmpty { mask.insert(FirestoreCore.FieldPath(path)) }
      return .vector(vec.coreVector)
    }
    if let coreVec = raw as? FirestoreCore.VectorValue {
      if collectMask && !path.isEmpty { mask.insert(FirestoreCore.FieldPath(path)) }
      return .vector(coreVec)
    }
    if let docRef = raw as? DocumentReference {
      if docRef.firestore.databaseID != databaseID {
        throw FirestoreErrorCode.invalidArgument.makeNSError(
          description: withFieldSuffix(
            "Document Reference is for database \(docRef.firestore.databaseID.projectID)/\(docRef.firestore.databaseID.databaseID) but should be for database \(databaseID.projectID)/\(databaseID.databaseID)",
            path: path
          )
        )
      }
      if collectMask && !path.isEmpty { mask.insert(FirestoreCore.FieldPath(path)) }
      return .reference(DocumentReferenceValue(databaseID: docRef.firestore.databaseID, key: docRef.key))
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
