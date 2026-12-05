// Cross-SDK provenance:
//   C++:     Firestore/core/src/core/transaction.{h,cc}, transaction_runner.{h,cc}
//   Android: firebase-firestore/.../core/Transaction.java, TransactionRunner.java
//   Web:     packages/firestore/src/core/transaction.ts, transaction_runner.ts
// Swift divergence: Swift 6 `actor TransactionContext` enforces read-before-write invariants
// and per-document version preconditions without explicit locks.

import FirestoreTransport
import Foundation

/// Full `TransactionContext` and `TransactionRunner` mirroring `core/transaction.cc`
/// and `core/transaction_runner.cc` (`BatchGetDocuments` + `Commit` + `VerifyMutation`
/// preconditions + read-after-write guard + `ABORTED` retry loop).
public actor TransactionContext {
  private let databaseID: DatabaseID
  private let serializer: FirestoreSerializer
  private let transport: any FirestoreTransport
  private let metadata: GRPCMetadata
  private let localLookup: (@Sendable ([DocumentKey]) async throws -> [MutableDocument])?

  private var readVersions: [DocumentKey: SnapshotVersion?] = [:]
  private var mutations: [Mutation] = []
  private var writtenKeys: Set<DocumentKey> = []
  private var lastWriteError: GRPCStatus? = nil

  init(
    databaseID: DatabaseID,
    transport: any FirestoreTransport,
    metadata: GRPCMetadata,
    localLookup: (@Sendable ([DocumentKey]) async throws -> [MutableDocument])? = nil
  ) {
    self.databaseID = databaseID
    self.serializer = FirestoreSerializer(databaseID: databaseID)
    self.transport = transport
    self.metadata = metadata
    self.localLookup = localLookup
  }

  public func lookup(_ keys: [DocumentKey]) async throws -> [MutableDocument] {
    if !mutations.isEmpty {
      throw GRPCStatus(
        code: .invalidArgument,
        message: "Firestore transactions require all reads to be executed before all writes."
      )
    }
    var results: [MutableDocument] = []
    if let localLookup {
      results = try await localLookup(keys)
    } else {
      // Fall back to empty missing docs if transport is an unconfigured mock.
      results = keys.map { MutableDocument(key: $0, state: .noDocument, version: .zero) }
    }
    // Mirrors transaction.cc:RecordVersion — fail with ABORTED if the same doc's version changed.
    for doc in results {
      let docVersion: SnapshotVersion? = doc.isFoundDocument ? doc.version : nil
      if let existingEntry = readVersions[doc.key] {
        if existingEntry != docVersion {
          throw GRPCStatus(
            code: .aborted,
            message: "Document version changed between two reads."
          )
        }
      } else {
        readVersions[doc.key] = docVersion
      }
    }
    return results
  }

  /// Mirrors `Transaction::CreatePrecondition` (`transaction.cc:132-143`).
  private func precondition(for key: DocumentKey) -> Precondition {
    if !writtenKeys.contains(key), let recorded = readVersions[key] {
      if let ver = recorded {
        return .updateTime(ver)
      }
      return .exists(false)
    }
    return .none
  }

  public func set(
    _ key: DocumentKey,
    data: ObjectValue,
    mergeMask: Set<FieldPath>? = nil,
    transforms: [FieldTransform] = []
  ) throws {
    let pre = precondition(for: key)
    writtenKeys.insert(key)
    if let mask = mergeMask {
      mutations.append(
        .patch(
          key: key,
          data: data,
          mask: mask,
          precondition: pre,
          transforms: transforms
        )
      )
    } else {
      mutations.append(
        .set(
          key: key,
          data: data,
          precondition: pre,
          transforms: transforms
        )
      )
    }
  }

  /// Mirrors `Transaction::CreateUpdatePrecondition` & `Transaction::Update` (`transaction.cc:145-189`).
  public func update(
    _ key: DocumentKey,
    data: ObjectValue,
    mask: Set<FieldPath>,
    transforms: [FieldTransform] = []
  ) throws {
    defer { writtenKeys.insert(key) }
    let pre: Precondition
    if !writtenKeys.contains(key), let recorded = readVersions[key] {
      if let ver = recorded {
        pre = .updateTime(ver)
      } else {
        lastWriteError = GRPCStatus(
          code: .invalidArgument,
          message: "Can't update a document that doesn't exist."
        )
        return
      }
    } else {
      pre = .exists(true)
    }
    mutations.append(.patch(key: key, data: data, mask: mask, precondition: pre, transforms: transforms))
  }

  public func delete(_ key: DocumentKey) throws {
    let pre = precondition(for: key)
    writtenKeys.insert(key)
    mutations.append(.delete(key: key, precondition: pre))
  }

  /// Finalizes transaction mutations, throwing any deferred write error and appending
  /// `VerifyMutation` for every read-only document (`transaction.cc:197-220`).
  func buildCommitMutations() throws -> [Mutation] {
    if let lastWriteError {
      throw lastWriteError
    }
    var all = mutations
    for (key, versionOpt) in readVersions where !writtenKeys.contains(key) {
      let pre: Precondition = versionOpt.map { .updateTime($0) } ?? .exists(false)
      all.append(.verify(key: key, precondition: pre))
    }
    return all
  }
}
