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

/// An immutable object representing a geographic point in Firestore (`latitude` and `longitude`).
// SAFETY: Immutable `let` `latitude` and `longitude` properties.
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

/// Represents a vector type in Firestore documents for vector embeddings and nearest-neighbor search.
// SAFETY: Immutable `let` array of `Double` values.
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

/// A `FieldPath` refers to a field in a document, supporting fields containing special characters.
// SAFETY: Immutable `corePath` value type.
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

/// Configures the behavior of `getDocument` and `getDocuments` calls (`default`, `server`, or `cache`).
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

/// Controls the return value for server timestamps that have not yet been set to their final value.
@objc(FIRServerTimestampBehavior)
public enum ServerTimestampBehavior: Int, Sendable, Equatable {
  case none = 0
  case estimate = 1
  case previous = 2
}

/// The type of change that occurred to a document in a query snapshot (`added`, `modified`, or `removed`).
@objc(FIRDocumentChangeType)
public enum DocumentChangeType: Int, Sendable, Equatable {
  case added = 0
  case modified = 1
  case removed = 2
}

/// Configures the data source for `AggregateQuery` execution (`server`).
@objc(FIRAggregateSource)
public enum AggregateSource: Int, Sendable, Equatable {
  case server = 0
}

/// The execution state of a `LoadBundleTask` (`error`, `inProgress`, or `success`).
@objc(FIRLoadBundleTaskState)
public enum LoadBundleTaskState: Int, Sendable, Equatable {
  case error = 0
  case inProgress = 1
  case success = 2
}

/// Metadata about a snapshot, describing the state of the snapshot.
// SAFETY: Immutable `hasPendingWrites` and `isFromCache` booleans.
@objc(FIRSnapshotMetadata)
public final class SnapshotMetadata: NSObject, @unchecked Sendable {
  @objc public let hasPendingWrites: Bool
  @objc public let isFromCache: Bool

  private static let cachedSyncedServer = SnapshotMetadata(hasPendingWrites: false, isFromCache: false)
  private static let cachedPendingServer = SnapshotMetadata(hasPendingWrites: true, isFromCache: false)
  private static let cachedSyncedLocal = SnapshotMetadata(hasPendingWrites: false, isFromCache: true)
  private static let cachedPendingLocal = SnapshotMetadata(hasPendingWrites: true, isFromCache: true)

  static func shared(hasPendingWrites: Bool, isFromCache: Bool) -> SnapshotMetadata {
    switch (hasPendingWrites, isFromCache) {
    case (false, false): return cachedSyncedServer
    case (true, false): return cachedPendingServer
    case (false, true): return cachedSyncedLocal
    case (true, true): return cachedPendingLocal
    }
  }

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

/// Represents a listener that can be removed by calling `remove()`.
@objc(FIRListenerRegistration)
public protocol ListenerRegistration: NSObjectProtocol {
  @objc func remove()
}

// MARK: - FieldValue Sentinels

/// Sentinel values that can be used when writing document fields with `setData()` or `updateData()`.
// SAFETY: Immutable `kind` enum storing Sendable payloads.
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
// SAFETY: Transfers non-Sendable Objective-C/user values across async hops while preserving single-owner / user-queue access invariants.
struct UncheckedSendableBox<Value>: @unchecked Sendable {
  // SAFETY: Closures are invoked exclusively on `FirestoreSettings.dispatchQueue` or the dedicated
  // transaction worker queue; boxed Foundation values are immutable at the point of capture.
  let value: Value
}

// MARK: - Public Composite & Field Filters

/// A `Filter` represents a restriction on one or more field values for use in a Firestore `Query`.
// SAFETY: Immutable filter specification value.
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

