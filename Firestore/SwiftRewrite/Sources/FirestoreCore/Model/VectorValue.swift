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

public struct VectorValue: Sendable, Equatable, Hashable {
  public let values: [Double]

  public init(_ values: [Double]) {
    self.values = values
  }

  public static func == (lhs: VectorValue, rhs: VectorValue) -> Bool {
    guard lhs.values.count == rhs.values.count else { return false }
    for i in 0 ..< lhs.values.count {
      if !FirestoreCompare.doubleBitwiseEqual(lhs.values[i], rhs.values[i]) {
        return false
      }
    }
    return true
  }

  public func hash(into hasher: inout Hasher) {
    hasher.combine(values.count)
    for v in values {
      FirestoreCompare.hashDoubleBitwise(v, into: &hasher)
    }
  }
}
