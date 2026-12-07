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
//   C++:     Firestore/core/src/core/view.{h,cc}
//   Android: firebase-firestore/.../core/View.java
//   Web:     packages/firestore/src/core/view.ts
// Swift divergence: synchronous class owned strictly inside `FirestoreClient`'s serial actor.

import Foundation

public enum OnlineState: Sendable, Equatable {
  case unknown
  case online
  case offline
}

public enum ListenSource: Sendable, Equatable {
  case `default`
  case cache
}

/// Mirrors `remote/remote_event.h`'s `TargetChange`.
struct TargetChange: Sendable, Equatable {
  let resumeToken: Data
  let current: Bool
  let addedDocuments: Set<DocumentKey>
  let modifiedDocuments: Set<DocumentKey>
  let removedDocuments: Set<DocumentKey>

  init(resumeToken: Data = Data(),
       current: Bool = false,
       addedDocuments: Set<DocumentKey> = [],
       modifiedDocuments: Set<DocumentKey> = [],
       removedDocuments: Set<DocumentKey> = []) {
    self.resumeToken = resumeToken
    self.current = current
    self.addedDocuments = addedDocuments
    self.modifiedDocuments = modifiedDocuments
    self.removedDocuments = removedDocuments
  }
}

/// Mirrors `firebase-ios-sdk/Firestore/core/src/core/view.cc` 1:1:
/// Computes ordered query snapshots, `DocumentChange` deltas, `isFromCache`, `hasPendingWrites`,
/// `syncStateChanged`, `hasCachedResults`, and limbo document transitions.
final class View {
  enum SyncState: Equatable {
    case none
    case local
    case synced
  }

  struct DocumentChanges {
    var documents: [MutableDocument]
    var documentsByKey: [DocumentKey: MutableDocument]
    var changesByKey: [DocumentKey: DocumentChange]
    var mutatedKeys: Set<DocumentKey>
    var needsRefill: Bool
  }

  struct ApplyResult {
    let snapshot: ViewSnapshot?
    let limboChanges: [(key: DocumentKey, isAdded: Bool)]
  }

  let query: Query
  private(set) var syncState: SyncState = .none
  private(set) var current: Bool = false
  private(set) var documents: [MutableDocument] = []
  private(set) var documentsByKey: [DocumentKey: MutableDocument] = [:]
  private(set) var syncedDocuments: Set<DocumentKey>
  private(set) var limboDocuments: Set<DocumentKey> = []
  private var limboTrackingSynced: Bool = false
  private(set) var mutatedKeys: Set<DocumentKey> = []

  init(query: Query, remoteDocuments: Set<DocumentKey>) {
    self.query = query
    syncedDocuments = remoteDocuments
  }

  /// Hydrates `syncedDocuments` when a cache-only view upgrades to a server-backed target.
  func hydrateSyncedDocuments(_ remoteDocuments: Set<DocumentKey>) {
    syncedDocuments = remoteDocuments
    limboTrackingSynced = false
  }

  /// Resets remote sync and limbo tracking when the last server-backed listener detaches while
  /// cache-only listeners remain attached to this view.
  func detachFromRemoteStore() {
    current = false
    syncedDocuments.removeAll()
    limboDocuments.removeAll()
    limboTrackingSynced = false
    if syncState == .synced {
      syncState = .local
    }
  }

  func computeDocumentChanges(_ docChanges: [DocumentKey: MutableDocument],
                              previousChanges: DocumentChanges? = nil) -> DocumentChanges {
    var changesByKey = previousChanges?.changesByKey ?? [:]
    var nextByKey = previousChanges?.documentsByKey ?? documentsByKey
    let oldSorted = previousChanges?.documents ?? documents
    let oldMutatedKeys = mutatedKeys
    var newMutatedKeys = previousChanges?.mutatedKeys ?? mutatedKeys
    var needsRefill = false

    let lastDocInLimit: MutableDocument?
    let firstDocInLimit: MutableDocument?
    if let limit = query.limit, oldSorted.count == limit {
      lastDocInLimit = (query.limitType == .first) ? oldSorted.last : nil
      firstDocInLimit = (query.limitType == .last) ? oldSorted.first : nil
    } else {
      lastDocInLimit = nil
      firstDocInLimit = nil
    }

    var appliedDelta: [(oldDoc: MutableDocument?, newDoc: MutableDocument?)] = []
    let canTrackIncremental = (previousChanges == nil && docChanges.count < 16 && oldSorted
      .count >= 32)
    if canTrackIncremental {
      appliedDelta.reserveCapacity(docChanges.count)
    }
    var anyApplied = false

    for (key, candidateDoc) in docChanges {
      let oldDoc = nextByKey[key]
      let newDoc: MutableDocument? =
        (candidateDoc.isFoundDocument && query.matches(candidateDoc)) ? candidateDoc : nil

      let changeApplied = recordDocumentChange(
        key: key,
        oldDoc: oldDoc,
        newDoc: newDoc,
        oldMutatedKeys: oldMutatedKeys,
        lastDocInLimit: lastDocInLimit,
        firstDocInLimit: firstDocInLimit,
        changesByKey: &changesByKey,
        needsRefill: &needsRefill
      )

      if changeApplied {
        anyApplied = true
        if canTrackIncremental {
          appliedDelta.append((oldDoc: oldDoc, newDoc: newDoc))
        }
        if let newDoc {
          nextByKey[key] = newDoc
          if newDoc.hasLocalMutations {
            newMutatedKeys.insert(key)
          } else {
            newMutatedKeys.remove(key)
          }
        } else {
          nextByKey.removeValue(forKey: key)
          newMutatedKeys.remove(key)
        }
      }
    }

    var sorted: [MutableDocument]
    if !anyApplied && previousChanges == nil {
      sorted = oldSorted
    } else if canTrackIncremental {
      sorted = applyIncrementalSortDelta(appliedDelta, to: oldSorted)
    } else {
      sorted = Array(nextByKey.values)
      sorted.sort { query.compare($0, $1) == .ascending }
    }

    trimLimitOverflow(
      sorted: &sorted,
      nextByKey: &nextByKey,
      newMutatedKeys: &newMutatedKeys,
      changesByKey: &changesByKey
    )

    return DocumentChanges(
      documents: sorted,
      documentsByKey: nextByKey,
      changesByKey: changesByKey,
      mutatedKeys: newMutatedKeys,
      needsRefill: needsRefill
    )
  }

  private func recordDocumentChange(key: DocumentKey,
                                    oldDoc: MutableDocument?,
                                    newDoc: MutableDocument?,
                                    oldMutatedKeys: Set<DocumentKey>,
                                    lastDocInLimit: MutableDocument?,
                                    firstDocInLimit: MutableDocument?,
                                    changesByKey: inout [DocumentKey: DocumentChange],
                                    needsRefill: inout Bool) -> Bool {
    let oldDocHadPendingMutations = (oldDoc != nil && oldMutatedKeys.contains(key))
    // Mirrors view.cc:193-198: Only consider committed mutations for documents
    // that were mutated during the lifetime of the view.
    let newDocHasPendingMutations: Bool
    if let nd = newDoc {
      newDocHasPendingMutations =
        nd.hasLocalMutations || (oldMutatedKeys.contains(key) && nd.hasCommittedMutations)
    } else {
      newDocHasPendingMutations = false
    }

    if let oldDoc, let newDoc {
      if oldDoc.data != newDoc.data {
        guard !shouldWaitForSyncedDocument(newDoc: newDoc, oldDoc: oldDoc) else {
          return false
        }
        addChange(&changesByKey, type: .modified, doc: newDoc)
        if let last = lastDocInLimit, query.compare(newDoc, last) == .descending {
          needsRefill = true
        }
        if let first = firstDocInLimit, query.compare(newDoc, first) == .ascending {
          needsRefill = true
        }
        return true
      }
      if oldDocHadPendingMutations != newDocHasPendingMutations {
        addChange(&changesByKey, type: .metadata, doc: newDoc)
        return true
      }
      return false
    }
    if oldDoc == nil, let newDoc {
      addChange(&changesByKey, type: .added, doc: newDoc)
      return true
    }
    if let oldDoc, newDoc == nil {
      addChange(&changesByKey, type: .removed, doc: oldDoc)
      if lastDocInLimit != nil || firstDocInLimit != nil {
        needsRefill = true
      }
      return true
    }
    return false
  }

  private func applyIncrementalSortDelta(_ appliedDelta: [
    (oldDoc: MutableDocument?, newDoc: MutableDocument?)
  ],
  to oldSorted: [MutableDocument]) -> [MutableDocument] {
    var sorted = oldSorted
    for delta in appliedDelta {
      switch (delta.oldDoc, delta.newDoc) {
      case let (old?, new?):
        if let oldIdx = exactIndex(of: old, in: sorted) {
          if query.compare(old, new) == .same {
            sorted[oldIdx] = new
          } else {
            sorted.remove(at: oldIdx)
            let insIdx = lowerBound(of: new, in: sorted)
            sorted.insert(new, at: insIdx)
          }
        } else {
          let insIdx = lowerBound(of: new, in: sorted)
          sorted.insert(new, at: insIdx)
        }
      case (nil, let new?):
        let insIdx = lowerBound(of: new, in: sorted)
        sorted.insert(new, at: insIdx)
      case (let old?, nil):
        if let oldIdx = exactIndex(of: old, in: sorted) {
          sorted.remove(at: oldIdx)
        }
      case (nil, nil):
        break
      }
    }
    return sorted
  }

  /// Drops documents outside `limitToFirst` / `limitToLast` bounds (view.cc:291-306).
  private func trimLimitOverflow(sorted: inout [MutableDocument],
                                 nextByKey: inout [DocumentKey: MutableDocument],
                                 newMutatedKeys: inout Set<DocumentKey>,
                                 changesByKey: inout [DocumentKey: DocumentChange]) {
    guard let limit = query.limit, sorted.count > limit else { return }
    let overflowCount = sorted.count - limit
    let dropped: ArraySlice<MutableDocument>
    if query.limitType == .first {
      dropped = sorted[(sorted.count - overflowCount)...]
      sorted = Array(sorted.prefix(limit))
    } else {
      dropped = sorted[..<overflowCount]
      sorted = Array(sorted.suffix(limit))
    }
    for oldDoc in dropped {
      nextByKey.removeValue(forKey: oldDoc.key)
      newMutatedKeys.remove(oldDoc.key)
      addChange(&changesByKey, type: .removed, doc: oldDoc)
    }
  }

  func applyChanges(_ docChanges: DocumentChanges,
                    targetChange: TargetChange? = nil,
                    targetIsPendingReset: Bool = false) -> ApplyResult {
    let oldDocs = documents
    let oldByKey = documentsByKey
    documents = docChanges.documents
    documentsByKey = docChanges.documentsByKey
    mutatedKeys = docChanges.mutatedKeys

    let changes = computeSequentialDocumentChanges(
      rawChanges: docChanges.changesByKey.values,
      oldDocs: oldDocs,
      oldByKey: oldByKey
    )

    applyTargetChange(targetChange)
    if targetIsPendingReset || !current {
      limboTrackingSynced = false
    }
    let limboChanges =
      targetIsPendingReset
        ? []
        : updateLimboDocuments(
          changedKeys: docChanges.changesByKey.keys,
          targetChange: targetChange
        )

    let synced = limboDocuments.isEmpty && current && !targetIsPendingReset
    let newSyncState: SyncState = synced ? .synced : .local
    let syncStateChanged = (newSyncState != syncState)
    syncState = newSyncState

    if changes.isEmpty && !syncStateChanged {
      return ApplyResult(snapshot: nil, limboChanges: limboChanges)
    }

    let hasCachedResults = targetChange.map { !$0.resumeToken.isEmpty } ?? false
    let snapshot = ViewSnapshot(
      query: query,
      documents: documents,
      documentChanges: changes,
      isFromCache: newSyncState == .local,
      hasPendingWrites: !mutatedKeys.isEmpty,
      syncStateChanged: syncStateChanged,
      hasCachedResults: hasCachedResults,
      mutatedKeys: mutatedKeys
    )
    return ApplyResult(snapshot: snapshot, limboChanges: limboChanges)
  }

  /// Computes incremental `oldIndex` and `newIndex` relative to applying each sorted change in
  /// sequence onto `oldDocs`, mirroring `GenerateChangesFromSnapshot`
  /// (`api/query_snapshot.h:91-124`).
  private func computeSequentialDocumentChanges(rawChanges: Dictionary<DocumentKey, DocumentChange>
    .Values,
    oldDocs: [MutableDocument],
    oldByKey: [DocumentKey: MutableDocument])
    -> [DocumentChange] {
    guard !rawChanges.isEmpty else { return [] }
    var sortedRaw = Array(rawChanges)
    if sortedRaw.count > 1 {
      sortedRaw.sort { lhs, rhs in
        let p1 = Self.changeTypePosition(lhs.type)
        let p2 = Self.changeTypePosition(rhs.type)
        if p1 != p2 { return p1 < p2 }
        return query.compare(lhs.document, rhs.document) == .ascending
      }
    }

    var indexTracker = oldDocs
    var changes: [DocumentChange] = []
    changes.reserveCapacity(sortedRaw.count)

    for ch in sortedRaw {
      let key = ch.document.key
      switch ch.type {
      case .removed:
        let lookupDoc = oldByKey[key] ?? ch.document
        let oldIdx =
          exactIndex(of: lookupDoc, in: indexTracker)
            ?? indexTracker.firstIndex(where: { $0.key == key })
        if let oldIdx {
          indexTracker.remove(at: oldIdx)
        }
        changes.append(DocumentChange(
          type: .removed,
          document: ch.document,
          oldIndex: oldIdx,
          newIndex: nil
        ))
      case .added:
        let newIdx = lowerBound(of: ch.document, in: indexTracker)
        indexTracker.insert(ch.document, at: newIdx)
        changes.append(DocumentChange(
          type: .added,
          document: ch.document,
          oldIndex: nil,
          newIndex: newIdx
        ))
      case .modified, .metadata:
        let lookupDoc = oldByKey[key] ?? ch.document
        let oldIdx =
          exactIndex(of: lookupDoc, in: indexTracker)
            ?? indexTracker.firstIndex(where: { $0.key == key })
        if let oldIdx {
          indexTracker.remove(at: oldIdx)
        }
        let newIdx = lowerBound(of: ch.document, in: indexTracker)
        indexTracker.insert(ch.document, at: newIdx)
        changes.append(DocumentChange(
          type: ch.type,
          document: ch.document,
          oldIndex: oldIdx,
          newIndex: newIdx
        ))
      }
    }
    return changes
  }

  func applyOnlineStateChange(_ onlineState: OnlineState) -> ApplyResult {
    if current && onlineState == .offline {
      current = false
      let empty = DocumentChanges(
        documents: documents,
        documentsByKey: documentsByKey,
        changesByKey: [:],
        mutatedKeys: mutatedKeys,
        needsRefill: false
      )
      return applyChanges(empty, targetChange: nil, targetIsPendingReset: false)
    }
    return ApplyResult(snapshot: nil, limboChanges: [])
  }

  func currentSnapshot(hasCachedResults: Bool = false) -> ViewSnapshot {
    ViewSnapshot(
      query: query,
      documents: documents,
      documentChanges: documents.enumerated().map {
        DocumentChange(type: .added, document: $0.element, oldIndex: nil, newIndex: $0.offset)
      },
      isFromCache: syncState != .synced,
      hasPendingWrites: !mutatedKeys.isEmpty,
      syncStateChanged: true,
      hasCachedResults: hasCachedResults,
      mutatedKeys: mutatedKeys
    )
  }

  // MARK: - Private Helpers (mirrors view.cc)

  private func shouldWaitForSyncedDocument(newDoc: MutableDocument,
                                           oldDoc: MutableDocument) -> Bool {
    oldDoc.hasLocalMutations && newDoc.hasCommittedMutations && !newDoc.hasLocalMutations
  }

  private func applyTargetChange(_ targetChange: TargetChange?) {
    guard let tc = targetChange else { return }
    syncedDocuments.formUnion(tc.addedDocuments)
    syncedDocuments.subtract(tc.removedDocuments)
    current = tc.current
  }

  private func shouldBeInLimbo(_ key: DocumentKey) -> Bool {
    if syncedDocuments.contains(key) { return false }
    guard let doc = documentsByKey[key] else { return false }
    if doc.hasLocalMutations { return false }
    return true
  }

  private func lowerBound(of target: MutableDocument, in sorted: [MutableDocument]) -> Int {
    var low = 0
    var high = sorted.count
    while low < high {
      let mid = low + ((high - low) >> 1)
      if query.compare(sorted[mid], target) == .ascending {
        low = mid + 1
      } else {
        high = mid
      }
    }
    return low
  }

  private func exactIndex(of target: MutableDocument, in sorted: [MutableDocument]) -> Int? {
    let idx = lowerBound(of: target, in: sorted)
    if idx < sorted.count, sorted[idx].key == target.key {
      return idx
    }
    return nil
  }

  private func updateLimboDocuments(changedKeys: Dictionary<DocumentKey, DocumentChange>.Keys,
                                    targetChange: TargetChange?) -> [(
    key: DocumentKey,
    isAdded: Bool
  )] {
    guard current else {
      limboTrackingSynced = false
      return []
    }
    if limboTrackingSynced {
      var removed: [DocumentKey] = []
      var added: [DocumentKey] = []
      var candidates: Set<DocumentKey> = limboDocuments
      for k in changedKeys {
        candidates.insert(k)
      }
      if let tc = targetChange {
        for k in tc.addedDocuments {
          candidates.insert(k)
        }
        for k in tc.removedDocuments {
          candidates.insert(k)
        }
      }
      for key in candidates {
        let wasInLimbo = limboDocuments.contains(key)
        let nowInLimbo = shouldBeInLimbo(key)
        if wasInLimbo, !nowInLimbo {
          limboDocuments.remove(key)
          removed.append(key)
        } else if !wasInLimbo, nowInLimbo {
          limboDocuments.insert(key)
          added.append(key)
        }
      }
      if removed.isEmpty, added.isEmpty { return [] }
      var changes: [(DocumentKey, Bool)] = []
      changes.reserveCapacity(removed.count + added.count)
      for key in removed.sorted() {
        changes.append((key, false))
      }
      for key in added.sorted() {
        changes.append((key, true))
      }
      return changes
    }

    let oldLimbo = limboDocuments
    var nextLimbo: Set<DocumentKey> = []
    for doc in documents {
      if shouldBeInLimbo(doc.key) {
        nextLimbo.insert(doc.key)
      }
    }
    limboDocuments = nextLimbo
    limboTrackingSynced = true

    var changes: [(DocumentKey, Bool)] = []
    for key in oldLimbo.subtracting(nextLimbo).sorted() {
      changes.append((key, false))
    }
    for key in nextLimbo.subtracting(oldLimbo).sorted() {
      changes.append((key, true))
    }
    return changes
  }

  /// Mirrors `DocumentViewChangeSet::AddChange` in `core/view_snapshot.cc:61-122`.
  private func addChange(_ changesByKey: inout [DocumentKey: DocumentChange],
                         type: DocumentChange.ChangeType,
                         doc: MutableDocument) {
    let key = doc.key
    guard let old = changesByKey[key] else {
      changesByKey[key] = DocumentChange(type: type, document: doc, oldIndex: nil, newIndex: nil)
      return
    }
    let oldType = old.type
    let merged: DocumentChange.ChangeType?
    switch (type, oldType) {
    case (.added, .removed):
      merged = .modified
    case (.removed, .added):
      merged = nil // Added then removed in same pass -> cancel out!
    case (.modified, .added):
      merged = .added
    case (.metadata, .added):
      merged = .added
    case (.metadata, .modified):
      merged = .modified
    case (.removed, _):
      merged = .removed
    default:
      merged = type
    }
    if let merged {
      changesByKey[key] = DocumentChange(type: merged, document: doc, oldIndex: nil, newIndex: nil)
    } else {
      changesByKey.removeValue(forKey: key)
    }
  }

  private static func changeTypePosition(_ type: DocumentChange.ChangeType) -> Int {
    switch type {
    case .removed: return 0
    case .added: return 1
    case .modified, .metadata: return 2
    }
  }
}
