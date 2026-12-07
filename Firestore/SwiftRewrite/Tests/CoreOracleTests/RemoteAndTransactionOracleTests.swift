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

import FirestoreCore
import FirestoreTestSupport
import FirestoreTransport
import Foundation
import XCTest

/// Deterministic oracle for `DatastoreErrorClassifier` (full 17-code gRPC status matrix),
/// `TransactionRunner` retry/precondition semantics, and Auth/AppCheck async race conditions.
final class RemoteAndTransactionOracleTests: XCTestCase {
  private actor BarrierAuthProvider: AuthTokenProvider {
    private var currentToken: String? = "token-v1"
    private(set) var invalidationCount = 0
    private var waitingContinuation: CheckedContinuation<String?, any Error>?
    private var blockNextCall = false

    func armBarrier() { blockNextCall = true }

    func releaseBarrier(token: String?) {
      currentToken = token
      waitingContinuation?.resume(returning: token)
      waitingContinuation = nil
    }

    func token(forceRefresh: Bool) async throws -> String? {
      if blockNextCall {
        blockNextCall = false
        return try await withCheckedThrowingContinuation { cont in
          waitingContinuation = cont
        }
      }
      return currentToken
    }

    func invalidateToken() async {
      invalidationCount += 1
    }
  }

  func testDatastore17CodeErrorClassificationMatrixMatchesShippingCpp() {
    let permanent: Set<GRPCStatusCode> = [
      .invalidArgument, .notFound, .alreadyExists, .permissionDenied,
      .failedPrecondition, .aborted, .outOfRange, .unimplemented, .dataLoss,
    ]
    let nonPermanent: Set<GRPCStatusCode> = [
      .ok, .cancelled, .unknown, .deadlineExceeded,
      .resourceExhausted, .internal, .unavailable, .unauthenticated,
    ]
    XCTAssertEqual(permanent.count + nonPermanent.count, 17)

    for code in permanent {
      XCTAssertTrue(DatastoreErrorClassifier.isPermanentError(code), "\(code) must be permanent")
      if code == .aborted {
        XCTAssertFalse(
          DatastoreErrorClassifier.isPermanentWriteError(code),
          "ABORTED must NOT be permanent on WriteStream (never drop offline writes!)"
        )
      } else {
        XCTAssertTrue(
          DatastoreErrorClassifier.isPermanentWriteError(code),
          "\(code) must be permanent write error"
        )
      }
    }
    for code in nonPermanent {
      XCTAssertFalse(
        DatastoreErrorClassifier.isPermanentError(code),
        "\(code) must be non-permanent"
      )
      XCTAssertFalse(
        DatastoreErrorClassifier.isPermanentWriteError(code),
        "\(code) must be non-permanent write error"
      )
    }
  }

  func testTransactionRunnerRetriesOnAbortedAndRejectsReadAfterWrite() async throws {
    let dbID = DatabaseID(projectID: "test-project", databaseID: "(default)")
    let serializer = FirestoreSerializer(databaseID: dbID)
    let commitAttempts = TestLockBox<Int>(0)

    let transport = MockFirestoreTransport(
      unaryHandler: { path, _, _ in
        if path.hasSuffix("/Commit") {
          let attempt = commitAttempts.withLock { c -> Int in
            c += 1
            return c
          }
          if attempt == 1 {
            throw GRPCStatus(code: .aborted, message: "Contended transaction")
          }
          return (Data(), GRPCMetadata(), GRPCMetadata())
        }
        throw GRPCStatus(code: .unimplemented, message: "Unexpected unary \(path)")
      },
      serverStreamHandler: { path, _, _ in
        if path.hasSuffix("/BatchGetDocuments") {
          var w = ProtobufWriter()
          w.writeString(
            fieldNumber: 2,
            value: serializer.encodeKey(DocumentKey(canonical: "bank/acct1"))
          )
          w.writeMessage(fieldNumber: 4) { tw in
            serializer.writeTimestamp(Timestamp(seconds: 1_700_000_000, nanoseconds: 0), to: &tw)
          }
          return [.message(w.data), .closed(GRPCStatus(code: .ok))]
        }
        return [.closed(GRPCStatus(code: .unimplemented, message: "Unexpected stream \(path)"))]
      }
    )

    let engine = try FirestoreEngine(
      databaseID: dbID,
      persistenceMode: .memory(eagerGC: true),
      transport: transport
    )
    defer { Task { await engine.terminate() } }

    let result = try await engine.runTransaction(maxAttempts: 5) { tx in
      let docs = try await tx.lookup([DocumentKey(canonical: "bank/acct1")])
      let current: Int64
      if let found = docs.first,
         case let .integer(n) = found.data.value(for: FieldPath(["balance"])) {
        current = n
      } else {
        current = 0
      }
      try await tx.set(
        DocumentKey(canonical: "bank/acct1"),
        data: ObjectValue(stringKeyed: ["balance": .integer(current + 100)])
      )
      // Verify read-after-write is rejected cleanly.
      do {
        _ = try await tx.lookup([DocumentKey(canonical: "bank/acct2")])
        XCTFail("Expected read-after-write error")
      } catch {
        // Expected
      }
      return current + 100
    }
    XCTAssertEqual(result, 100)
    XCTAssertEqual(commitAttempts.withLock { $0 }, 2, "Transaction must retry once after ABORTED")
  }

  func testAuthTokenFetchRacingWithChangeUserAndTerminateNeverLeaksStaleCredentials() async throws {
    let auth = BarrierAuthProvider()
    await auth.armBarrier()

    let transport = MockFirestoreTransport()
    let engine = try FirestoreEngine(
      databaseID: DatabaseID(projectID: "test-project", databaseID: "(default)"),
      persistenceMode: .memory(eagerGC: true),
      initialUser: User(uid: "alice"),
      transport: transport,
      authProvider: auth
    )

    let listenTask = Task {
      try await engine.listen(to: Query(path: ResourcePath(["secrets"])))
    }
    try await Task.sleep(nanoseconds: 20_000_000)

    try await engine.handleUserChange(User(uid: "bob"))
    await auth.releaseBarrier(token: "stale-alice-token")
    await engine.terminate()

    _ = try? await listenTask.value
    let streams = await transport.openedBidiStreams
    for s in streams {
      XCTAssertNotEqual(
        s.metadata.firstValue(for: "authorization"),
        "Bearer stale-alice-token",
        "Stale Alice token leaked after handleUserChange(bob)!"
      )
    }
  }
}
