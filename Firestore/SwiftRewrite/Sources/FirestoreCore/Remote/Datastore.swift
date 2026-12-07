// Cross-SDK provenance:
//   C++:     Firestore/core/src/remote/datastore.{h,cc}, core/transaction_runner.{h,cc}
//   Android: firebase-firestore/.../remote/Datastore.java, core/TransactionRunner.java
//   Web:     packages/firestore/src/remote/datastore.ts
// Swift divergence: unary and server-streaming RPC helpers (`Commit`, `BatchGetDocuments`,
// `RunAggregationQuery`, `ExecutePipeline`) live directly on `FirestoreClient` alongside
// `DatastoreErrorClassifier`.

import FirestoreTransport
import Foundation

extension FirestoreClient {
  private func handleDatastoreCallStatus(_ status: GRPCStatus) async {
    if status.code == .unauthenticated {
      await authProvider?.invalidateToken()
      await appCheckProvider?.invalidateToken()
    }
  }

  /// Fetches metadata for a one-shot RPC, retrying with refreshed tokens if a user switch occurs
  /// mid-fetch and aborting immediately if the client terminates.
  private func fetchMetadataForRPC() async throws -> GRPCMetadata {
    for _ in 0 ..< 3 {
      guard !isTerminated else {
        throw EngineError.failedPrecondition("The client has already been terminated.")
      }
      let gen = userGeneration
      if let md = try await fetchCurrentMetadata(expectedGeneration: gen) {
        guard !isTerminated else {
          throw EngineError.failedPrecondition("The client has already been terminated.")
        }
        return md
      }
      guard !isTerminated else {
        throw EngineError.failedPrecondition("The client has already been terminated.")
      }
    }
    throw GRPCStatus(code: .cancelled, message: "Credentials changed before RPC started.")
  }

  public func runAggregationQuery(_ query: Query,
                                  aggregates: [AggregateField]) async throws
    -> AggregateQuerySnapshot {
    guard !isTerminated else { throw EngineError.failedPrecondition("Engine terminated") }
    guard networkEnabled else {
      throw GRPCStatus(
        code: .unavailable,
        message: "Failed to get aggregate result because the client is offline."
      )
    }
    let md = try await fetchMetadataForRPC()
    let reqBytes = try serializer.encodeRunAggregationQueryRequestBytes(
      query: query,
      aggregates: aggregates
    )
    let stream: any TransportServerStream
    do {
      stream = try await transport.openServerStream(
        path: Self.runAggregationQueryRPCPath,
        request: reqBytes,
        metadata: md
      )
    } catch let status as GRPCStatus {
      await handleDatastoreCallStatus(status)
      throw status
    }

    var merged: [String: FirestoreValue] = [:]
    var finalStatus: GRPCStatus? = nil
    for await ev in stream.incoming {
      switch ev {
      case .initialHeaders:
        break
      case let .message(bytes):
        do {
          let fields = try serializer.decodeRunAggregationQueryResponseBytes(bytes)
          for (k, v) in fields {
            merged[k] = v
          }
        } catch {
          await stream.cancel()
          throw error
        }
      case let .closed(status):
        finalStatus = status
        if !status.isOK {
          await handleDatastoreCallStatus(status)
          throw status
        }
      }
    }
    guard let status = finalStatus else {
      throw GRPCStatus(
        code: .unavailable,
        message: "Aggregation stream ended without closing status."
      )
    }
    if !status.isOK {
      await handleDatastoreCallStatus(status)
      throw status
    }
    return AggregateQuerySnapshot(query: query, results: merged)
  }

  func runRawServerStreamPipeline(path: String,
                                  requestBytes: Data) async throws -> PipelineExecutionResult {
    guard !isTerminated else { throw EngineError.failedPrecondition("Engine terminated") }
    guard networkEnabled else {
      throw GRPCStatus(
        code: .unavailable,
        message: "Failed to execute pipeline because the client is offline."
      )
    }
    let md = try await fetchMetadataForRPC()
    let stream: any TransportServerStream
    do {
      stream = try await transport.openServerStream(path: path, request: requestBytes, metadata: md)
    } catch let status as GRPCStatus {
      await handleDatastoreCallStatus(status)
      throw status
    }

    var allResults: [PipelineResult] = []
    var lastExecTime: SnapshotVersion? = nil
    var txID: Data? = nil
    var finalStatus: GRPCStatus? = nil
    for await ev in stream.incoming {
      switch ev {
      case .initialHeaders:
        break
      case let .message(bytes):
        do {
          let res = try serializer.decodeExecutePipelineResponseBytes(bytes)
          allResults.append(contentsOf: res.results)
          if let t = res.executionTime { lastExecTime = t }
          if let tx = res.transaction { txID = tx }
        } catch {
          await stream.cancel()
          throw error
        }
      case let .closed(status):
        finalStatus = status
        if !status.isOK {
          await handleDatastoreCallStatus(status)
          throw status
        }
      }
    }
    guard let status = finalStatus else {
      throw GRPCStatus(code: .unavailable, message: "Pipeline stream ended without closing status.")
    }
    if !status.isOK {
      await handleDatastoreCallStatus(status)
      throw status
    }
    return PipelineExecutionResult(
      results: allResults,
      executionTime: lastExecTime,
      transaction: txID
    )
  }

  private static func isRetryableTransactionStatus(_ code: GRPCStatusCode) -> Bool {
    // Mirrors `transaction_runner.cc:34-43` (`IsRetryableTransactionError`).
    code == .aborted
      || code == .alreadyExists
      || code == .failedPrecondition
      || !DatastoreErrorClassifier.isPermanentError(code)
  }

  public func runTransaction<T: Sendable>(maxAttempts: Int = 5,
                                          _ update: @escaping @Sendable (TransactionContext) async throws
                                            -> T) async throws -> T {
    guard !isTerminated else {
      throw EngineError.failedPrecondition("The client has already been terminated.")
    }
    let ser = serializer
    let xport = transport
    let batchGetPath = Self.batchGetRPCPath
    var backoff = ExponentialBackoff(now: clock.now())
    var lastError: (any Error)?
    let totalAttempts = max(1, maxAttempts)

    for attempt in 0 ..< totalAttempts {
      try Task.checkCancellation()
      if isTerminated {
        throw EngineError.failedPrecondition("The client has already been terminated.")
      }

      let delaySeconds = backoff.nextDelay(random: random, now: clock.now())
      if delaySeconds > 0, !skipTransactionRetryDelays {
        try await clock.sleep(nanoseconds: UInt64(delaySeconds * 1_000_000_000))
      }
      try Task.checkCancellation()
      if isTerminated {
        throw EngineError.failedPrecondition("The client has already been terminated.")
      }
      backoff.markAttempt(now: clock.now())

      let md = try await fetchMetadataForRPC()
      let tx = TransactionContext(
        databaseID: databaseID,
        transport: xport,
        metadata: md,
        localLookup: { [weak self] keys in
          do {
            return try await Self.lookupForTransaction(
              keys: keys,
              metadata: md,
              serializer: ser,
              transport: xport,
              rpcPath: batchGetPath
            )
          } catch let status as GRPCStatus {
            await self?.handleDatastoreCallStatus(status)
            throw status
          }
        }
      )
      do {
        let value = try await update(tx)
        try Task.checkCancellation()
        if isTerminated {
          throw EngineError.failedPrecondition("The client has already been terminated.")
        }
        let commitMuts = try await tx.buildCommitMutations()
        if commitMuts.isEmpty { return value }
        let reqBytes = try ser.encodeCommitRequestBytes(mutations: commitMuts)
        _ = try await xport.unaryCall(path: Self.commitRPCPath, request: reqBytes, metadata: md)
        return value
      } catch let status as GRPCStatus {
        await handleDatastoreCallStatus(status)
        if status.code == .resourceExhausted {
          backoff.resetToMax()
        }
        if Task.isCancelled {
          throw CancellationError()
        }
        lastError = status
        let retriable = Self.isRetryableTransactionStatus(status.code)
        if isTerminated || !retriable || attempt + 1 >= totalAttempts { throw status }
      } catch is CancellationError {
        throw CancellationError()
      } catch {
        if Task.isCancelled || isTerminated { throw error }
        let nsErr = error as NSError
        if nsErr.domain == "FIRFirestoreErrorDomain",
           let code = GRPCStatusCode(rawValue: Int32(nsErr.code)),
           Self.isRetryableTransactionStatus(code) {
          if code == .unauthenticated {
            await handleDatastoreCallStatus(GRPCStatus(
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

  private static func lookupForTransaction(keys: [DocumentKey],
                                           metadata: GRPCMetadata,
                                           serializer: FirestoreSerializer,
                                           transport: any FirestoreTransport,
                                           rpcPath: String) async throws -> [MutableDocument] {
    let reqBytes = serializer.encodeBatchGetDocumentsRequestBytes(keys: keys)
    let stream = try await transport.openServerStream(
      path: rpcPath,
      request: reqBytes,
      metadata: metadata
    )
    var foundByKey: [DocumentKey: MutableDocument] = [:]
    foundByKey.reserveCapacity(keys.count)
    var finalStatus: GRPCStatus?
    for await ev in stream.incoming {
      switch ev {
      case .initialHeaders:
        break
      case let .message(bytes):
        do {
          if let doc = try serializer.decodeBatchGetDocumentResult(bytes) {
            foundByKey[doc.key] = doc
          }
        } catch {
          await stream.cancel()
          throw error
        }
      case let .closed(status):
        finalStatus = status
        if !status.isOK {
          throw status
        }
      }
    }
    guard let status = finalStatus else {
      throw GRPCStatus(
        code: .unavailable,
        message: "BatchGetDocuments stream ended without closing status."
      )
    }
    if !status.isOK {
      throw status
    }
    let uniqueKeys = Set(keys)
    guard foundByKey.count >= uniqueKeys.count else {
      throw GRPCStatus(
        code: .unavailable,
        message: "BatchGetDocuments stream returned fewer documents than requested."
      )
    }
    return keys
      .map { foundByKey[$0] ?? MutableDocument(key: $0, state: .noDocument, version: .zero) }
  }
}

/// Pure-Swift Firestore gRPC status classification matching `datastore.cc:453-487`.
public enum DatastoreErrorClassifier {
  public static func isPermanentError(_ code: GRPCStatusCode) -> Bool {
    switch code {
    case .ok:
      return false
    case .cancelled, .unknown, .deadlineExceeded, .resourceExhausted, .internal, .unavailable,
         .unauthenticated:
      return false
    case .invalidArgument, .notFound, .alreadyExists, .permissionDenied, .failedPrecondition,
         .aborted, .outOfRange, .unimplemented, .dataLoss:
      return true
    }
  }

  public static func isPermanentWriteError(_ code: GRPCStatusCode) -> Bool {
    isPermanentError(code) && code != .aborted
  }
}
