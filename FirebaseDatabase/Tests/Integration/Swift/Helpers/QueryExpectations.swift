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

import FirebaseDatabase
import Foundation
import XCTest

/// Observes the value of several queries and checks each one against an expected dictionary. The
/// equivalent of the Objective-C tests' `FTestExpectations`. An empty expected dictionary means
/// no data.
final class QueryExpectations {
  private struct Expectation {
    let query: DatabaseQuery
    let expected: [String: Any]
    var snapshot: DataSnapshot?
  }

  private var expectations: [Expectation] = []

  /// Starts observing `query` and expects its value to be `expected`.
  func add(_ query: DatabaseQuery, expecting expected: [String: Any]) {
    let index = expectations.count
    expectations.append(Expectation(query: query, expected: expected))
    query.observe(.value) { [weak self] snapshot in
      self?.expectations[index].snapshot = snapshot
    }
  }

  /// Whether every query has a snapshot matching its expected value.
  var isReady: Bool {
    return expectations.allSatisfy { expectation in
      guard let snapshot = expectation.snapshot else {
        return false
      }
      return QueryExpectations.matches(snapshot.value, expectation.expected)
    }
  }

  /// Asserts that every query's latest snapshot matches its expected value.
  func validate(file: StaticString = #filePath, line: UInt = #line) {
    for expectation in expectations {
      let value = expectation.snapshot?.value
      XCTAssertTrue(QueryExpectations.matches(value, expectation.expected),
                    "Expectation mismatch: \(String(describing: value)) should be " +
                      "\(expectation.expected)", file: file, line: line)
    }
  }

  private static func matches(_ value: Any?, _ expected: [String: Any]) -> Bool {
    if expected.isEmpty {
      return value == nil || value is NSNull
    }
    return isEqualValue(value, expected)
  }
}
