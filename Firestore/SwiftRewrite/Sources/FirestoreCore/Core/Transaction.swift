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

/// Transaction state machine (tracks read versions,
/// enforces read-before-write and single-commit invariants, tracks permanent failure, and builds
/// `VerifyMutation` preconditions).
public actor TransactionContext {
  private enum RecordedReadVersion: Equatable {
    case missing
    case found(SnapshotVersion)
  }

  private let localLookup: (@Sendable ([DocumentKey]) async throws -> [MutableDocument])?

  private var readVersions: [DocumentKey: RecordedReadVersion] = [:]
  private var mutations: [Mutation] = []
  private var writtenKeys: Set<DocumentKey> = []
  private var lastWriteError: GRPCStatus?
  private var isCommitted: Bool = false
  private var permanentlyFailed: Bool = false

  init(localLookup: (@Sendable ([DocumentKey]) async throws -> [MutableDocument])? = nil) {
    self.localLookup = localLookup
  }

  init(databaseID: DatabaseID,
       transport: any FirestoreTransport,
       metadata: GRPCMetadata,
       localLookup: (@Sendable ([DocumentKey]) async throws -> [MutableDocument])? = nil) {
    _ = (databaseID, transport, metadata)
    self.localLookup = localLookup
  }

  var isPermanentlyFailed: Bool {
    permanentlyFailed
  }

  private func ensureNotCommitted() throws {
    if isCommitted {
      throw GRPCStatus(
        code: .failedPrecondition,
        message: "A transaction object cannot be used after its update callback has been invoked."
      )
    }
  }

  public func lookup(_ keys: [DocumentKey]) async throws -> [MutableDocument] {
    try ensureNotCommitted()
    if !mutations.isEmpty {
      throw GRPCStatus(
        code: .invalidArgument,
        message: "Firestore transactions require all reads to be executed before all writes."
      )
    }
    var results: [MutableDocument] = []
    if let localLookup {
      do {
        results = try await localLookup(keys)
      } catch let status as GRPCStatus {
        if !TransactionRunner.isRetryableStatus(status.code) {
          permanentlyFailed = true
        }
        throw status
      }
    } else {
      // Fall back to empty missing docs if transport is an unconfigured mock.
      results = keys.map { MutableDocument(key: $0, state: .noDocument, version: .zero) }
    }
    // Re-check commit and write invariants after suspension so concurrent writes interleaved
    // across `await` cannot violate transaction read-before-write or post-commit guarantees.
    try ensureNotCommitted()
    if !mutations.isEmpty {
      throw GRPCStatus(
        code: .invalidArgument,
        message: "Firestore transactions require all reads to be executed before all writes."
      )
    }
    // Fail with ABORTED if the same document's version changed between reads.
    for doc in results {
      let recorded: RecordedReadVersion = doc.isFoundDocument ? .found(doc.version) : .missing
      if let existingEntry = readVersions[doc.key] {
        if existingEntry != recorded {
          throw GRPCStatus(
            code: .aborted,
            message: "Document version changed between two reads."
          )
        }
      } else {
        readVersions[doc.key] = recorded
      }
    }
    return results
  }

  /// Creates a write precondition from the previously read version of `key`, if any.
  private func precondition(for key: DocumentKey) -> Precondition {
    if !writtenKeys.contains(key), let recorded = readVersions[key] {
      switch recorded {
      case let .found(ver):
        return .updateTime(ver)
      case .missing:
        return .exists(false)
      }
    }
    return .none
  }

  public func set(_ key: DocumentKey,
                  data: ObjectValue,
                  mergeMask: Set<FieldPath>? = nil,
                  transforms: [FieldTransform] = []) throws {
    try ensureNotCommitted()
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

  /// Creates an update precondition requiring the document to exist at its previously read version.
  public func update(_ key: DocumentKey,
                     data: ObjectValue,
                     mask: Set<FieldPath>,
                     transforms: [FieldTransform] = []) throws {
    try ensureNotCommitted()
    defer { writtenKeys.insert(key) }
    let pre: Precondition
    if !writtenKeys.contains(key), let recorded = readVersions[key] {
      switch recorded {
      case let .found(ver):
        pre = .updateTime(ver)
      case .missing:
        lastWriteError = GRPCStatus(
          code: .invalidArgument,
          message: "Can't update a document that doesn't exist."
        )
        return
      }
    } else {
      pre = .exists(true)
    }
    mutations.append(.patch(
      key: key,
      data: data,
      mask: mask,
      precondition: pre,
      transforms: transforms
    ))
  }

  public func delete(_ key: DocumentKey) throws {
    try ensureNotCommitted()
    let pre = precondition(for: key)
    writtenKeys.insert(key)
    mutations.append(.delete(key: key, precondition: pre))
  }

  /// Finalizes transaction mutations, throwing any deferred write error and appending
  /// `VerifyMutation` for every read-only document.
  func buildCommitMutations() throws -> [Mutation] {
    try ensureNotCommitted()
    defer { isCommitted = true }
    if let lastWriteError {
      throw lastWriteError
    }
    var all = mutations
    for key in readVersions.keys.sorted() where !writtenKeys.contains(key) {
      guard let recorded = readVersions[key] else { continue }
      let pre: Precondition
      switch recorded {
      case let .found(ver):
        pre = .updateTime(ver)
      case .missing:
        pre = .exists(false)
      }
      all.append(.verify(key: key, precondition: pre))
    }
    return all
  }
}
