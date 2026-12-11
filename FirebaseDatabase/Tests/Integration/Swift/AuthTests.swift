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

import DatabaseIntegrationSupport
import FirebaseDatabase
import Foundation
import XCTest

/// Tests of how the database connects with Auth credentials. Ported from `FIRAuthTests.m`.
final class AuthTests: DatabaseTestCase {
  func testListensAndAuthRaceCondition() {
    Database.setLoggingEnabled(true)
    addTeardownBlock {
      Database.setLoggingEnabled(false)
    }
    let database = makeDatabase { database in
      DatabaseTestSupport.useFakeAuthAndAppCheck(for: database)
    }
    let ref = database.reference().childByAutoId()

    var done = false
    ref.root.child(".info/connected").observe(.value) { snapshot in
      if (snapshot.value as? Bool) == true {
        // Start a listen before auth credentials are restored.
        ref.observe(.value) { _ in }

        // Subsequent writes should complete successfully.
        ref.setValue(42) { error, _ in
          XCTAssertNil(error)
          done = true
        }
      }
    }

    waitUntil { done }
  }
}
