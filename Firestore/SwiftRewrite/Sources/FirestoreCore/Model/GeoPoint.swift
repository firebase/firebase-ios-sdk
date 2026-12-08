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

import Foundation

public struct GeoPoint: Sendable, Equatable, Hashable, Comparable {
  public let latitude: Double
  public let longitude: Double

  public init(latitude: Double, longitude: Double) {
    self.latitude = latitude
    self.longitude = longitude
  }

  public static func == (lhs: GeoPoint, rhs: GeoPoint) -> Bool {
    let lLat = lhs.latitude == 0.0 ? 0.0 : lhs.latitude
    let rLat = rhs.latitude == 0.0 ? 0.0 : rhs.latitude
    let lLng = lhs.longitude == 0.0 ? 0.0 : lhs.longitude
    let rLng = rhs.longitude == 0.0 ? 0.0 : rhs.longitude
    return FirestoreCompare.doubleBitwiseEqual(lLat, rLat)
      && FirestoreCompare.doubleBitwiseEqual(lLng, rLng)
  }

  public func hash(into hasher: inout Hasher) {
    let normLat = latitude == 0.0 ? 0.0 : latitude
    let normLng = longitude == 0.0 ? 0.0 : longitude
    FirestoreCompare.hashDoubleBitwise(normLat, into: &hasher)
    FirestoreCompare.hashDoubleBitwise(normLng, into: &hasher)
  }

  public static func < (lhs: GeoPoint, rhs: GeoPoint) -> Bool {
    let lat = FirestoreCompare.double(lhs.latitude, rhs.latitude)
    if lat != .same { return lat == .ascending }
    return FirestoreCompare.double(lhs.longitude, rhs.longitude) == .ascending
  }
}
