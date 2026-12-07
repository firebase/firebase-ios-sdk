// Cross-SDK provenance:
//   C++:     Firestore/core/src/remote/watch_change_aggregator.{h,cc}, target_state.{h,cc}
//   Android: firebase-firestore/.../remote/WatchChangeAggregator.java, TargetState.java
//   Web:     packages/firestore/src/remote/watch_change.ts
// Swift divergence: `QueryPurpose` is modeled directly alongside actor-isolated closure providers
// used inside `FirestoreClient`.

import Dispatch
import Foundation
import os

/// Snapshot of a Watch existence-filter mismatch reported to internal testing hooks.
public struct ExistenceFilterMismatchInfo: Sendable {
  public let localCacheCount: Int32
  public let existenceFilterCount: Int32
  public let projectID: String
  public let databaseID: String
  public let bloomFilter: BloomFilter?
  public let bloomFilterApplied: Bool

  public init(localCacheCount: Int32,
              existenceFilterCount: Int32,
              projectID: String,
              databaseID: String,
              bloomFilter: BloomFilter?,
              bloomFilterApplied: Bool) {
    self.localCacheCount = localCacheCount
    self.existenceFilterCount = existenceFilterCount
    self.projectID = projectID
    self.databaseID = databaseID
    self.bloomFilter = bloomFilter
    self.bloomFilterApplied = bloomFilterApplied
  }
}

private struct ExistenceFilterHookRegistryState: Sendable {
  var nextToken: UInt64 = 1
  var observers: [UInt64: @Sendable (ExistenceFilterMismatchInfo) -> Void] = [:]
}

private protocol ExistenceFilterHookStorage: Sendable {
  func addObserver(_ observer: @escaping @Sendable (ExistenceFilterMismatchInfo) -> Void) -> UInt64
  func removeObserver(_ token: UInt64)
  func snapshotObservers() -> [@Sendable (ExistenceFilterMismatchInfo) -> Void]
}

@available(iOS 16.0, macOS 13.0, tvOS 16.0, watchOS 9.0, *)
private final class UnfairLockExistenceFilterHookStorage: ExistenceFilterHookStorage, Sendable {
  private let lock = OSAllocatedUnfairLock(initialState: ExistenceFilterHookRegistryState())

  func addObserver(_ observer: @escaping @Sendable (ExistenceFilterMismatchInfo) -> Void)
    -> UInt64 {
    lock.withLock { state in
      let token = state.nextToken
      state.nextToken &+= 1
      state.observers[token] = observer
      return token
    }
  }

  func removeObserver(_ token: UInt64) {
    lock.withLock { state in
      _ = state.observers.removeValue(forKey: token)
    }
  }

  func snapshotObservers() -> [@Sendable (ExistenceFilterMismatchInfo) -> Void] {
    lock.withLock { state in
      state.observers.isEmpty ? [] : Array(state.observers.values)
    }
  }
}

private actor ActorExistenceFilterHookStorage {
  private var state = ExistenceFilterHookRegistryState()

  func addObserver(_ observer: @escaping @Sendable (ExistenceFilterMismatchInfo) -> Void)
    -> UInt64 {
    let token = state.nextToken
    state.nextToken &+= 1
    state.observers[token] = observer
    return token
  }

  func removeObserver(_ token: UInt64) {
    state.observers.removeValue(forKey: token)
  }

  func snapshotObservers() -> [@Sendable (ExistenceFilterMismatchInfo) -> Void] {
    state.observers.isEmpty ? [] : Array(state.observers.values)
  }
}

private final class LegacyExistenceFilterHookStorage: ExistenceFilterHookStorage, Sendable {
  private let storage = ActorExistenceFilterHookStorage()

  func addObserver(_ observer: @escaping @Sendable (ExistenceFilterMismatchInfo) -> Void)
    -> UInt64 {
    let sem = DispatchSemaphore(value: 0)
    // SAFETY: Written once by the detached task before signaling `sem`, and read only after `sem.wait()` returns.
    nonisolated(unsafe) var token: UInt64 = 0
    Task.detached { [storage] in
      token = await storage.addObserver(observer)
      sem.signal()
    }
    sem.wait()
    return token
  }

  func removeObserver(_ token: UInt64) {
    let sem = DispatchSemaphore(value: 0)
    Task.detached { [storage] in
      await storage.removeObserver(token)
      sem.signal()
    }
    sem.wait()
  }

  func snapshotObservers() -> [@Sendable (ExistenceFilterMismatchInfo) -> Void] {
    let sem = DispatchSemaphore(value: 0)
    // SAFETY: Written once by the detached task before signaling `sem`, and read only after `sem.wait()` returns.
    nonisolated(unsafe) var snapshot: [@Sendable (ExistenceFilterMismatchInfo) -> Void] = []
    Task.detached { [storage] in
      snapshot = await storage.snapshotObservers()
      sem.signal()
    }
    sem.wait()
    return snapshot
  }
}

private func makeExistenceFilterHookStorage() -> any ExistenceFilterHookStorage {
  if #available(iOS 16.0, macOS 13.0, tvOS 16.0, watchOS 9.0, *) {
    return UnfairLockExistenceFilterHookStorage()
  }
  return LegacyExistenceFilterHookStorage()
}

/// Process-wide testing hook registry mirroring C++ `util::TestingHooks` for existence filter
/// tests.
public final class ExistenceFilterTestingHooks: Sendable {
  public static let shared = ExistenceFilterTestingHooks()
  private let storage: any ExistenceFilterHookStorage = makeExistenceFilterHookStorage()

  public func addObserver(_ observer: @escaping @Sendable (ExistenceFilterMismatchInfo) -> Void)
    -> UInt64 {
    storage.addObserver(observer)
  }

  public func removeObserver(_ token: UInt64) {
    storage.removeObserver(token)
  }

  func notify(_ info: ExistenceFilterMismatchInfo) {
    let snapshot = storage.snapshotObservers()
    for cb in snapshot {
      cb(info)
    }
  }
}

/// Mirrors `local/query_purpose.h` (`QueryPurpose`).
enum QueryPurpose: Sendable, Equatable {
  case listen
  case existenceFilterMismatch
  case existenceFilterMismatchBloom
  case limboResolution
}

/// Per-target Watch stream state machine (mirrors `remote/target_state.cc`).
struct TargetState {
  var outstandingResponses: Int = 0
  var documentChanges: [DocumentKey: DocumentChange.ChangeType] = [:]
  var resumeToken: Data = .init()
  var current: Bool = false
  var hasPendingChanges: Bool = false

  var isPending: Bool { outstandingResponses != 0 }

  mutating func recordPendingTargetRequest() {
    outstandingResponses += 1
  }

  mutating func recordTargetResponse() {
    outstandingResponses -= 1
  }

  mutating func updateResumeToken(_ token: Data) {
    if !token.isEmpty {
      hasPendingChanges = true
      resumeToken = token
    }
  }

  mutating func markCurrent() {
    hasPendingChanges = true
    current = true
  }

  mutating func addDocumentChange(_ key: DocumentKey, type: DocumentChange.ChangeType) {
    hasPendingChanges = true
    documentChanges[key] = type
  }

  mutating func removeDocumentChange(_ key: DocumentKey) {
    hasPendingChanges = true
    documentChanges.removeValue(forKey: key)
  }

  mutating func clearPendingChanges() {
    hasPendingChanges = false
    documentChanges.removeAll()
  }

  func toTargetChange() -> TargetChange {
    var added: Set<DocumentKey> = []
    var modified: Set<DocumentKey> = []
    var removed: Set<DocumentKey> = []
    for (k, t) in documentChanges {
      switch t {
      case .added: added.insert(k)
      case .modified: modified.insert(k)
      case .removed: removed.insert(k)
      case .metadata: break
      }
    }
    return TargetChange(
      resumeToken: resumeToken,
      current: current,
      addedDocuments: added,
      modifiedDocuments: modified,
      removedDocuments: removed
    )
  }
}

/// Aggregates streaming `WatchChange` messages into atomic `RemoteEvent` snapshots
/// (mirrors `remote/watch_change_aggregator.cc` 1:1).
final class WatchChangeAggregator {
  private var targetStates: [Int32: TargetState] = [:]
  private var pendingDocumentUpdates: [DocumentKey: MutableDocument] = [:]
  private var pendingDocumentTargetMappings: [DocumentKey: Set<Int32>] = [:]
  private var pendingTargetResets: [Int32: QueryPurpose] = [:]

  func recordPendingTargetRequest(_ targetID: Int32) {
    var state = targetStates[targetID] ?? TargetState()
    state.recordPendingTargetRequest()
    targetStates[targetID] = state
  }

  func removeTarget(_ targetID: Int32) {
    targetStates.removeValue(forKey: targetID)
  }

  func pendingTargetResetsSnapshot() -> [Int32: QueryPurpose] {
    pendingTargetResets
  }

  func reset() {
    targetStates.removeAll()
    pendingDocumentUpdates.removeAll()
    pendingDocumentTargetMappings.removeAll()
    pendingTargetResets.removeAll()
  }

  private func isActiveTarget(_ targetID: Int32,
                              targetDataProvider: (Int32) -> TargetData?) -> Bool {
    targetDataForActiveTarget(targetID, targetDataProvider: targetDataProvider) != nil
  }

  private func targetDataForActiveTarget(_ targetID: Int32,
                                         targetDataProvider: (Int32) -> TargetData?)
    -> TargetData? {
    // INVARIANT: A target with unacknowledged ADD/REMOVE requests (`isPending`) must ignore
    // incoming Watch updates until the server's matching `TargetChange.add`/`remove` arrives,
    // preventing stale responses from an earlier Listen incarnation from corrupting state.
    if let state = targetStates[targetID], state.isPending {
      return nil
    }
    return targetDataProvider(targetID)
  }

  func handleDocumentChange(updatedTargets: [Int32],
                            removedTargets: [Int32],
                            key: DocumentKey,
                            document: MutableDocument?,
                            targetDataProvider: (Int32) -> TargetData?,
                            hasRemoteKey: (Int32, DocumentKey) -> Bool) {
    for tid in updatedTargets {
      if let doc = document, doc.isFoundDocument {
        addDocumentToTarget(
          tid,
          document: doc,
          targetDataProvider: targetDataProvider,
          hasRemoteKey: hasRemoteKey
        )
      } else {
        removeDocumentFromTarget(
          tid,
          key: key,
          updatedDocument: document,
          targetDataProvider: targetDataProvider,
          hasRemoteKey: hasRemoteKey
        )
      }
    }
    for tid in removedTargets {
      removeDocumentFromTarget(
        tid,
        key: key,
        updatedDocument: document,
        targetDataProvider: targetDataProvider,
        hasRemoteKey: hasRemoteKey
      )
    }
  }

  func handleTargetChange(type: WatchTargetChangeType,
                          targetIDs: [Int32],
                          resumeToken: Data,
                          targetDataProvider: (Int32) -> TargetData?,
                          remoteKeysProvider: (Int32) -> Set<DocumentKey>) {
    let affected: [Int32]
    if !targetIDs.isEmpty {
      affected = targetIDs
    } else {
      affected = targetStates.keys.filter {
        isActiveTarget($0, targetDataProvider: targetDataProvider)
      }
    }

    for tid in affected {
      var state = targetStates[tid] ?? TargetState()
      switch type {
      case .noChange:
        if isActiveTarget(tid, targetDataProvider: targetDataProvider) {
          state.updateResumeToken(resumeToken)
          targetStates[tid] = state
        }
      case .add:
        state.recordTargetResponse()
        if !state.isPending {
          state.clearPendingChanges()
        }
        state.updateResumeToken(resumeToken)
        targetStates[tid] = state
      case .remove:
        state.recordTargetResponse()
        if !state.isPending {
          targetStates.removeValue(forKey: tid)
        } else {
          targetStates[tid] = state
        }
      case .current:
        if isActiveTarget(tid, targetDataProvider: targetDataProvider) {
          state.markCurrent()
          state.updateResumeToken(resumeToken)
          targetStates[tid] = state
        }
      case .reset:
        if isActiveTarget(tid, targetDataProvider: targetDataProvider) {
          resetTarget(
            tid,
            targetDataProvider: targetDataProvider,
            remoteKeysProvider: remoteKeysProvider
          )
          var resetState = targetStates[tid] ?? TargetState()
          resetState.updateResumeToken(resumeToken)
          targetStates[tid] = resetState
        }
      }
    }
  }

  func handleExistenceFilter(targetID: Int32,
                             expectedCount: Int32,
                             bloomFilter: BloomFilter?,
                             serializer: FirestoreSerializer,
                             targetDataProvider: (Int32) -> TargetData?,
                             hasRemoteKey: (Int32, DocumentKey) -> Bool,
                             remoteKeyCount: (Int32) -> Int,
                             remoteKeysProvider: (Int32) -> Set<DocumentKey>) {
    guard let td = targetDataForActiveTarget(targetID, targetDataProvider: targetDataProvider)
    else {
      return
    }
    // INVARIANT: For single-document targets, `expectedCount == 0` proves the document does not
    // exist on the server; emit a synthetic `noDocument` at version `.zero` so `LocalStore`
    // evicts any stale cached copy without advancing the document's version.
    if td.target.isDocumentQuery {
      if expectedCount == 0 {
        let key = DocumentKey(path: td.target.path)
        removeDocumentFromTarget(
          targetID,
          key: key,
          updatedDocument: MutableDocument(key: key, state: .noDocument, version: .zero),
          targetDataProvider: targetDataProvider,
          hasRemoteKey: hasRemoteKey
        )
      }
      return
    }

    let currentSize = getCurrentDocumentCountForTarget(
      targetID,
      remoteKeyCount: remoteKeyCount
    )
    if Int32(currentSize) != expectedCount {
      // INVARIANT: A BloomFilter has zero false negatives, so any locally cached key missing from
      // `bloomFilter` is guaranteed removed on the server. Only if removing those keys brings
      // the local count to exact parity with `expectedCount` do we avoid a full target reset;
      // otherwise a false positive hid a deletion and we must reset with
      // `.existenceFilterMismatchBloom`.
      var bloomSuccess = false
      if let bloomFilter {
        let existingKeys = remoteKeysProvider(targetID)
        var removalCount = 0
        for key in existingKeys {
          if !bloomFilter.mightContain(serializer.encodeKey(key)) {
            removeDocumentFromTarget(
              targetID,
              key: key,
              updatedDocument: nil,
              targetDataProvider: targetDataProvider,
              hasRemoteKey: hasRemoteKey
            )
            removalCount += 1
          }
        }
        bloomSuccess = (expectedCount == Int32(currentSize - removalCount))
      }

      if !bloomSuccess {
        resetTarget(
          targetID,
          targetDataProvider: targetDataProvider,
          remoteKeysProvider: remoteKeysProvider
        )
        pendingTargetResets[targetID] = (bloomFilter != nil)
          ? .existenceFilterMismatchBloom
          : .existenceFilterMismatch
      }

      ExistenceFilterTestingHooks.shared.notify(
        ExistenceFilterMismatchInfo(
          localCacheCount: Int32(currentSize),
          existenceFilterCount: expectedCount,
          projectID: serializer.databaseID.projectID,
          databaseID: serializer.databaseID.databaseID,
          bloomFilter: bloomFilter,
          bloomFilterApplied: bloomSuccess
        )
      )
    }
  }

  func createRemoteEvent(snapshotVersion: SnapshotVersion,
                         targetDataProvider: (Int32) -> TargetData?,
                         isLimboTarget: (Int32) -> Bool,
                         hasRemoteKey: (Int32, DocumentKey) -> Bool) -> RemoteEvent {
    var targetChanges: [Int32: TargetChange] = [:]

    let targetIDs = Array(targetStates.keys)
    for tid in targetIDs {
      guard let state = targetStates[tid],
            let td = targetDataForActiveTarget(tid, targetDataProvider: targetDataProvider)
      else { continue }

      // INVARIANT: Once a single-document target becomes `current` without delivering the
      // document (and without it already in `remoteKeys`), synthesize a `noDocument` at
      // `snapshotVersion` to resolve limbo or missing-document listeners deterministically.
      if state.current && td.target.isDocumentQuery {
        let key = DocumentKey(path: td.target.path)
        if pendingDocumentUpdates[key] == nil && !hasRemoteKey(tid, key) {
          removeDocumentFromTarget(
            tid,
            key: key,
            updatedDocument: MutableDocument(
              key: key,
              state: .noDocument,
              version: snapshotVersion
            ),
            targetDataProvider: targetDataProvider,
            hasRemoteKey: hasRemoteKey
          )
        }
      }

      if var updatedState = targetStates[tid], updatedState.hasPendingChanges {
        targetChanges[tid] = updatedState.toTargetChange()
        updatedState.clearPendingChanges()
        targetStates[tid] = updatedState
      }
    }

    var resolvedLimboDocuments: Set<DocumentKey> = []
    for (key, targetIDSet) in pendingDocumentTargetMappings {
      var isOnlyLimbo = true
      for tid in targetIDSet {
        if targetDataForActiveTarget(tid, targetDataProvider: targetDataProvider) != nil,
           !isLimboTarget(tid) {
          isOnlyLimbo = false
          break
        }
      }
      if isOnlyLimbo {
        resolvedLimboDocuments.insert(key)
      }
    }

    let event = RemoteEvent(
      snapshotVersion: snapshotVersion,
      targetChanges: targetChanges,
      targetMismatches: Set(pendingTargetResets.keys),
      targetMismatchPurposes: pendingTargetResets,
      documentUpdates: pendingDocumentUpdates,
      resolvedLimboDocuments: resolvedLimboDocuments
    )
    pendingDocumentUpdates.removeAll()
    pendingDocumentTargetMappings.removeAll()
    pendingTargetResets.removeAll()
    return event
  }

  // MARK: - Private Helpers

  private func addDocumentToTarget(_ targetID: Int32,
                                   document: MutableDocument,
                                   targetDataProvider: (Int32) -> TargetData?,
                                   hasRemoteKey: (Int32, DocumentKey) -> Bool) {
    guard isActiveTarget(targetID, targetDataProvider: targetDataProvider) else { return }
    let changeType: DocumentChange.ChangeType =
      hasRemoteKey(targetID, document.key) ? .modified : .added
    var state = targetStates[targetID] ?? TargetState()
    state.addDocumentChange(document.key, type: changeType)
    targetStates[targetID] = state

    pendingDocumentUpdates[document.key] = document
    pendingDocumentTargetMappings[document.key, default: []].insert(targetID)
  }

  private func removeDocumentFromTarget(_ targetID: Int32,
                                        key: DocumentKey,
                                        updatedDocument: MutableDocument?,
                                        targetDataProvider: (Int32) -> TargetData?,
                                        hasRemoteKey: (Int32, DocumentKey) -> Bool) {
    guard isActiveTarget(targetID, targetDataProvider: targetDataProvider) else { return }
    var state = targetStates[targetID] ?? TargetState()
    if hasRemoteKey(targetID, key) {
      state.addDocumentChange(key, type: .removed)
    } else {
      state.removeDocumentChange(key)
    }
    targetStates[targetID] = state
    pendingDocumentTargetMappings[key, default: []].insert(targetID)
    if let updatedDocument {
      pendingDocumentUpdates[key] = updatedDocument
    }
  }

  private func getCurrentDocumentCountForTarget(_ targetID: Int32,
                                                remoteKeyCount: (Int32) -> Int) -> Int {
    let state = targetStates[targetID] ?? TargetState()
    let tc = state.toTargetChange()
    return remoteKeyCount(targetID) + tc.addedDocuments.count - tc.removedDocuments.count
  }

  private func resetTarget(_ targetID: Int32,
                           targetDataProvider: (Int32) -> TargetData?,
                           remoteKeysProvider: (Int32) -> Set<DocumentKey>) {
    guard isActiveTarget(targetID, targetDataProvider: targetDataProvider) else {
      targetStates[targetID] = TargetState()
      return
    }
    var state = TargetState()
    let existingKeys = remoteKeysProvider(targetID)
    for key in existingKeys {
      state.addDocumentChange(key, type: .removed)
      pendingDocumentTargetMappings[key, default: []].insert(targetID)
    }
    targetStates[targetID] = state
  }
}
