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

@testable import FirestoreCore
@testable import FirestoreTransport
import Foundation
import XCTest

private actor CountingAuthProvider: AuthTokenProvider {
  private(set) var tokenCalls = 0
  private(set) var invalidateCalls = 0

  func token(forceRefresh: Bool) async throws -> String? {
    tokenCalls += 1
    return "auth-token-\(tokenCalls)"
  }

  func invalidateToken() async {
    invalidateCalls += 1
  }
}

private actor CountingAppCheckProvider: AppCheckTokenProvider {
  private(set) var tokenCalls = 0
  private(set) var invalidateCalls = 0

  func token(forceRefresh: Bool) async -> String? {
    tokenCalls += 1
    return "appcheck-token-\(tokenCalls)"
  }

  func invalidateToken() async {
    invalidateCalls += 1
  }
}

private actor StubServerStream: TransportServerStream {
  nonisolated let incoming: AsyncStream<TransportEvent>
  private(set) var cancelled = false

  init(events: [TransportEvent]) {
    incoming = AsyncStream { cont in
      for ev in events {
        cont.yield(ev)
      }
      cont.finish()
    }
  }

  func cancel() async {
    cancelled = true
  }
}

private actor DatastoreStubTransport: FirestoreTransport {
  var unaryOutcomes: [Result<Data, any Error>] = []
  var serverStreamEvents: [[TransportEvent]] = []
  private(set) var capturedUnaryPaths: [String] = []
  private(set) var capturedMetadata: [GRPCMetadata] = []

  func setUnaryOutcomes(_ outcomes: [Result<Data, any Error>]) {
    unaryOutcomes = outcomes
  }

  func setServerStreamEvents(_ events: [[TransportEvent]]) {
    serverStreamEvents = events
  }

  func openBidiStream(path: String,
                      metadata: GRPCMetadata) async throws -> any TransportBidiStream {
    throw TransportError.unimplemented("openBidiStream unused")
  }

  func openServerStream(path: String,
                        request: Data,
                        metadata: GRPCMetadata) async throws -> any TransportServerStream {
    capturedMetadata.append(metadata)
    let events = serverStreamEvents.isEmpty ? [] : serverStreamEvents.removeFirst()
    return StubServerStream(events: events)
  }

  func unaryCall(path: String,
                 request: Data,
                 metadata: GRPCMetadata) async throws -> (
    response: Data,
    headers: GRPCMetadata,
    trailers: GRPCMetadata
  ) {
    capturedUnaryPaths.append(path)
    capturedMetadata.append(metadata)
    guard !unaryOutcomes.isEmpty else {
      return (Data(), GRPCMetadata(), GRPCMetadata())
    }
    let next = unaryOutcomes.removeFirst()
    switch next {
    case let .success(data):
      return (data, GRPCMetadata(), GRPCMetadata())
    case let .failure(err):
      throw err
    }
  }

  func shutdown() async {}
}

private final class StreamLockedBox<Value>: @unchecked Sendable {
  private let lock = NSLock()
  private var storage: Value

  init(_ value: Value) {
    storage = value
  }

  var value: Value {
    lock.lock()
    defer { lock.unlock() }
    return storage
  }

  func withLock<R>(_ body: (inout Value) -> R) -> R {
    lock.lock()
    defer { lock.unlock() }
    return body(&storage)
  }
}

final class DatastoreAndStreamTests: XCTestCase {
  private let databaseID = DatabaseID(projectID: "unit-datastore", databaseID: "(default)")

  func testDatastoreCommitInvalidatesTokensOnUnauthenticated() async throws {
    let auth = CountingAuthProvider()
    let appCheck = CountingAppCheckProvider()
    let transport = DatastoreStubTransport()
    await transport.setUnaryOutcomes([
      .failure(GRPCStatus(code: .unauthenticated, message: "expired")),
    ])

    let serializer = FirestoreSerializer(databaseID: databaseID)
    let datastore = Datastore(
      databaseID: databaseID,
      serializer: serializer,
      transport: transport,
      authProvider: auth,
      appCheckProvider: appCheck
    )

    let md = try await datastore.fetchRawMetadata()
    XCTAssertEqual(md.firstValue(for: "authorization"), "Bearer auth-token-1")
    XCTAssertEqual(md.firstValue(for: "x-firebase-appcheck"), "appcheck-token-1")

    let mutation = Mutation.set(
      key: DocumentKey(canonical: "items/a"),
      data: ObjectValue(stringKeyed: ["x": .integer(1)]),
      precondition: .none,
      transforms: []
    )
    do {
      try await datastore.commit([mutation], metadata: md)
      XCTFail("Expected .unauthenticated error")
    } catch let status as GRPCStatus {
      XCTAssertEqual(status.code, .unauthenticated)
    }

    let authInvalidations = await auth.invalidateCalls
    let appCheckInvalidations = await appCheck.invalidateCalls
    XCTAssertEqual(authInvalidations, 1)
    XCTAssertEqual(appCheckInvalidations, 1)
  }

  func testTransactionRunnerRetriesTransientAbortAndStopsOnPermanentError() async throws {
    let transport = DatastoreStubTransport()
    let serializer = FirestoreSerializer(databaseID: databaseID)
    let datastore = Datastore(
      databaseID: databaseID,
      serializer: serializer,
      transport: transport
    )
    let clock = AuditManualClock()
    let runner = TransactionRunner(
      datastore: datastore,
      clock: clock,
      random: AuditFixedRandomSource(values: [0.5])
    )

    // 1. Transient `.aborted` on commit retries and succeeds on attempt 2.
    await transport.setUnaryOutcomes([
      .failure(GRPCStatus(code: .aborted, message: "contention")),
      .success(Data()),
    ])
    let attempts = StreamLockedBox<Int>(0)
    let result: String = try await runner.run(
      maxAttempts: 3,
      skipRetryDelays: true,
      isTerminated: { false },
      fetchMetadata: { GRPCMetadata() },
      sleepForRetry: { _ in }
    ) { tx in
      attempts.withLock { $0 += 1 }
      try await tx.set(
        DocumentKey(canonical: "items/tx1"),
        data: ObjectValue(stringKeyed: ["n": .integer(1)])
      )
      return "ok"
    }
    XCTAssertEqual(result, "ok")
    XCTAssertEqual(attempts.value, 2)

    // 2. Permanent `.permissionDenied` aborts immediately without retrying.
    await transport.setUnaryOutcomes([
      .failure(GRPCStatus(code: .permissionDenied, message: "denied")),
    ])
    let permAttempts = StreamLockedBox<Int>(0)
    do {
      let _: String = try await runner.run(
        maxAttempts: 3,
        skipRetryDelays: true,
        isTerminated: { false },
        fetchMetadata: { GRPCMetadata() },
        sleepForRetry: { _ in }
      ) { tx in
        permAttempts.withLock { $0 += 1 }
        try await tx.set(
          DocumentKey(canonical: "items/tx2"),
          data: ObjectValue(stringKeyed: ["n": .integer(2)])
        )
        return "nope"
      }
      XCTFail("Expected .permissionDenied failure")
    } catch let status as GRPCStatus {
      XCTAssertEqual(status.code, .permissionDenied)
    }
    XCTAssertEqual(permAttempts.value, 1)
  }

  func testPersistentStreamHealthAndIdleTimerGenerationGuards() async throws {
    let clock = AuditManualClock()
    let stream = WatchStream()
    let gen1 = stream.advanceGeneration()
    let healthyFired = StreamLockedBox<UInt64?>(nil)

    stream.scheduleHealthTimer(generation: gen1, clock: clock) { firedGen in
      healthyFired.withLock { $0 = firedGen }
    }
    // Let the health timer task register its sleep waiter on the manual clock.
    try await Task.sleep(nanoseconds: 20_000_000)
    clock.advance(bySeconds: 11.0)
    try await Task.sleep(nanoseconds: 20_000_000)
    XCTAssertEqual(healthyFired.value, gen1)
    // `markHealthyIfMatching` rejects stale generations or nil streams.
    XCTAssertFalse(stream.markHealthyIfMatching(generation: gen1))

    // Cancelling idle timer increments its generation so stale completions are ignored.
    let idleFired = StreamLockedBox<Int>(0)
    stream.scheduleIdleTimerIfNeeded(clock: clock) { _ in
      idleFired.withLock { $0 += 1 }
    }
    let genBeforeCancel = stream.idleTimerGeneration
    stream.cancelIdleTimer()
    XCTAssertFalse(stream.consumeIdleTimer(generation: genBeforeCancel))
    clock.advance(bySeconds: 65.0)
    try await Task.sleep(nanoseconds: 20_000_000)
    XCTAssertEqual(idleFired.value, 0)
  }
}
