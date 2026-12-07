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

@_exported import FirebaseFirestore
@_spi(FirebaseFirestoreTestingSupport) import FirebaseFirestore
import Foundation

/// A fake object to replace a real `Query` in unit tests under `FIREBASE_SWIFT_FIRESTORE=1`.
// SAFETY: Used in test doubles; callers configure handlers before invoking `getDocuments`.
@objc(FIRQueryFake)
open class QueryFake: Query, @unchecked Sendable {
  /// The block called each time `getDocuments(completion:)` or `getDocuments(source:completion:)`
  /// is invoked.
  @objc public var getDocumentsHandler: ((@escaping (QuerySnapshot?, Error?) -> Void) -> Void)?

  /// Initializes a fully-initialized fake `Query` instance.
  @objc public init() {
    super.init(_testingStub: ())
  }

  /// Invokes `getDocumentsHandler` with `completion` when configured.
  @objc(getDocumentsWithSource:completion:)
  override open func getDocuments(source _: FirestoreSource = .default,
                                  completion: @escaping (QuerySnapshot?, Error?) -> Void) {
    getDocumentsHandler?(completion)
  }
}
