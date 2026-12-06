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
  public func runAggregationQuery(
    _ query: Query,
    aggregates: [AggregateField]
  ) async throws -> AggregateQuerySnapshot {
    guard !isTerminated else { throw EngineError.failedPrecondition("Engine terminated") }
    guard networkEnabled else {
      throw GRPCStatus(
        code: .unavailable,
        message: "Failed to get aggregate result because the client is offline."
      )
    }
    let gen = userGeneration
    let md = (try await fetchCurrentMetadata(expectedGeneration: gen))
      ?? serializer.requiredGRPCMetadata(authToken: nil, appCheckToken: nil)
    let reqBytes = try serializer.encodeRunAggregationQueryRequestBytes(query: query, aggregates: aggregates)
    let stream = try await transport.openServerStream(
      path: Self.runAggregationQueryRPCPath,
      request: reqBytes,
      metadata: md
    )
    var merged: [String: FirestoreValue] = [:]
    for await ev in stream.incoming {
      switch ev {
      case .initialHeaders:
        break
      case .message(let bytes):
        let fields = try serializer.decodeRunAggregationQueryResponseBytes(bytes)
        for (k, v) in fields { merged[k] = v }
      case .closed(let status):
        if status.code != .ok { throw status }
      }
    }
    return AggregateQuerySnapshot(query: query, results: merged)
  }

  func runRawServerStreamPipeline(path: String, requestBytes: Data) async throws -> PipelineExecutionResult {
    guard !isTerminated else { throw EngineError.failedPrecondition("Engine terminated") }
    let gen = userGeneration
    let md = (try await fetchCurrentMetadata(expectedGeneration: gen))
      ?? serializer.requiredGRPCMetadata(authToken: nil, appCheckToken: nil)
    let stream = try await transport.openServerStream(path: path, request: requestBytes, metadata: md)
    var allDocs: [MutableDocument] = []
    var lastExecTime: SnapshotVersion? = nil
    var txID: Data? = nil
    for await ev in stream.incoming {
      switch ev {
      case .initialHeaders:
        break
      case .message(let bytes):
        let res = try serializer.decodeExecutePipelineResponseBytes(bytes)
        allDocs.append(contentsOf: res.results)
        if let t = res.executionTime { lastExecTime = t }
        if let tx = res.transaction { txID = tx }
      case .closed(let status):
        if status.code != .ok { throw status }
      }
    }
    return PipelineExecutionResult(results: allDocs, executionTime: lastExecTime, transaction: txID)
  }

  private static func isRetryableTransactionStatus(_ code: GRPCStatusCode) -> Bool {
    // Mirrors `transaction_runner.cc:34-43` (`IsRetryableTransactionError`).
    code == .aborted
      || code == .alreadyExists
      || code == .failedPrecondition
      || !DatastoreErrorClassifier.isPermanentError(code)
  }

  public func runTransaction<T: Sendable>(
    maxAttempts: Int = 5,
    _ update: @escaping @Sendable (TransactionContext) async throws -> T
  ) async throws -> T {
    guard !isTerminated else {
      throw EngineError.failedPrecondition("The client has already been terminated.")
    }
    let gen = userGeneration
    let md = (try await fetchCurrentMetadata(expectedGeneration: gen))
      ?? serializer.requiredGRPCMetadata(authToken: nil, appCheckToken: nil)
    let ser = self.serializer
    let xport = self.transport
    let batchGetPath = Self.batchGetRPCPath
    var lastError: (any Error)?
    for attempt in 0..<max(1, maxAttempts) {
      if isTerminated {
        throw EngineError.failedPrecondition("The client has already been terminated.")
      }
      let tx = TransactionContext(
        databaseID: databaseID,
        transport: xport,
        metadata: md,
        localLookup: { keys in
          try await Self.lookupForTransaction(
            keys: keys,
            metadata: md,
            serializer: ser,
            transport: xport,
            rpcPath: batchGetPath
          )
        }
      )
      do {
        let value = try await update(tx)
        if isTerminated {
          throw EngineError.failedPrecondition("The client has already been terminated.")
        }
        let commitMuts = try await tx.buildCommitMutations()
        if commitMuts.isEmpty { return value }
        let reqBytes = try ser.encodeCommitRequestBytes(mutations: commitMuts)
        _ = try await xport.unaryCall(path: Self.commitRPCPath, request: reqBytes, metadata: md)
        return value
      } catch let status as GRPCStatus {
        lastError = status
        let retriable = Self.isRetryableTransactionStatus(status.code)
        if isTerminated || !retriable || attempt + 1 >= maxAttempts { throw status }
      } catch {
        if isTerminated { throw error }
        let nsErr = error as NSError
        if nsErr.domain == "FIRFirestoreErrorDomain",
          let code = GRPCStatusCode(rawValue: Int32(nsErr.code)),
          Self.isRetryableTransactionStatus(code)
        {
          lastError = error
          if attempt + 1 >= maxAttempts { throw error }
        } else {
          throw error
        }
      }
    }
    throw lastError ?? EngineError.aborted("Transaction failed after \(maxAttempts) attempts")
  }

  private static func lookupForTransaction(
    keys: [DocumentKey],
    metadata: GRPCMetadata,
    serializer: FirestoreSerializer,
    transport: any FirestoreTransport,
    rpcPath: String
  ) async throws -> [MutableDocument] {
    let reqBytes = serializer.encodeBatchGetDocumentsRequestBytes(keys: keys)
    let stream = try await transport.openServerStream(
      path: rpcPath,
      request: reqBytes,
      metadata: metadata
    )
    var foundByKey: [DocumentKey: MutableDocument] = [:]
    foundByKey.reserveCapacity(keys.count)
    for await ev in stream.incoming {
      switch ev {
      case .initialHeaders:
        break
      case .message(let bytes):
        switch try serializer.decodeBatchGetDocumentsResponseBytes(bytes) {
        case .found(let d):
          foundByKey[d.key] = d
        case .missing(let k):
          foundByKey[k] = MutableDocument(key: k, state: .noDocument, version: .zero)
        case .empty:
          break
        }
      case .closed(let status):
        if !status.isOK {
          throw status
        }
      }
    }
    return keys.map { foundByKey[$0] ?? MutableDocument(key: $0, state: .noDocument, version: .zero) }
  }
}

/// Pure-Swift Firestore gRPC status classification matching `datastore.cc:453-487`.
public enum DatastoreErrorClassifier {
  public static func isPermanentError(_ code: GRPCStatusCode) -> Bool {
    switch code {
    case .ok:
      return false
    case .cancelled, .unknown, .deadlineExceeded, .resourceExhausted, .internal, .unavailable, .unauthenticated:
      return false
    case .invalidArgument, .notFound, .alreadyExists, .permissionDenied, .failedPrecondition, .aborted, .outOfRange, .unimplemented, .dataLoss:
      return true
    }
  }

  public static func isPermanentWriteError(_ code: GRPCStatusCode) -> Bool {
    isPermanentError(code) && code != .aborted
  }
}
