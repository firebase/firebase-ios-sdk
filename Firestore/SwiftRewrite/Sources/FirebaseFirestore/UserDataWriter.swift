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

extension UserDataConverter {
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
