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

#if canImport(FirebaseCore)
  internal import FirestoreCore
  @_exported import class FirebaseCore.Timestamp
#else
  @_exported public import struct FirestoreCore.Timestamp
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
