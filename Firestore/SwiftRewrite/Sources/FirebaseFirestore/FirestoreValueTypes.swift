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
#if canImport(FirebaseCore)
  internal import FirestoreCore
  @_exported import class FirebaseCore.Timestamp
#else
  public import FirestoreCore
#endif
import Foundation

// MARK: - Re-exported Core Value Types

#if !canImport(FirebaseCore)
  /// A point in time represented as seconds and nanoseconds since the Unix epoch.
  public typealias Timestamp = FirestoreCore.Timestamp

  extension FirestoreCore.Timestamp {
    private static let minSupportedSeconds: Int64 = -62_135_596_800
    private static let maxSupportedSeconds: Int64 = 253_402_300_799
    private static let nanosPerSecond: Int32 = 1_000_000_000

    /// Creates a `Timestamp` from a `Date`, truncating fractional nanoseconds toward zero and
    /// clamping non-finite or out-of-range dates to Firestore's supported timestamp bounds.
    public init(date: Date) {
      let interval = date.timeIntervalSince1970
      if interval.isNaN {
        self.init(seconds: 0, nanoseconds: 0)
        return
      }
      if interval >= Double(Self.maxSupportedSeconds + 1) {
        self.init(seconds: Self.maxSupportedSeconds, nanoseconds: Self.nanosPerSecond - 1)
        return
      }
      if interval < Double(Self.minSupportedSeconds) {
        self.init(seconds: Self.minSupportedSeconds, nanoseconds: 0)
        return
      }
      var secondsDouble = 0.0
      var fraction = modf(interval, &secondsDouble)
      if fraction < 0 {
        fraction += 1.0
        secondsDouble -= 1.0
      }
      var secs = Int64(secondsDouble)
      var nanos = Int32(fraction * Double(Self.nanosPerSecond))
      if nanos >= Self.nanosPerSecond {
        secs += 1
        nanos -= Self.nanosPerSecond
      } else if nanos < 0 {
        secs -= 1
        nanos += Self.nanosPerSecond
      }
      if secs > Self.maxSupportedSeconds {
        self.init(seconds: Self.maxSupportedSeconds, nanoseconds: Self.nanosPerSecond - 1)
      } else if secs < Self.minSupportedSeconds {
        self.init(seconds: Self.minSupportedSeconds, nanoseconds: 0)
      } else {
        self.init(seconds: secs, nanoseconds: nanos)
      }
    }

    /// Converts this `Timestamp` to a `Date`.
    public func dateValue() -> Date {
      Date(
        timeIntervalSince1970: Double(seconds) + Double(nanoseconds) / Double(Self.nanosPerSecond)
      )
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
  /// The latitude of this geographic point in degrees, in the range `[-90, 90]`.
  @objc public let latitude: Double

  /// The longitude of this geographic point in degrees, in the range `[-180, 180]`.
  @objc public let longitude: Double

  /// Creates a `GeoPoint` with the provided `latitude` and `longitude`.
  @objc(initWithLatitude:longitude:)
  public init(latitude: Double, longitude: Double) {
    if latitude.isNaN || latitude < -90.0 || latitude > 90.0 {
      throwInvalidArgument(
        String(
          format: "GeoPoint requires a latitude value in the range of [-90, 90], but was %g",
          latitude
        )
      )
    }
    if longitude.isNaN || longitude < -180.0 || longitude > 180.0 {
      throwInvalidArgument(
        String(
          format: "GeoPoint requires a longitude value in the range of [-180, 180], but was %g",
          longitude
        )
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

  /// Returns `self` since `GeoPoint` is immutable.
  public func copy(with zone: NSZone? = nil) -> Any {
    self
  }

  /// Compares this `GeoPoint` against `other` by latitude then longitude.
  @objc(compare:)
  func compare(_ other: GeoPoint) -> ComparisonResult {
    if latitude < other.latitude { return .orderedAscending }
    if latitude > other.latitude { return .orderedDescending }
    if longitude < other.longitude { return .orderedAscending }
    if longitude > other.longitude { return .orderedDescending }
    return .orderedSame
  }

  /// Returns whether `object` is a `GeoPoint` with bitwise-equal latitude and longitude.
  override public func isEqual(_ object: Any?) -> Bool {
    guard let other = object as? GeoPoint else { return false }
    return FirestoreCompare.doubleBitwiseEqual(latitude, other.latitude)
      && FirestoreCompare.doubleBitwiseEqual(longitude, other.longitude)
  }

  /// Bitwise hash value consistent with `isEqual(_:)`.
  override public var hash: Int {
    var hasher = Hasher()
    FirestoreCompare.hashDoubleBitwise(latitude, into: &hasher)
    FirestoreCompare.hashDoubleBitwise(longitude, into: &hasher)
    return hasher.finalize()
  }

  /// Debug description of this `GeoPoint`.
  override public var description: String {
    String(format: "<FIRGeoPoint: (%f, %f)>", latitude, longitude)
  }
}

/// Represents a vector type in Firestore documents for vector embeddings and nearest-neighbor
/// search.
// SAFETY: Immutable `let` array of `Double` values.
@objc(FIRVectorValue)
public final class VectorValue: NSObject, NSCopying, @unchecked Sendable {
  let coreVector: FirestoreCore.VectorValue

  /// Creates a `VectorValue` constructed with a copy of the given array of `Double` values.
  public init(_ array: [Double]) {
    coreVector = FirestoreCore.VectorValue(array)
    super.init()
  }

  /// Objective-C initializer accepting an array of `NSNumber` elements.
  @available(swift, obsoleted: 1.0)
  @objc(initWithArray:)
  public init(objcArray array: [NSNumber]) {
    coreVector = FirestoreCore.VectorValue(array.map(\.doubleValue))
    super.init()
  }

  init(core: FirestoreCore.VectorValue) {
    coreVector = core
    super.init()
  }

  /// Returns a copy of the raw `Double` array that represents the vector.
  public var array: [Double] { coreVector.values }

  /// Objective-C accessor returning the vector elements as `[NSNumber]`.
  @available(swift, obsoleted: 1.0)
  @objc(array)
  public var objcArray: [NSNumber] {
    coreVector.values.map(NSNumber.init(value:))
  }

  /// Returns `self` since `VectorValue` is immutable.
  public func copy(with zone: NSZone? = nil) -> Any {
    self
  }

  /// Returns whether `object` is a `VectorValue` with identical elements.
  override public func isEqual(_ object: Any?) -> Bool {
    guard let other = object as? VectorValue else { return false }
    return coreVector == other.coreVector
  }

  /// Hash value combining the vector elements.
  override public var hash: Int {
    coreVector.hashValue
  }

  /// Debug description of this `VectorValue`.
  override public var description: String {
    "<FIRVectorValue: \(coreVector.values)>"
  }
}

/// A `FieldPath` refers to a field in a document, supporting fields containing special characters.
// SAFETY: Immutable `corePath` value type.
@objc(FIRFieldPath)
public final class FieldPath: NSObject, NSCopying, @unchecked Sendable {
  let corePath: FirestoreCore.FieldPath

  /// Creates a `FieldPath` from an array of non-empty field name segments.
  @objc(initWithFields:)
  public init(_ fieldNames: [String]) {
    if fieldNames.isEmpty {
      throwInvalidArgument("Invalid field path. Provided names must not be empty.")
    }
    for (idx, name) in fieldNames.enumerated() where name.isEmpty {
      throwInvalidArgument("Invalid field name at index \(idx). Field names must not be empty.")
    }
    corePath = FirestoreCore.FieldPath(fieldNames)
    super.init()
  }

  init(core: FirestoreCore.FieldPath) {
    corePath = core
    super.init()
  }

  /// Returns a special sentinel `FieldPath` to refer to the ID of a document.
  @objc(documentID)
  public class func documentID() -> FieldPath {
    FieldPath(core: .keyFieldPath)
  }

  /// Returns `self` since `FieldPath` is immutable.
  public func copy(with zone: NSZone? = nil) -> Any {
    self
  }

  /// Returns whether `object` is a `FieldPath` with identical raw UTF-8 segments.
  override public func isEqual(_ object: Any?) -> Bool {
    guard let other = object as? FieldPath else { return false }
    return corePath == other.corePath
  }

  /// Hash value combining the field path segments.
  override public var hash: Int {
    corePath.hashValue
  }

  /// Server-formatted string representation of this `FieldPath`.
  override public var description: String {
    corePath.serverFormatString
  }
}

// MARK: - Public Enums & Metadata

/// Configures the behavior of `getDocument` and `getDocuments` calls (`default`, `server`, or
/// `cache`).
@objc(FIRFirestoreSource)
public enum FirestoreSource: UInt, Sendable, Equatable {
  /// Fetches an up-to-date server snapshot, falling back to cache if offline.
  case `default` = 0
  /// Fetches exclusively from the server, failing if offline.
  case server = 1
  /// Returns immediately from local cache without contacting the server.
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
  /// Returns `NSNull` for pending server timestamps.
  case none = 0
  /// Returns a local client estimate for pending server timestamps.
  case estimate = 1
  /// Returns the previous field value for pending server timestamps, or `NSNull` if absent.
  case previous = 2
}

/// The type of change that occurred to a document in a query snapshot (`added`, `modified`, or
/// `removed`).
@frozen
@objc(FIRDocumentChangeType)
public enum DocumentChangeType: Int, Sendable, Equatable {
  /// Indicates a new document was added to the set of documents matching the query.
  case added = 0
  /// Indicates a document within the query was modified.
  case modified = 1
  /// Indicates a document within the query was removed.
  case removed = 2
}

/// Configures the data source for `AggregateQuery` execution (`server`).
@objc(FIRAggregateSource)
public enum AggregateSource: UInt, Sendable, Equatable {
  /// Performs the aggregation on the server and downloads the result.
  case server = 0
}

/// The execution state of a `LoadBundleTask` (`error`, `inProgress`, or `success`).
@objc(FIRLoadBundleTaskState)
public enum LoadBundleTaskState: Int, Sendable, Equatable {
  /// Bundle loading failed with an error.
  case error = 0
  /// Bundle loading is currently in progress.
  case inProgress = 1
  /// Bundle loading completed successfully.
  case success = 2
}

/// Metadata about a snapshot, describing the state of the snapshot.
// SAFETY: Immutable `hasPendingWrites` and `isFromCache` booleans.
@objc(FIRSnapshotMetadata)
public final class SnapshotMetadata: NSObject, @unchecked Sendable {
  /// `true` if the snapshot contains the result of local writes not yet committed to the backend.
  @objc public let hasPendingWrites: Bool

  /// `true` if the snapshot was created from cached data rather than guaranteed up-to-date server
  /// data.
  @objc public let isFromCache: Bool

  /// Objective-C getter alias for `hasPendingWrites`.
  @available(swift, obsoleted: 1.0)
  @objc(pendingWrites)
  public var _objcPendingWrites: Bool { hasPendingWrites }

  /// Objective-C getter alias for `isFromCache`.
  @available(swift, obsoleted: 1.0)
  @objc(fromCache)
  public var _objcFromCache: Bool { isFromCache }

  private static let cachedSyncedServer = SnapshotMetadata(
    hasPendingWrites: false,
    isFromCache: false
  )
  private static let cachedPendingServer = SnapshotMetadata(
    hasPendingWrites: true,
    isFromCache: false
  )
  private static let cachedSyncedLocal = SnapshotMetadata(
    hasPendingWrites: false,
    isFromCache: true
  )
  private static let cachedPendingLocal = SnapshotMetadata(
    hasPendingWrites: true,
    isFromCache: true
  )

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

  /// Returns whether `object` is a `SnapshotMetadata` with equal `hasPendingWrites` and
  /// `isFromCache`.
  override public func isEqual(_ object: Any?) -> Bool {
    guard let other = object as? SnapshotMetadata else { return false }
    return hasPendingWrites == other.hasPendingWrites && isFromCache == other.isFromCache
  }

  /// Hash value combining `hasPendingWrites` and `isFromCache`.
  override public var hash: Int {
    var hasher = Hasher()
    hasher.combine(hasPendingWrites)
    hasher.combine(isFromCache)
    return hasher.finalize()
  }
}

/// Represents a listener that can be removed by calling `remove()`.
@objc(FIRListenerRegistration)
public protocol ListenerRegistration: NSObjectProtocol {
  /// Removes the listener being tracked by this `ListenerRegistration`.
  @objc func remove()
}

// MARK: - FieldValue Sentinels

/// Sentinel values that can be used when writing document fields with `setData()` or
/// `updateData()`.
// SAFETY: Immutable kind; mutable array-transform inputs are copied at init time.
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

  /// Returns a sentinel for use with `updateData()` or `setData(merge: true)` to mark a field for
  /// deletion.
  @objc(fieldValueForDelete)
  public class func delete() -> FieldValue {
    FieldValue(.delete)
  }

  /// Returns a sentinel for use with `setData()` or `updateData()` to include a server-generated
  /// timestamp.
  @objc(fieldValueForServerTimestamp)
  public class func serverTimestamp() -> FieldValue {
    FieldValue(.serverTimestamp)
  }

  /// Returns a sentinel telling the server to union the given elements into an array field.
  @objc(fieldValueForArrayUnion:)
  public class func arrayUnion(_ elements: [Any]) -> FieldValue {
    let copied = elements.map { UncheckedSendableBox(value: FirestoreValueSnapshot.copy($0)) }
    return FieldValue(.arrayUnion(copied))
  }

  /// Returns a sentinel telling the server to remove all instances of the given elements from an
  /// array field.
  @objc(fieldValueForArrayRemove:)
  public class func arrayRemove(_ elements: [Any]) -> FieldValue {
    let copied = elements.map { UncheckedSendableBox(value: FirestoreValueSnapshot.copy($0)) }
    return FieldValue(.arrayRemove(copied))
  }

  /// Returns a sentinel telling the server to increment the field's numeric value by `d`.
  @objc(fieldValueForDoubleIncrement:)
  public class func increment(_ d: Double) -> FieldValue {
    FieldValue(.doubleIncrement(d))
  }

  /// Returns a sentinel telling the server to increment the field's numeric value by `l`.
  @objc(fieldValueForIntegerIncrement:)
  public class func increment(_ l: Int64) -> FieldValue {
    FieldValue(.integerIncrement(l))
  }

  /// Returns a sentinel telling the server to set the field to the minimum of its current value and
  /// `d`.
  @objc(fieldValueForDoubleMinimum:)
  public class func minimum(_ d: Double) -> FieldValue {
    FieldValue(.doubleMinimum(d))
  }

  /// Returns a sentinel telling the server to set the field to the minimum of its current value and
  /// `l`.
  @objc(fieldValueForIntegerMinimum:)
  public class func minimum(_ l: Int64) -> FieldValue {
    FieldValue(.integerMinimum(l))
  }

  /// Returns a sentinel telling the server to set the field to the maximum of its current value and
  /// `d`.
  @objc(fieldValueForDoubleMaximum:)
  public class func maximum(_ d: Double) -> FieldValue {
    FieldValue(.doubleMaximum(d))
  }

  /// Returns a sentinel telling the server to set the field to the maximum of its current value and
  /// `l`.
  @objc(fieldValueForIntegerMaximum:)
  public class func maximum(_ l: Int64) -> FieldValue {
    FieldValue(.integerMaximum(l))
  }

  /// Creates a new `VectorValue` constructed with a copy of the given array of `Double` values.
  public class func vector(_ array: [Double]) -> VectorValue {
    VectorValue(array)
  }

  /// Creates a new `VectorValue` constructed with a copy of the given array of `Float` values.
  public class func vector(_ array: [Float]) -> VectorValue {
    VectorValue(array.map(Double.init))
  }

  /// Objective-C bridge for `vector(_:)` accepting an array of `NSNumber` values.
  @available(swift, obsoleted: 1.0)
  @objc(vectorWithArray:)
  public class func _objcVector(_ array: [NSNumber]) -> VectorValue {
    VectorValue(array.map(\.doubleValue))
  }

  /// Returns whether `object` is a `FieldValue` representing the same operation and payload.
  override public func isEqual(_ object: Any?) -> Bool {
    guard let other = object as? FieldValue else { return false }
    if self === other { return true }
    switch (kind, other.kind) {
    case (.delete, .delete), (.serverTimestamp, .serverTimestamp):
      return true
    case let (.doubleIncrement(a), .doubleIncrement(b)):
      return FirestoreCompare.doubleBitwiseEqual(a, b)
    case let (.integerIncrement(a), .integerIncrement(b)):
      return a == b
    case let (.doubleMinimum(a), .doubleMinimum(b)):
      return FirestoreCompare.doubleBitwiseEqual(a, b)
    case let (.integerMinimum(a), .integerMinimum(b)):
      return a == b
    case let (.doubleMaximum(a), .doubleMaximum(b)):
      return FirestoreCompare.doubleBitwiseEqual(a, b)
    case let (.integerMaximum(a), .integerMaximum(b)):
      return a == b
    case let (.arrayUnion(a), .arrayUnion(b)), let (.arrayRemove(a), .arrayRemove(b)):
      guard a.count == b.count else { return false }
      for i in 0 ..< a.count
        where !FirestoreValueEquality.valuesEqual(a[i].value, b[i].value) {
        return false
      }
      return true
    default:
      return false
    }
  }

  /// Hash value consistent with `isEqual(_:)`.
  override public var hash: Int {
    var hasher = Hasher()
    switch kind {
    case .delete: hasher.combine(0)
    case .serverTimestamp: hasher.combine(1)
    case let .doubleIncrement(d):
      hasher.combine(2)
      FirestoreCompare.hashDoubleBitwise(d, into: &hasher)
    case let .integerIncrement(i):
      hasher.combine(3)
      hasher.combine(i)
    case let .doubleMinimum(d):
      hasher.combine(6)
      FirestoreCompare.hashDoubleBitwise(d, into: &hasher)
    case let .integerMinimum(i):
      hasher.combine(7)
      hasher.combine(i)
    case let .doubleMaximum(d):
      hasher.combine(8)
      FirestoreCompare.hashDoubleBitwise(d, into: &hasher)
    case let .integerMaximum(i):
      hasher.combine(9)
      hasher.combine(i)
    case let .arrayUnion(elems):
      hasher.combine(4)
      hasher.combine(elems.count)
      for elem in elems {
        FirestoreValueEquality.hashValue(elem.value, into: &hasher)
      }
    case let .arrayRemove(elems):
      hasher.combine(5)
      hasher.combine(elems.count)
      for elem in elems {
        FirestoreValueEquality.hashValue(elem.value, into: &hasher)
      }
    }
    return hasher.finalize()
  }
}

/// Typed sendable wrapper used to pass non-`Sendable` values across concurrency boundaries where
/// safety is enforced by Firestore's execution invariants.
// SAFETY: Callers fall into three categories: (1) callback closures invoked only on
// `FirestoreSettings.dispatchQueue` or the dedicated transaction worker queue, (2) snapshotted user
// values copied via `FirestoreValueSnapshot.copy(_:)` for `FieldValue` and `Filter`, and (3)
// thread-safe `any ListenerRegistration` handles or single-owner `InputStream`/`Error` values
// transferred across async handoffs.
struct UncheckedSendableBox<Value>: @unchecked Sendable {
  let value: Value
}

/// Defensively snapshots mutable Foundation collections (`NSMutableDictionary`, `NSMutableArray`,
/// `NSMutableData`, `NSMutableString`) so `FieldValue` and `Filter` instances cannot observe
/// concurrent caller mutations after construction.
enum FirestoreValueSnapshot {
  private static let maxCopyDepth = 100

  static func copy(_ value: Any, depth: Int = 0) -> Any {
    guard depth < maxCopyDepth else { return value }
    if let mutData = value as? NSMutableData {
      return Data(mutData as Data)
    }
    if let data = value as? Data {
      return Data(data)
    }
    if let mutStr = value as? NSMutableString {
      return String(mutStr)
    }
    if let nsArray = value as? NSArray {
      var copied: [Any] = []
      copied.reserveCapacity(nsArray.count)
      for elem in nsArray {
        copied.append(copy(elem, depth: depth + 1))
      }
      return copied
    }
    if let nsDict = value as? NSDictionary {
      var hasNonCopyingKey = false
      for (k, _) in nsDict where !(k is NSCopying) && !(k is NSMutableString) {
        hasNonCopyingKey = true
        break
      }
      if !hasNonCopyingKey {
        let copied = NSMutableDictionary(capacity: nsDict.count)
        for (k, v) in nsDict {
          let copiedKey: Any =
            if let mutKey = k as? NSMutableString {
              String(mutKey)
            } else {
              k
            }
          if let copyingKey = copiedKey as? NSCopying {
            copied.setObject(copy(v, depth: depth + 1), forKey: copyingKey)
          }
        }
        return copied.copy()
      }
      var copied: [AnyHashable: Any] = [:]
      copied.reserveCapacity(nsDict.count)
      for (k, v) in nsDict {
        let copiedKey: AnyHashable =
          if let mutKey = k as? NSMutableString {
            AnyHashable(String(mutKey))
          } else if let hashableKey = k as? AnyHashable {
            hashableKey
          } else {
            AnyHashable(ObjectIdentifier(k as AnyObject))
          }
        copied[copiedKey] = copy(v, depth: depth + 1)
      }
      return copied
    }
    return value
  }
}
