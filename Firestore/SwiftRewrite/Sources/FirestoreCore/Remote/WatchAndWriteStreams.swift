import FirestoreTransport
import Foundation

/// Mirrors `google.firestore.v1.TargetChange.TargetChangeType`.
enum WatchTargetChangeType: Int32, Sendable, Equatable {
  case noChange = 0
  case add = 1
  case remove = 2
  case current = 3
  case reset = 4
}

/// Mirrors `remote/remote_store.cc`, `remote/remote_event.cc`, `remote/target_state.cc`,
/// and `remote/online_state_tracker.cc`.
enum WatchChange: Sendable {
  case documentChange(
    updatedTargets: [Int32],
    removedTargets: [Int32],
    key: DocumentKey,
    document: MutableDocument?
  )
  case watchTargetChange(
    type: WatchTargetChangeType,
    targetIDs: [Int32],
    resumeToken: Data,
    cause: GRPCStatus?,
    readTime: SnapshotVersion
  )
  case existenceFilter(
    targetID: Int32,
    count: Int32,
    bloomFilter: BloomFilter?
  )
}

struct RemoteEvent: Sendable {
  let snapshotVersion: SnapshotVersion
  let targetChanges: [Int32: TargetChange]
  let targetMismatches: Set<Int32>
  let documentUpdates: [DocumentKey: MutableDocument]
  let resolvedLimboDocuments: Set<DocumentKey>
}

extension FirestoreSerializer {
  func decodeListenResponseBytes(_ data: Data) throws -> WatchChange? {
    var r = ProtobufReader(data)
    var decoded: WatchChange? = nil

    while let (fn, wt) = try r.nextTag() {
      switch fn {
      case 2:  // target_change (`TargetChange`)
        try r.expectWireType(wt, .lengthDelimited)
        var tc = try r.readSubmessage()
        var typeRaw: Int32 = 0
        var targetIDs: [Int32] = []
        var cause: GRPCStatus? = nil
        var resumeToken = Data()
        var readTime: SnapshotVersion = .zero
        while let (tfn, twt) = try tc.nextTag() {
          switch tfn {
          case 1:  // target_change_type
            try tc.expectWireType(twt, .varint)
            typeRaw = try tc.readInt32()
          case 2:  // target_ids (packed or unpacked)
            try tc.readRepeatedInt32(wireType: twt, into: &targetIDs)
          case 3:  // cause (`google.rpc.Status`)
            try tc.expectWireType(twt, .lengthDelimited)
            var st = try tc.readSubmessage()
            var code: Int32 = 0
            var msg = ""
            while let (sfn, swt) = try st.nextTag() {
              switch sfn {
              case 1:
                try st.expectWireType(swt, .varint)
                code = try st.readInt32()
              case 2:
                try st.expectWireType(swt, .lengthDelimited)
                msg = try st.readString()
              default:
                try st.skip(wireType: swt)
              }
            }
            if code != 0 {
              cause = GRPCStatus(code: GRPCStatusCode(rawValue: code) ?? .unknown, message: msg)
            }
          case 4:  // resume_token
            try tc.expectWireType(twt, .lengthDelimited)
            resumeToken = try tc.readBytes()
          case 6:  // read_time
            try tc.expectWireType(twt, .lengthDelimited)
            var ts = try tc.readSubmessage()
            readTime = try readTimestamp(from: &ts)
          default:
            try tc.skip(wireType: twt)
          }
        }
        if let type = WatchTargetChangeType(rawValue: typeRaw) {
          decoded = .watchTargetChange(
            type: type,
            targetIDs: targetIDs,
            resumeToken: resumeToken,
            cause: cause,
            readTime: readTime
          )
        }

      case 3:  // document_change (`DocumentChange`)
        try r.expectWireType(wt, .lengthDelimited)
        var dc = try r.readSubmessage()
        var doc: MutableDocument? = nil
        var targetIDs: [Int32] = []
        var removedTargetIDs: [Int32] = []
        while let (dfn, dwt) = try dc.nextTag() {
          switch dfn {
          case 1:  // document
            try dc.expectWireType(dwt, .lengthDelimited)
            var docSub = try dc.readSubmessage()
            doc = try readDocument(from: &docSub)
          case 5:  // target_ids
            try dc.readRepeatedInt32(wireType: dwt, into: &targetIDs)
          case 6:  // removed_target_ids
            try dc.readRepeatedInt32(wireType: dwt, into: &removedTargetIDs)
          default:
            try dc.skip(wireType: dwt)
          }
        }
        if let doc {
          decoded = .documentChange(
            updatedTargets: targetIDs,
            removedTargets: removedTargetIDs,
            key: doc.key,
            document: doc
          )
        }

      case 4:  // document_delete (`DocumentDelete`)
        try r.expectWireType(wt, .lengthDelimited)
        var dd = try r.readSubmessage()
        var name = ""
        var readTime: SnapshotVersion = .zero
        var removedTargetIDs: [Int32] = []
        while let (dfn, dwt) = try dd.nextTag() {
          switch dfn {
          case 1:
            try dd.expectWireType(dwt, .lengthDelimited)
            name = try dd.readString()
          case 4:
            try dd.expectWireType(dwt, .lengthDelimited)
            var ts = try dd.readSubmessage()
            readTime = try readTimestamp(from: &ts)
          case 6:
            try dd.readRepeatedInt32(wireType: dwt, into: &removedTargetIDs)
          default:
            try dd.skip(wireType: dwt)
          }
        }
        let key = try decodeKey(name)
        let noDoc = MutableDocument(key: key, state: .noDocument, version: readTime, readTime: readTime)
        decoded = .documentChange(
          updatedTargets: [],
          removedTargets: removedTargetIDs,
          key: key,
          document: noDoc
        )

      case 5:  // filter (`ExistenceFilter`)
        try r.expectWireType(wt, .lengthDelimited)
        var ef = try r.readSubmessage()
        var targetID: Int32 = 0
        var count: Int32 = 0
        var bloom: BloomFilter? = nil
        while let (efn, ewt) = try ef.nextTag() {
          switch efn {
          case 1:
            try ef.expectWireType(ewt, .varint)
            targetID = try ef.readInt32()
          case 2:
            try ef.expectWireType(ewt, .varint)
            count = try ef.readInt32()
          case 3:  // unchanged_names (`BloomFilter`)
            try ef.expectWireType(ewt, .lengthDelimited)
            var bf = try ef.readSubmessage()
            var bitmap = Data()
            var padding: Int32 = 0
            var hashCount: Int32 = 0
            while let (bfn, bwt) = try bf.nextTag() {
              switch bfn {
              case 1:  // bits (`BitSequence`)
                try bf.expectWireType(bwt, .lengthDelimited)
                var bs = try bf.readSubmessage()
                while let (sfn, swt) = try bs.nextTag() {
                  switch sfn {
                  case 1:
                    try bs.expectWireType(swt, .lengthDelimited)
                    bitmap = try bs.readBytes()
                  case 2:
                    try bs.expectWireType(swt, .varint)
                    padding = try bs.readInt32()
                  default:
                    try bs.skip(wireType: swt)
                  }
                }
              case 2:
                try bf.expectWireType(bwt, .varint)
                hashCount = try bf.readInt32()
              default:
                try bf.skip(wireType: bwt)
              }
            }
            if let parsed = try? BloomFilter(bitmap: bitmap, padding: padding, hashCount: hashCount),
              parsed.bitCount > 0
            {
              bloom = parsed
            }
          default:
            try ef.skip(wireType: ewt)
          }
        }
        decoded = .existenceFilter(targetID: targetID, count: count, bloomFilter: bloom)

      case 6:  // document_remove (`DocumentRemove`)
        try r.expectWireType(wt, .lengthDelimited)
        var dr = try r.readSubmessage()
        var name = ""
        var removedTargetIDs: [Int32] = []
        while let (dfn, dwt) = try dr.nextTag() {
          switch dfn {
          case 1:
            try dr.expectWireType(dwt, .lengthDelimited)
            name = try dr.readString()
          case 2:
            try dr.readRepeatedInt32(wireType: dwt, into: &removedTargetIDs)
          default:
            try dr.skip(wireType: dwt)
          }
        }
        let key = try decodeKey(name)
        decoded = .documentChange(
          updatedTargets: [],
          removedTargets: removedTargetIDs,
          key: key,
          document: nil
        )

      default:
        try r.skip(wireType: wt)
      }
    }
    return decoded
  }

  func encodeListenAddTargetBytes(targetData: TargetData) throws -> Data {
    var w = ProtobufWriter()
    w.writeString(fieldNumber: 1, value: databaseName)
    try w.writeMessage(fieldNumber: 2) { tw in
      try writeTarget(
        target: targetData.target,
        targetID: targetData.targetID,
        resumeToken: targetData.resumeToken,
        readTime: targetData.resumeToken.isEmpty ? targetData.snapshotVersion : .zero,
        expectedCount: targetData.expectedCount,
        to: &tw
      )
    }
    return w.data
  }

  func encodeListenRemoveTargetBytes(targetID: Int32) -> Data {
    var w = ProtobufWriter()
    w.writeString(fieldNumber: 1, value: databaseName)
    w.writeInt32(fieldNumber: 3, value: targetID, emitDefault: true)
    return w.data
  }
}

/// Mirrors `remote/target_state.cc`.
struct TargetState {
  var outstandingResponses: Int = 0
  var documentChanges: [DocumentKey: DocumentChange.ChangeType] = [:]
  var resumeToken: Data = Data()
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

/// Mirrors `remote/remote_event.cc`'s `WatchChangeAggregator` 1:1.
final class WatchChangeAggregator {
  private var targetStates: [Int32: TargetState] = [:]
  private var pendingDocumentUpdates: [DocumentKey: MutableDocument] = [:]
  private var pendingDocumentTargetMappings: [DocumentKey: Set<Int32>] = [:]
  private var pendingTargetResets: Set<Int32> = []

  func recordPendingTargetRequest(_ targetID: Int32) {
    var state = targetStates[targetID] ?? TargetState()
    state.recordPendingTargetRequest()
    targetStates[targetID] = state
  }

  func removeTarget(_ targetID: Int32) {
    targetStates.removeValue(forKey: targetID)
  }

  func reset() {
    targetStates.removeAll()
    pendingDocumentUpdates.removeAll()
    pendingDocumentTargetMappings.removeAll()
    pendingTargetResets.removeAll()
  }

  private func isActiveTarget(
    _ targetID: Int32,
    targetDataProvider: (Int32) -> TargetData?
  ) -> Bool {
    targetDataForActiveTarget(targetID, targetDataProvider: targetDataProvider) != nil
  }

  private func targetDataForActiveTarget(
    _ targetID: Int32,
    targetDataProvider: (Int32) -> TargetData?
  ) -> TargetData? {
    if let state = targetStates[targetID], state.isPending {
      return nil
    }
    return targetDataProvider(targetID)
  }

  func handleDocumentChange(
    updatedTargets: [Int32],
    removedTargets: [Int32],
    key: DocumentKey,
    document: MutableDocument?,
    targetDataProvider: (Int32) -> TargetData?,
    remoteKeysProvider: (Int32) -> Set<DocumentKey>
  ) {
    for tid in updatedTargets {
      if let doc = document, doc.isFoundDocument {
        addDocumentToTarget(
          tid,
          document: doc,
          targetDataProvider: targetDataProvider,
          remoteKeysProvider: remoteKeysProvider
        )
      } else {
        removeDocumentFromTarget(
          tid,
          key: key,
          updatedDocument: document,
          targetDataProvider: targetDataProvider,
          remoteKeysProvider: remoteKeysProvider
        )
      }
    }
    for tid in removedTargets {
      removeDocumentFromTarget(
        tid,
        key: key,
        updatedDocument: document,
        targetDataProvider: targetDataProvider,
        remoteKeysProvider: remoteKeysProvider
      )
    }
  }

  func handleTargetChange(
    type: WatchTargetChangeType,
    targetIDs: [Int32],
    resumeToken: Data,
    targetDataProvider: (Int32) -> TargetData?,
    remoteKeysProvider: (Int32) -> Set<DocumentKey>
  ) {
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

  func handleExistenceFilter(
    targetID: Int32,
    expectedCount: Int32,
    bloomFilter: BloomFilter?,
    serializer: FirestoreSerializer,
    targetDataProvider: (Int32) -> TargetData?,
    remoteKeysProvider: (Int32) -> Set<DocumentKey>
  ) {
    guard let td = targetDataForActiveTarget(targetID, targetDataProvider: targetDataProvider) else {
      return
    }
    if td.target.isDocumentQuery {
      if expectedCount == 0 {
        let key = DocumentKey(path: td.target.path)
        removeDocumentFromTarget(
          targetID,
          key: key,
          updatedDocument: MutableDocument(key: key, state: .noDocument, version: .zero),
          targetDataProvider: targetDataProvider,
          remoteKeysProvider: remoteKeysProvider
        )
      }
      return
    }

    let currentSize = getCurrentDocumentCountForTarget(
      targetID,
      remoteKeysProvider: remoteKeysProvider
    )
    if Int32(currentSize) != expectedCount {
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
              remoteKeysProvider: remoteKeysProvider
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
        pendingTargetResets.insert(targetID)
      }
    }
  }

  func createRemoteEvent(
    snapshotVersion: SnapshotVersion,
    targetDataProvider: (Int32) -> TargetData?,
    isLimboTarget: (Int32) -> Bool,
    remoteKeysProvider: (Int32) -> Set<DocumentKey>
  ) -> RemoteEvent {
    var targetChanges: [Int32: TargetChange] = [:]

    let targetIDs = Array(targetStates.keys)
    for tid in targetIDs {
      guard let state = targetStates[tid],
        let td = targetDataForActiveTarget(tid, targetDataProvider: targetDataProvider)
      else { continue }

      if state.current && td.target.isDocumentQuery {
        let key = DocumentKey(path: td.target.path)
        if pendingDocumentUpdates[key] == nil && !remoteKeysProvider(tid).contains(key) {
          removeDocumentFromTarget(
            tid,
            key: key,
            updatedDocument: MutableDocument(key: key, state: .noDocument, version: snapshotVersion),
            targetDataProvider: targetDataProvider,
            remoteKeysProvider: remoteKeysProvider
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
          !isLimboTarget(tid)
        {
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
      targetMismatches: pendingTargetResets,
      documentUpdates: pendingDocumentUpdates,
      resolvedLimboDocuments: resolvedLimboDocuments
    )
    pendingDocumentUpdates.removeAll()
    pendingDocumentTargetMappings.removeAll()
    pendingTargetResets.removeAll()
    return event
  }

  // MARK: - Private Helpers

  private func addDocumentToTarget(
    _ targetID: Int32,
    document: MutableDocument,
    targetDataProvider: (Int32) -> TargetData?,
    remoteKeysProvider: (Int32) -> Set<DocumentKey>
  ) {
    guard isActiveTarget(targetID, targetDataProvider: targetDataProvider) else { return }
    let changeType: DocumentChange.ChangeType =
      remoteKeysProvider(targetID).contains(document.key) ? .modified : .added
    var state = targetStates[targetID] ?? TargetState()
    state.addDocumentChange(document.key, type: changeType)
    targetStates[targetID] = state

    pendingDocumentUpdates[document.key] = document
    pendingDocumentTargetMappings[document.key, default: []].insert(targetID)
  }

  private func removeDocumentFromTarget(
    _ targetID: Int32,
    key: DocumentKey,
    updatedDocument: MutableDocument?,
    targetDataProvider: (Int32) -> TargetData?,
    remoteKeysProvider: (Int32) -> Set<DocumentKey>
  ) {
    guard isActiveTarget(targetID, targetDataProvider: targetDataProvider) else { return }
    var state = targetStates[targetID] ?? TargetState()
    if remoteKeysProvider(targetID).contains(key) {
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

  private func getCurrentDocumentCountForTarget(
    _ targetID: Int32,
    remoteKeysProvider: (Int32) -> Set<DocumentKey>
  ) -> Int {
    let state = targetStates[targetID] ?? TargetState()
    let tc = state.toTargetChange()
    return remoteKeysProvider(targetID).count + tc.addedDocuments.count - tc.removedDocuments.count
  }

  private func resetTarget(
    _ targetID: Int32,
    targetDataProvider: (Int32) -> TargetData?,
    remoteKeysProvider: (Int32) -> Set<DocumentKey>
  ) {
    targetStates[targetID] = TargetState()
    for key in remoteKeysProvider(targetID) {
      removeDocumentFromTarget(
        targetID,
        key: key,
        updatedDocument: nil,
        targetDataProvider: targetDataProvider,
        remoteKeysProvider: remoteKeysProvider
      )
    }
  }
}

/// Mirrors `remote/online_state_tracker.cc` 1:1.
final class OnlineStateTracker {
  private static let maxWatchStreamFailures = 1

  private(set) var state: OnlineState = .unknown
  private var watchStreamFailures: Int = 0
  private(set) var hasOnlineStateTimer: Bool = false

  /// Returns the new `OnlineState` if it changed, else `nil`.
  func handleWatchStreamStart() -> OnlineState? {
    guard watchStreamFailures == 0 else { return nil }
    hasOnlineStateTimer = true
    return setState(.unknown)
  }

  func handleOnlineStateTimeout() -> OnlineState? {
    guard hasOnlineStateTimer else { return nil }
    hasOnlineStateTimer = false
    guard state == .unknown else { return nil }
    return setState(.offline)
  }

  func handleWatchStreamFailure() -> OnlineState? {
    if state == .online {
      return setState(.unknown)
    } else {
      watchStreamFailures += 1
      if watchStreamFailures >= Self.maxWatchStreamFailures {
        hasOnlineStateTimer = false
        return setState(.offline)
      }
      return nil
    }
  }

  func updateState(_ newState: OnlineState) -> OnlineState? {
    hasOnlineStateTimer = false
    watchStreamFailures = 0
    return setState(newState)
  }

  private func setState(_ newState: OnlineState) -> OnlineState? {
    guard newState != state else { return nil }
    state = newState
    return newState
  }
}
