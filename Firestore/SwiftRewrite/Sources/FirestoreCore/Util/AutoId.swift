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

// Cross-SDK provenance:
//   C++:     Firestore/core/src/util/autoid.{h,cc}
//   Android: firebase-firestore/.../util/Util.java (`autoId`)
//   Web:     packages/firestore/src/util/misc.ts (`AutoId`)

import Foundation

/// Generates 20-character alphanumeric Firestore document auto-IDs.
public enum AutoId {
  private static let alphabet = Array(
    "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789"
  )
  private static let length = 20

  public static func newId() -> String {
    var result = ""
    result.reserveCapacity(length)
    for _ in 0 ..< length {
      let index = Int.random(in: 0 ..< alphabet.count)
      result.append(alphabet[index])
    }
    return result
  }

  public static func newId(using random: any FirestoreRandomSource) -> String {
    var result = ""
    result.reserveCapacity(length)
    for _ in 0 ..< length {
      let unit = min(0.999_999_999_999, max(0.0, random.nextDouble()))
      let index = Int(unit * Double(alphabet.count))
      result.append(alphabet[min(index, alphabet.count - 1)])
    }
    return result
  }
}
