// Cross-SDK provenance:
//   C++:     Firestore/core/src/remote/serializer.{h,cc}
//   Android: firebase-firestore/.../remote/RemoteSerializer.java
//   Web:     packages/firestore/src/remote/serializer.ts
// Swift divergence: zero-dependency `ProtobufWireCodec` wire codec for `google.firestore.v1`
// RPCs, preserving raw UTF-8 map keys (`RawUTF8Key`) and IEEE-754 double bit patterns.

import Dispatch
import FirestoreTransport
import Foundation
import os

public enum SerializerError: Error, Sendable, Equatable {
  case unimplemented(String)
  case invalidProto(String)
}

/// Aggregation field specification for `RunAggregationQuery` (`count`, `sum`, `avg`).
public enum AggregateField: Sendable, Equatable, Hashable {
  case count(alias: String, upTo: Int64? = nil)
  case sum(field: FieldPath, alias: String)
  case average(field: FieldPath, alias: String)

  public var alias: String {
    switch self {
    case let .count(a, _), let .sum(_, a), let .average(_, a): return a
    }
  }
}

/// Result of `FirestoreEngine.runAggregationQuery`.
public struct AggregateQuerySnapshot: Sendable, Equatable {
  public let query: Query
  public let results: [String: FirestoreValue]

  public init(query: Query, results: [String: FirestoreValue]) {
    self.query = query
    self.results = results
  }
}

/// Decoded `google.firestore.v1.WriteResponse` payload.
public struct DecodedWriteResponse: Sendable, Equatable {
  public let streamID: String
  public let streamToken: Data
  public let commitTime: SnapshotVersion?
  public let writeResults: [MutationResult]

  public init(streamID: String = "",
              streamToken: Data = Data(),
              commitTime: SnapshotVersion? = nil,
              writeResults: [MutationResult] = []) {
    self.streamID = streamID
    self.streamToken = streamToken
    self.commitTime = commitTime
    self.writeResults = writeResults
  }
}

/// Decoded `google.firestore.v1.BatchGetDocumentsResponse` payload.
public enum DecodedBatchGetDocument: Sendable, Equatable {
  case found(MutableDocument)
  case missing(DocumentKey)
  case empty
}

/// Per-serializer one-shot storage for pending target listen purposes (such as existence filter
/// mismatch tags) bridged across `SyncEngine.resendMismatchedTargets` without requiring
/// `@unchecked Sendable`.
private protocol PendingListenPurposeStorage: Sendable {
  func setAll(_ purposes: [Int32: QueryPurpose])
  func clearAll()
  func clear(targetID: Int32)
  func take(targetID: Int32) -> QueryPurpose?
}

@available(iOS 16.0, macOS 13.0, tvOS 16.0, watchOS 9.0, *)
private final class UnfairLockPendingListenPurposeStorage: PendingListenPurposeStorage, Sendable {
  private let lock = OSAllocatedUnfairLock<[Int32: QueryPurpose]>(initialState: [:])

  func setAll(_ purposes: [Int32: QueryPurpose]) {
    lock.withLock { $0 = purposes }
  }

  func clearAll() {
    lock.withLock { $0.removeAll() }
  }

  func clear(targetID: Int32) {
    lock.withLock { _ = $0.removeValue(forKey: targetID) }
  }

  func take(targetID: Int32) -> QueryPurpose? {
    lock.withLock { $0.removeValue(forKey: targetID) }
  }
}

private actor ActorPendingListenPurposeStorage {
  private var purposes: [Int32: QueryPurpose] = [:]

  func setAll(_ next: [Int32: QueryPurpose]) {
    purposes = next
  }

  func clearAll() {
    purposes.removeAll()
  }

  func clear(targetID: Int32) {
    purposes.removeValue(forKey: targetID)
  }

  func take(targetID: Int32) -> QueryPurpose? {
    purposes.removeValue(forKey: targetID)
  }
}

private final class LegacyPendingListenPurposeStorage: PendingListenPurposeStorage, Sendable {
  private let storage = ActorPendingListenPurposeStorage()

  func setAll(_ purposes: [Int32: QueryPurpose]) {
    let sem = DispatchSemaphore(value: 0)
    Task.detached { [storage] in
      await storage.setAll(purposes)
      sem.signal()
    }
    sem.wait()
  }

  func clearAll() {
    let sem = DispatchSemaphore(value: 0)
    Task.detached { [storage] in
      await storage.clearAll()
      sem.signal()
    }
    sem.wait()
  }

  func clear(targetID: Int32) {
    let sem = DispatchSemaphore(value: 0)
    Task.detached { [storage] in
      await storage.clear(targetID: targetID)
      sem.signal()
    }
    sem.wait()
  }

  func take(targetID: Int32) -> QueryPurpose? {
    let sem = DispatchSemaphore(value: 0)
    // SAFETY: Written once by the detached task before signaling `sem`, and read only after `sem.wait()` completes.
    nonisolated(unsafe) var result: QueryPurpose? = nil
    Task.detached { [storage] in
      result = await storage.take(targetID: targetID)
      sem.signal()
    }
    sem.wait()
    return result
  }
}

private func makePendingListenPurposeStorage() -> any PendingListenPurposeStorage {
  if #available(iOS 16.0, macOS 13.0, tvOS 16.0, watchOS 9.0, *) {
    return UnfairLockPendingListenPurposeStorage()
  }
  return LegacyPendingListenPurposeStorage()
}

/// Zero-dependency protobuf3 wire serializer between `FirestoreCore` domain types and
/// `google.firestore.v1` binary wire payloads, mirroring
/// `firebase-ios-sdk/Firestore/core/src/remote/serializer.cc`.
///
/// Preserves exact raw-UTF-8 map keys (`RawUTF8Key`) across wire encode/decode so NFD and NFC
/// sibling keys never collapse under Swift `String` canonical Unicode equality.
public struct FirestoreSerializer: Sendable {
  /// Firestore SDK version sent in `x-goog-api-client` telemetry headers.
  public static let sdkVersion = "13.3.0"

  /// Standard protobuf `Timestamp` inclusive bounds (`0001-01-01T00:00:00Z` ..
  /// `9999-12-31T23:59:59Z`).
  static let minTimestampSeconds: Int64 = -62_135_596_800
  static let maxTimestampSeconds: Int64 = 253_402_300_799

  public let databaseID: DatabaseID
  private let pendingListenPurposes: any PendingListenPurposeStorage

  public init(databaseID: DatabaseID) {
    self.databaseID = databaseID
    pendingListenPurposes = makePendingListenPurposeStorage()
  }

  public var databaseName: String {
    "projects/\(databaseID.projectID)/databases/\(databaseID.databaseID)"
  }

  public var documentsRootName: String {
    "\(databaseName)/documents"
  }

  public func encodeKey(_ key: DocumentKey) -> String {
    "\(documentsRootName)/\(key.canonicalString)"
  }

  public func encodeQueryPath(_ path: ResourcePath) -> String {
    if path.segments.isEmpty {
      return documentsRootName
    }
    return "\(documentsRootName)/\(path.canonicalString)"
  }

  /// Decodes a fully qualified Firestore document resource name into a `DocumentKey`.
  ///
  /// Matching and splitting operate on raw UTF-8 bytes so segments beginning with Unicode
  /// combining marks cannot merge with a preceding slash delimiter, and document paths are
  /// required to contain a non-empty even number of non-empty segments.
  public func decodeKey(_ name: String) throws -> DocumentKey {
    let prefix = "\(documentsRootName)/"
    let nameUTF8 = name.utf8
    let prefixUTF8 = prefix.utf8
    guard nameUTF8.starts(with: prefixUTF8) else {
      throw SerializerError.invalidProto("Document name does not match database prefix: \(name)")
    }
    let remainderStart = nameUTF8.index(nameUTF8.startIndex, offsetBy: prefixUTF8.count)
    let segments = try Self.splitUTF8PathSegments(name[...].utf8[remainderStart...])
    guard segments.count >= 2 && segments.count % 2 == 0 else {
      throw SerializerError.invalidProto(
        "Document path must have an even number of non-empty segments: \(name)"
      )
    }
    return DocumentKey(path: ResourcePath(segments))
  }

  static func splitUTF8PathSegments(_ utf8: Substring.UTF8View) throws -> [String] {
    guard !utf8.isEmpty else {
      throw SerializerError.invalidProto("Document path is empty")
    }
    var segments: [String] = []
    var start = utf8.startIndex
    var idx = start
    while idx < utf8.endIndex {
      if utf8[idx] == UInt8(ascii: "/") {
        if idx == start {
          throw SerializerError.invalidProto("Document path contains an empty segment")
        }
        segments.append(String(decoding: utf8[start ..< idx], as: UTF8.self))
        start = utf8.index(after: idx)
        idx = start
      } else {
        idx = utf8.index(after: idx)
      }
    }
    if start == utf8.endIndex {
      throw SerializerError.invalidProto("Document path contains a trailing slash")
    }
    segments.append(String(decoding: utf8[start ..< utf8.endIndex], as: UTF8.self))
    return segments
  }

  // MARK: - Pending Listen Purpose Bridge

  func registerPendingListenPurposes(_ purposes: [Int32: QueryPurpose]) {
    pendingListenPurposes.setAll(purposes)
  }

  func clearPendingListenPurposes() {
    pendingListenPurposes.clearAll()
  }

  func clearPendingListenPurpose(for targetID: Int32) {
    pendingListenPurposes.clear(targetID: targetID)
  }

  func consumePendingListenPurpose(for targetID: Int32) -> QueryPurpose? {
    pendingListenPurposes.take(targetID: targetID)
  }

  // MARK: - Mandatory GFE gRPC Routing & Auth Metadata

  public func requiredGRPCMetadata(authToken: String?,
                                   appCheckToken: String?,
                                   gmpAppID: String? = nil,
                                   extraHeaders: [(String, String)] = []) -> GRPCMetadata {
    var md = GRPCMetadata([
      ("google-cloud-resource-prefix", databaseName),
      ("x-goog-request-params", databaseName),
      ("x-goog-api-client", "gl-swift/ fire/\(Self.sdkVersion) grpc/swift"),
    ])
    if let authToken, !authToken.isEmpty {
      md.append(name: "authorization", value: "Bearer \(authToken)")
    }
    if let appCheckToken, !appCheckToken.isEmpty {
      md.append(name: "x-firebase-appcheck", value: appCheckToken)
    }
    if let gmpAppID, !gmpAppID.isEmpty {
      md.append(name: "x-firebase-gmpid", value: gmpAppID)
    }
    for (name, value) in extraHeaders where !value.isEmpty {
      md.append(name: name, value: value)
    }
    return md
  }
}
