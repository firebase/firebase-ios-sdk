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
//   C++:     Firestore/core/src/core/transaction_runner.{h,cc}
//   Android: firebase-firestore/.../core/TransactionRunner.java
//   Web:     packages/firestore/src/core/transaction_runner.ts

import FirestoreTransport
import Foundation

/// Runs a Firestore transaction update callback with exponential backoff and retry classification,
/// mirroring `core/transaction_runner.cc` and Android `TransactionRunner.java`.
final class TransactionRunner: Sendable {
  let datastore: Datastore
  let clock: any FirestoreClock
  let random: any FirestoreRandomSource

  init(datastore: Datastore,
       clock: any FirestoreClock,
       random: any FirestoreRandomSource) {
    self.datastore = datastore
    self.clock = clock
    self.random = random
  }

  static func isRetryableStatus(_ code: GRPCStatusCode) -> Bool {
    // Mirrors `transaction_runner.cc:34-43` (`IsRetryableTransactionError`).
    code == .aborted
      || code == .alreadyExists
      || code == .failedPrecondition
      || !DatastoreErrorClassifier.isPermanentError(code)
  }

  static func isRetryableTransportError(_ error: TransportError) -> Bool {
    switch error {
    case .connectionClosed, .tlsFailed:
      return true
    case .unimplemented, .protocolViolation, .headerListTooLarge, .messageTooLarge,
         .alpnNegotiationFailed:
      return false
    }
  }

  func run<T: Sendable>(maxAttempts: Int = 5,
                        skipRetryDelays: Bool,
                        isTerminated: @escaping @Sendable () async -> Bool,
                        fetchMetadata: @escaping @Sendable () async throws -> GRPCMetadata,
                        sleepForRetry: @escaping @Sendable (UInt64) async throws -> Void,
                        _ update: @escaping @Sendable (TransactionContext) async throws -> T)
    async throws -> T {
    if await isTerminated() {
      throw EngineError.failedPrecondition("The client has already been terminated.")
    }
    var backoff = ExponentialBackoff(now: clock.now())
    var lastError: (any Error)?
    let totalAttempts = max(1, maxAttempts)

    for attempt in 0 ..< totalAttempts {
      try Task.checkCancellation()
      if await isTerminated() {
        throw EngineError.failedPrecondition("The client has already been terminated.")
      }

      let delaySeconds = backoff.nextDelay(random: random, now: clock.now())
      if delaySeconds > 0, !skipRetryDelays {
        try await sleepForRetry(UInt64(delaySeconds * 1_000_000_000))
      }
      try Task.checkCancellation()
      if await isTerminated() {
        throw EngineError.failedPrecondition("The client has already been terminated.")
      }
      backoff.markAttempt(now: clock.now())

      let md: GRPCMetadata
      do {
        md = try await fetchMetadata()
      } catch let status as GRPCStatus {
        await datastore.handleCallStatus(status)
        if status.code == .resourceExhausted { backoff.resetToMax() }
        if Task.isCancelled { throw CancellationError() }
        lastError = status
        let terminated = await isTerminated()
        if terminated || !Self.isRetryableStatus(status.code) || attempt + 1 >= totalAttempts {
          throw status
        }
        continue
      }

      let tx = TransactionContext(localLookup: { [datastore] keys in
        try await datastore.lookup(keys, metadata: md)
      })

      do {
        let value = try await update(tx)
        try Task.checkCancellation()
        if await isTerminated() {
          throw EngineError.failedPrecondition("The client has already been terminated.")
        }
        let commitMuts = try await tx.buildCommitMutations()
        if commitMuts.isEmpty { return value }
        try await datastore.commit(commitMuts, metadata: md)
        return value
      } catch let status as GRPCStatus {
        await datastore.handleCallStatus(status)
        if status.code == .resourceExhausted {
          backoff.resetToMax()
        }
        if Task.isCancelled {
          throw CancellationError()
        }
        lastError = status
        let permFailed = await tx.isPermanentlyFailed
        let terminated = await isTerminated()
        let retriable = !permFailed && Self.isRetryableStatus(status.code)
        if terminated || !retriable || attempt + 1 >= totalAttempts { throw status }
      } catch let transportErr as TransportError {
        if Task.isCancelled {
          throw CancellationError()
        }
        lastError = transportErr
        let permFailed = await tx.isPermanentlyFailed
        let terminated = await isTerminated()
        let retriable = !permFailed && Self.isRetryableTransportError(transportErr)
        if terminated || !retriable || attempt + 1 >= totalAttempts { throw transportErr }
      } catch is CancellationError {
        throw CancellationError()
      } catch {
        if Task.isCancelled { throw error }
        if await isTerminated() { throw error }
        let permFailed = await tx.isPermanentlyFailed
        let nsErr = error as NSError
        if !permFailed,
           nsErr.domain == "FIRFirestoreErrorDomain",
           let code = GRPCStatusCode(rawValue: Int32(nsErr.code)),
           Self.isRetryableStatus(code) {
          if code == .unauthenticated {
            await datastore.handleCallStatus(GRPCStatus(
              code: .unauthenticated,
              message: nsErr.localizedDescription
            ))
          } else if code == .resourceExhausted {
            backoff.resetToMax()
          }
          lastError = error
          if attempt + 1 >= totalAttempts { throw error }
        } else {
          throw error
        }
      }
    }
    throw lastError ?? EngineError.aborted("Transaction failed after \(maxAttempts) attempts")
  }
}
