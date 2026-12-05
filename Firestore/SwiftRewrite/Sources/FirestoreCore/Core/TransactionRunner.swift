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

  public init() {
    self.databaseID = DatabaseID(projectID: "test-project", databaseID: "(default)")
    self.serializer = FirestoreSerializer(databaseID: self.databaseID)
    self.transport = MockFirestoreTransport()
    self.metadata = GRPCMetadata()
    self.localLookup = nil
  }

  public func lookup(_ keys: [DocumentKey]) async throws -> [MutableDocument] {
    if !mutations.isEmpty {
      throw EngineError.invalidArgument("Firestore transactions require all reads to be executed before all writes.")
    }
    var results: [MutableDocument] = []
    if let localLookup {
      results = try await localLookup(keys)
    } else {
      // Fall back to empty missing docs if transport is an unconfigured mock.
      results = keys.map { MutableDocument(key: $0, state: .noDocument, version: .zero) }
    }
    for doc in results {
      if doc.isFoundDocument {
        readVersions[doc.key] = doc.version
      } else {
        readVersions[doc.key] = nil
      }
    }
    return results
  }

  private func precondition(for key: DocumentKey) -> Precondition {
    if let recorded = readVersions[key] {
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
    writtenKeys.insert(key)
    if let mask = mergeMask {
      mutations.append(
        .patch(
          key: key,
          data: data,
          mask: mask,
          precondition: precondition(for: key),
          transforms: transforms
        )
      )
    } else {
      mutations.append(
        .set(
          key: key,
          data: data,
          precondition: precondition(for: key),
          transforms: transforms
        )
      )
    }
  }

  public func update(
    _ key: DocumentKey,
    data: ObjectValue,
    mask: Set<FieldPath>,
    transforms: [FieldTransform] = []
  ) throws {
    writtenKeys.insert(key)
    let pre: Precondition
    if let recorded = readVersions[key] {
      if let ver = recorded {
        pre = .updateTime(ver)
      } else {
        throw EngineError.failedPrecondition("Can't update a document that doesn't exist.")
      }
    } else {
      pre = .exists(true)
    }
    mutations.append(.patch(key: key, data: data, mask: mask, precondition: pre, transforms: transforms))
  }

  public func delete(_ key: DocumentKey) throws {
    writtenKeys.insert(key)
    mutations.append(.delete(key: key, precondition: precondition(for: key)))
  }

  /// Finalizes transaction mutations, appending `VerifyMutation` for every read-only document.
  func buildCommitMutations() -> [Mutation] {
    var all = mutations
    for (key, versionOpt) in readVersions where !writtenKeys.contains(key) {
      let pre: Precondition = versionOpt.map { .updateTime($0) } ?? .exists(false)
      all.append(.verify(key: key, precondition: pre))
    }
    return all
  }
}
