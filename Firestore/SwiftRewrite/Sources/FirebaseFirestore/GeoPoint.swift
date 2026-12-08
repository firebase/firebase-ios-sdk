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
