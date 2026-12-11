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
      switch value.mapType {
      case .minKey:
        return MinKey.shared
      case .maxKey:
        return MaxKey.shared
      case .int32:
        return Int32Value(value.int32Value ?? 0)
      case .decimal128:
        return Decimal128Value(value.decimal128String ?? "")
      case .bsonObjectId:
        return BSONObjectId(value.bsonObjectIdValue ?? "")
      case .bsonTimestamp:
        let ts = value.bsonTimestampValue ?? (0, 0)
        return BSONTimestamp(seconds: ts.seconds, increment: ts.increment)
      case .regex:
        let rx = value.regexValue ?? ("", "")
        return RegexValue(pattern: rx.pattern, options: rx.options)
      case .bsonBinary:
        let bin = value.bsonBinaryValue ?? (0, Data())
        return Blob(bsonBinary: bin.payload, subtype: bin.subtype)
      case .vector:
        if case let .array(elems) = map[RawUTF8Key("value")] {
          let doubles = elems.compactMap { elem -> Double? in
            switch elem {
            case let .double(d): return d
            case let .integer(i): return Double(i)
            default: return nil
            }
          }
          return VectorValue(doubles)
        }
        return VectorValue([])
      case .serverTimestamp:
        if case let .timestamp(localTime) = map[RawUTF8Key("__local_write_time__")] {
          return toSwiftValue(
            .serverTimestamp(
              localWriteTime: localTime,
              previousValue: map[RawUTF8Key("__previous_value__")]
            ),
            firestore: firestore,
            serverTimestampBehavior: serverTimestampBehavior,
            depth: depth + 1
          )
        }
        return NSNull()
      case .normal, .internalMax:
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
}
