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

/// Represents a listener that can be removed by calling `remove()`.
@objc(FIRListenerRegistration)
public protocol ListenerRegistration: NSObjectProtocol {
  /// Removes the listener being tracked by this `ListenerRegistration`.
  @objc func remove()
}

// MARK: - FieldValue Sentinels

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
