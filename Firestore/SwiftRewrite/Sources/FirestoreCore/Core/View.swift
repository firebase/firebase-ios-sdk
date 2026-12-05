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

  init(
    resumeToken: Data = Data(),
    current: Bool = false,
    addedDocuments: Set<DocumentKey> = [],
    modifiedDocuments: Set<DocumentKey> = [],
    removedDocuments: Set<DocumentKey> = []
  ) {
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
  private(set) var mutatedKeys: Set<DocumentKey> = []

  init(query: Query, remoteDocuments: Set<DocumentKey>) {
    self.query = query
    self.syncedDocuments = remoteDocuments
  }

  func computeDocumentChanges(
    _ docChanges: [DocumentKey: MutableDocument],
    previousChanges: DocumentChanges? = nil
  ) -> DocumentChanges {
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

    for (key, candidateDoc) in docChanges {
      let oldDoc = nextByKey[key]
      let newDoc: MutableDocument? =
        (candidateDoc.isFoundDocument && query.matches(candidateDoc)) ? candidateDoc : nil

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

      var changeApplied = false
      if let oldDoc, let newDoc {
        let docsEqual = (oldDoc.data == newDoc.data)
        if !docsEqual {
          if !shouldWaitForSyncedDocument(newDoc: newDoc, oldDoc: oldDoc) {
            addChange(&changesByKey, type: .modified, doc: newDoc)
            changeApplied = true
            if let last = lastDocInLimit, query.compare(newDoc, last) == .descending {
              needsRefill = true
            }
            if let first = firstDocInLimit, query.compare(newDoc, first) == .ascending {
              needsRefill = true
            }
          }
        } else if oldDocHadPendingMutations != newDocHasPendingMutations {
          addChange(&changesByKey, type: .metadata, doc: newDoc)
          changeApplied = true
        }
      } else if oldDoc == nil, let newDoc {
        addChange(&changesByKey, type: .added, doc: newDoc)
        changeApplied = true
      } else if let oldDoc, newDoc == nil {
        addChange(&changesByKey, type: .removed, doc: oldDoc)
        changeApplied = true
        if lastDocInLimit != nil || firstDocInLimit != nil {
          needsRefill = true
        }
      }

      if changeApplied {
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

    var sorted = Array(nextByKey.values)
    sorted.sort { query.compare($0, $1) == .ascending }

    // Drop documents out to meet limitToFirst / limitToLast requirement (view.cc:291-306).
    if let limit = query.limit, sorted.count > limit {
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

    return DocumentChanges(
      documents: sorted,
      documentsByKey: nextByKey,
      changesByKey: changesByKey,
      mutatedKeys: newMutatedKeys,
      needsRefill: needsRefill
    )
  }

  func applyChanges(
    _ docChanges: DocumentChanges,
    targetChange: TargetChange? = nil,
    targetIsPendingReset: Bool = false
  ) -> ApplyResult {
    let oldDocs = documents
    documents = docChanges.documents
    documentsByKey = docChanges.documentsByKey
    mutatedKeys = docChanges.mutatedKeys

    var oldIndexByKey: [DocumentKey: Int] = [:]
    for (i, d) in oldDocs.enumerated() { oldIndexByKey[d.key] = i }
    var newIndexByKey: [DocumentKey: Int] = [:]
    for (i, d) in documents.enumerated() { newIndexByKey[d.key] = i }

    var changes: [DocumentChange] = docChanges.changesByKey.values.map { ch in
      let oldIdx = oldIndexByKey[ch.document.key]
      let newIdx = newIndexByKey[ch.document.key]
      return DocumentChange(type: ch.type, document: ch.document, oldIndex: oldIdx, newIndex: newIdx)
    }
    changes.sort { lhs, rhs in
      let p1 = Self.changeTypePosition(lhs.type)
      let p2 = Self.changeTypePosition(rhs.type)
      if p1 != p2 { return p1 < p2 }
      return query.compare(lhs.document, rhs.document) == .ascending
    }

    applyTargetChange(targetChange)
    let limboChanges = targetIsPendingReset ? [] : updateLimboDocuments()

    let synced = limboDocuments.isEmpty && current && !targetIsPendingReset
    let newSyncState: SyncState = synced ? .synced : .local
    let syncStateChanged = (newSyncState != syncState)
    syncState = newSyncState

    if changes.isEmpty && !syncStateChanged {
      return ApplyResult(snapshot: nil, limboChanges: limboChanges)
    }

    let hasCachedResults = (targetChange != nil && !(targetChange!.resumeToken.isEmpty))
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

  private func shouldWaitForSyncedDocument(newDoc: MutableDocument, oldDoc: MutableDocument) -> Bool {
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

  private func updateLimboDocuments() -> [(key: DocumentKey, isAdded: Bool)] {
    guard current else { return [] }
    let oldLimbo = limboDocuments
    var nextLimbo: Set<DocumentKey> = []
    for doc in documents {
      if shouldBeInLimbo(doc.key) {
        nextLimbo.insert(doc.key)
      }
    }
    limboDocuments = nextLimbo

    var changes: [(DocumentKey, Bool)] = []
    for key in oldLimbo.subtracting(nextLimbo).sorted() {
      changes.append((key, false))
    }
    for key in nextLimbo.subtracting(oldLimbo).sorted() {
      changes.append((key, true))
    }
    return changes
  }

  /// Mirrors `DocumentViewChangeSet::AddChange` in `core/document_view_change_set.cc`.
  private func addChange(
    _ changesByKey: inout [DocumentKey: DocumentChange],
    type: DocumentChange.ChangeType,
    doc: MutableDocument
  ) {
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
      merged = nil  // Added then removed in same pass -> cancel out!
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
