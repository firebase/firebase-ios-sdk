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
//   C++:     Firestore/core/src/core/target_id_generator.{h,cc}
//   Android: firebase-firestore/.../core/TargetIdGenerator.java
//   Web:     packages/firestore/src/core/target_id_generator.ts

import Foundation

/// Generates monotonically increasing target IDs partitioned by generator parity:
/// even IDs (`2, 4, 6, ...`) for `TargetCache` and odd IDs (`1, 3, 5, ...`) for `SyncEngine`
/// limbo document resolutions.
struct TargetIdGenerator: Sendable, Equatable {
  private var nextID: Int32

  static func targetCacheGenerator(after previousHighest: Int32 = 0) -> TargetIdGenerator {
    let start = (previousHighest & 1) == 0 ? previousHighest + 2 : previousHighest + 1
    return TargetIdGenerator(nextID: max(2, start))
  }

  static func syncEngineGenerator() -> TargetIdGenerator {
    TargetIdGenerator(nextID: 1)
  }

  private init(nextID: Int32) {
    self.nextID = nextID
  }

  mutating func nextTargetID() -> Int32 {
    let id = nextID
    nextID += 2
    return id
  }
}
