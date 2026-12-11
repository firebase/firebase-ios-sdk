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

import FirestoreTransport
import Foundation

/// Handles unary and server-streaming Firestore RPCs (`Commit`, `BatchGetDocuments`,
/// `RunAggregationQuery`, `ExecutePipeline`), stream creation, and token invalidation on
/// `UNAUTHENTICATED` responses.
final class Datastore: Sendable {
  static let listenRPCPath = "/google.firestore.v1.Firestore/Listen"
  static let writeRPCPath = "/google.firestore.v1.Firestore/Write"
  static let commitRPCPath = "/google.firestore.v1.Firestore/Commit"
  static let batchGetRPCPath = "/google.firestore.v1.Firestore/BatchGetDocuments"
  static let runAggregationQueryRPCPath = "/google.firestore.v1.Firestore/RunAggregationQuery"
  static let executePipelineRPCPath = "/google.firestore.v1.Firestore/ExecutePipeline"

  let databaseID: DatabaseID
  let serializer: RemoteSerializer
  let transport: any FirestoreTransport
  let authProvider: (any AuthTokenProvider)?
  let appCheckProvider: (any AppCheckTokenProvider)?
  let metadataProvider: (any FirebaseMetadataProvider)?

  init(databaseID: DatabaseID,
       serializer: RemoteSerializer,
       transport: any FirestoreTransport,
       authProvider: (any AuthTokenProvider)? = nil,
       appCheckProvider: (any AppCheckTokenProvider)? = nil,
       metadataProvider: (any FirebaseMetadataProvider)? = nil) {
    self.databaseID = databaseID
    self.serializer = serializer
    self.transport = transport
    self.authProvider = authProvider
    self.appCheckProvider = appCheckProvider
    self.metadataProvider = metadataProvider
  }

  /// Fetches Auth and App Check tokens concurrently and builds required GFE/Firestore gRPC headers.
  func fetchRawMetadata() async throws -> GRPCMetadata {
    async let authTokTask: String? = authProvider?.token(forceRefresh: false)
    async let appCheckTokTask: String? = appCheckProvider?.token(forceRefresh: false)
    let (authTok, appCheckTok) = try await (authTokTask, appCheckTokTask)
    return serializer.requiredGRPCMetadata(
      authToken: authTok,
      appCheckToken: appCheckTok,
      extraHeaders: metadataProvider?.metadataHeaders() ?? []
    )
  }

  func handleCallStatus(_ status: GRPCStatus) async {
    if status.code == .unauthenticated {
      await authProvider?.invalidateToken()
      await appCheckProvider?.invalidateToken()
    }
  }

  func openListenStream(metadata: GRPCMetadata) async throws -> any TransportBidiStream {
    try await transport.openBidiStream(path: Self.listenRPCPath, metadata: metadata)
  }

  func openWriteStream(metadata: GRPCMetadata) async throws -> any TransportBidiStream {
    try await transport.openBidiStream(path: Self.writeRPCPath, metadata: metadata)
  }

  func commit(_ mutations: [Mutation], metadata: GRPCMetadata) async throws {
    let reqBytes = try serializer.encodeCommitRequestBytes(mutations: mutations)
    do {
      _ = try await transport.unaryCall(
        path: Self.commitRPCPath,
        request: reqBytes,
        metadata: metadata
      )
    } catch let status as GRPCStatus {
      await handleCallStatus(status)
      throw status
    }
  }

  func lookup(_ keys: [DocumentKey], metadata: GRPCMetadata) async throws -> [MutableDocument] {
    let reqBytes = serializer.encodeBatchGetDocumentsRequestBytes(keys: keys)
    let stream: any TransportServerStream
    do {
      stream = try await transport.openServerStream(
        path: Self.batchGetRPCPath,
        request: reqBytes,
        metadata: metadata
      )
    } catch let status as GRPCStatus {
      await handleCallStatus(status)
      throw status
    }
    if Task.isCancelled {
      await stream.cancel()
      throw CancellationError()
    }

    var foundByKey: [DocumentKey: MutableDocument] = [:]
    foundByKey.reserveCapacity(keys.count)
    var finalStatus: GRPCStatus?
    for await ev in stream.incoming {
      if Task.isCancelled {
        await stream.cancel()
        throw CancellationError()
      }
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
          await handleCallStatus(status)
          throw status
        }
      }
    }
    if Task.isCancelled {
      await stream.cancel()
      throw CancellationError()
    }
    guard let status = finalStatus else {
      throw GRPCStatus(
        code: .unavailable,
        message: "BatchGetDocuments stream ended without closing status."
      )
    }
    if !status.isOK {
      await handleCallStatus(status)
      throw status
    }
    let uniqueKeys = Set(keys)
    guard uniqueKeys.allSatisfy({ foundByKey[$0] != nil }) else {
      throw GRPCStatus(
        code: .unavailable,
        message: "BatchGetDocuments stream did not return all requested documents."
      )
    }
    return try keys.map { key in
      guard let doc = foundByKey[key] else {
        throw GRPCStatus(
          code: .unavailable,
          message: "BatchGetDocuments stream missing requested document."
        )
      }
      return doc
    }
  }

  func runAggregationQuery(_ query: Query,
                           aggregates: [AggregateField],
                           metadata: GRPCMetadata) async throws -> AggregateQuerySnapshot {
    let reqBytes = try serializer.encodeRunAggregationQueryRequestBytes(
      query: query,
      aggregates: aggregates
    )
    let stream: any TransportServerStream
    do {
      stream = try await transport.openServerStream(
        path: Self.runAggregationQueryRPCPath,
        request: reqBytes,
        metadata: metadata
      )
    } catch let status as GRPCStatus {
      await handleCallStatus(status)
      throw status
    }
    if Task.isCancelled {
      await stream.cancel()
      throw CancellationError()
    }

    var merged: [String: FirestoreValue] = [:]
    var finalStatus: GRPCStatus?
    for await ev in stream.incoming {
      if Task.isCancelled {
        await stream.cancel()
        throw CancellationError()
      }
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
          await handleCallStatus(status)
          throw status
        }
      }
    }
    if Task.isCancelled {
      await stream.cancel()
      throw CancellationError()
    }
    guard let status = finalStatus else {
      throw GRPCStatus(
        code: .unavailable,
        message: "Aggregation stream ended without closing status."
      )
    }
    if !status.isOK {
      await handleCallStatus(status)
      throw status
    }
    return AggregateQuerySnapshot(query: query, results: merged)
  }

  func executePipeline(_ pipeline: StructuredPipeline,
                       options: ExecutePipelineOptions = .init(),
                       metadata: GRPCMetadata) async throws -> PipelineExecutionResult {
    let reqBytes = try serializer.encodeExecutePipelineRequestBytes(pipeline, options: options)
    return try await executeRawPipeline(
      path: Self.executePipelineRPCPath,
      requestBytes: reqBytes,
      metadata: metadata
    )
  }

  func executeRawPipeline(path: String,
                          requestBytes: Data,
                          metadata: GRPCMetadata) async throws -> PipelineExecutionResult {
    let stream: any TransportServerStream
    do {
      stream = try await transport.openServerStream(
        path: path,
        request: requestBytes,
        metadata: metadata
      )
    } catch let status as GRPCStatus {
      await handleCallStatus(status)
      throw status
    }
    if Task.isCancelled {
      await stream.cancel()
      throw CancellationError()
    }

    let collected: (
      results: [PipelineDocumentResult],
      executionTime: Timestamp?,
      transaction: Data?,
      explainStatsBytes: Data?,
      receivedAnyResponse: Bool,
      finalStatus: GRPCStatus?
    ) = try await withTaskCancellationHandler {
      var allResults: [PipelineDocumentResult] = []
      var lastExecTime: Timestamp?
      var txID: Data?
      var lastExplainStatsBytes: Data?
      var receivedAnyResponse = false
      var finalStatus: GRPCStatus?
      for await ev in stream.incoming {
        if Task.isCancelled {
          await stream.cancel()
          throw CancellationError()
        }
        switch ev {
        case .initialHeaders:
          break
        case let .message(bytes):
          receivedAnyResponse = true
          do {
            let res = try serializer.decodeExecutePipelineResponseBytes(bytes)
            allResults.append(contentsOf: res.results)
            if let t = res.executionTime { lastExecTime = t }
            if let tx = res.transaction { txID = tx }
            if let stats = res.explainStatsBytes { lastExplainStatsBytes = stats }
          } catch {
            await stream.cancel()
            throw error
          }
        case let .closed(status):
          finalStatus = status
          if !status.isOK {
            await handleCallStatus(status)
            throw status
          }
        }
      }
      return (
        allResults,
        lastExecTime,
        txID,
        lastExplainStatsBytes,
        receivedAnyResponse,
        finalStatus
      )
    } onCancel: {
      Task {
        await stream.cancel()
      }
    }

    if Task.isCancelled {
      await stream.cancel()
      throw CancellationError()
    }
    guard let status = collected.finalStatus else {
      throw GRPCStatus(code: .unavailable, message: "Pipeline stream ended without closing status.")
    }
    if !status.isOK {
      await handleCallStatus(status)
      throw status
    }
    guard collected.receivedAnyResponse else {
      throw GRPCStatus(code: .internal, message: "Received empty response for RunPipeline")
    }
    return PipelineExecutionResult(
      results: collected.results,
      executionTime: collected.executionTime,
      transaction: collected.transaction,
      explainStatsBytes: collected.explainStatsBytes
    )
  }
}

/// Firestore gRPC status classification for stream and transaction retry decisions.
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
