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
//   C++:     Firestore/core/src/remote/watch_change.{h,cc}, serializer.cc (`DecodeWatchChange`)
//   Android: firebase-firestore/.../remote/WatchChange.java, RemoteSerializer.java
//   Web:     packages/firestore/src/remote/watch_change.ts
// Swift divergence: algebraic `enum WatchChange` decoded directly from `ListenResponse` wire
// bytes via `ProtobufReader` without generated protobuf message structs.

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

/// Decoded change from a `ListenResponse` message on the Watch stream.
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

/// Aggregated atomic update emitted at a global Watch snapshot boundary.
struct RemoteEvent: Sendable {
  let snapshotVersion: SnapshotVersion
  let targetChanges: [Int32: TargetChange]
  let targetMismatches: Set<Int32>
  let targetMismatchPurposes: [Int32: QueryPurpose]
  let documentUpdates: [DocumentKey: MutableDocument]
  let resolvedLimboDocuments: Set<DocumentKey>
}

extension FirestoreSerializer {
  /// Decodes a `google.firestore.v1.ListenResponse` binary payload into a `WatchChange`.
  func decodeListenResponseBytes(_ data: Data) throws -> WatchChange? {
    var r = ProtobufReader(data)
    var decoded: WatchChange?

    while let (fn, wt) = try r.nextTag() {
      switch fn {
      case 2: // target_change
        try r.expectWireType(wt, .lengthDelimited)
        var sub = try r.readSubmessage()
        decoded = try readWatchTargetChange(from: &sub)
      case 3: // document_change
        try r.expectWireType(wt, .lengthDelimited)
        var sub = try r.readSubmessage()
        decoded = try readWatchDocumentChange(from: &sub)
      case 4: // document_delete
        try r.expectWireType(wt, .lengthDelimited)
        var sub = try r.readSubmessage()
        decoded = try readWatchDocumentDelete(from: &sub)
      case 5: // filter (ExistenceFilter)
        try r.expectWireType(wt, .lengthDelimited)
        var sub = try r.readSubmessage()
        decoded = try readWatchExistenceFilter(from: &sub)
      case 6: // document_remove
        try r.expectWireType(wt, .lengthDelimited)
        var sub = try r.readSubmessage()
        decoded = try readWatchDocumentRemove(from: &sub)
      default:
        try r.skip(wireType: wt)
      }
    }
    return decoded
  }

  private func readWatchTargetChange(from tc: inout ProtobufReader) throws -> WatchChange? {
    var typeRaw: Int32 = 0
    var targetIDs: [Int32] = []
    var cause: GRPCStatus?
    var resumeToken = Data()
    var readTime: SnapshotVersion = .zero
    while let (tfn, twt) = try tc.nextTag() {
      switch tfn {
      case 1:
        try tc.expectWireType(twt, .varint)
        typeRaw = try tc.readInt32()
      case 2:
        try tc.readRepeatedInt32(wireType: twt, into: &targetIDs)
      case 3:
        try tc.expectWireType(twt, .lengthDelimited)
        var st = try tc.readSubmessage()
        cause = try readRPCStatus(from: &st)
      case 4:
        try tc.expectWireType(twt, .lengthDelimited)
        resumeToken = try tc.readBytes()
      case 6:
        try tc.expectWireType(twt, .lengthDelimited)
        var ts = try tc.readSubmessage()
        readTime = try readTimestamp(from: &ts)
      default:
        try tc.skip(wireType: twt)
      }
    }
    guard let type = WatchTargetChangeType(rawValue: typeRaw) else { return nil }
    return .watchTargetChange(
      type: type,
      targetIDs: targetIDs,
      resumeToken: resumeToken,
      cause: cause,
      readTime: readTime
    )
  }

  private func readRPCStatus(from st: inout ProtobufReader) throws -> GRPCStatus? {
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
    guard code != 0 else { return nil }
    return GRPCStatus(code: GRPCStatusCode(rawValue: code) ?? .unknown, message: msg)
  }

  private func readWatchDocumentChange(from dc: inout ProtobufReader) throws -> WatchChange? {
    var doc: MutableDocument?
    var targetIDs: [Int32] = []
    var removedTargetIDs: [Int32] = []
    while let (dfn, dwt) = try dc.nextTag() {
      switch dfn {
      case 1:
        try dc.expectWireType(dwt, .lengthDelimited)
        var docSub = try dc.readSubmessage()
        doc = try readDocument(from: &docSub, requireUpdateTime: true)
      case 5:
        try dc.readRepeatedInt32(wireType: dwt, into: &targetIDs)
      case 6:
        try dc.readRepeatedInt32(wireType: dwt, into: &removedTargetIDs)
      default:
        try dc.skip(wireType: dwt)
      }
    }
    guard let doc else { return nil }
    return .documentChange(
      updatedTargets: targetIDs,
      removedTargets: removedTargetIDs,
      key: doc.key,
      document: doc
    )
  }

  private func readWatchDocumentDelete(from dd: inout ProtobufReader) throws -> WatchChange {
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
    return .documentChange(
      updatedTargets: [],
      removedTargets: removedTargetIDs,
      key: key,
      document: noDoc
    )
  }

  private func readWatchExistenceFilter(from ef: inout ProtobufReader) throws -> WatchChange {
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
      case 3:
        try ef.expectWireType(ewt, .lengthDelimited)
        var bf = try ef.readSubmessage()
        bloom = try readBloomFilter(from: &bf)
      default:
        try ef.skip(wireType: ewt)
      }
    }
    return .existenceFilter(targetID: targetID, count: count, bloomFilter: bloom)
  }

  private func readBloomFilter(from bf: inout ProtobufReader) throws -> BloomFilter? {
    var bitmap = Data()
    var padding: Int32 = 0
    var hashCount: Int32 = 0
    while let (bfn, bwt) = try bf.nextTag() {
      switch bfn {
      case 1:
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
       parsed.bitCount > 0 {
      return parsed
    }
    return nil
  }

  private func readWatchDocumentRemove(from dr: inout ProtobufReader) throws -> WatchChange {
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
    return .documentChange(
      updatedTargets: [],
      removedTargets: removedTargetIDs,
      key: key,
      document: nil
    )
  }

  func encodeListenAddTargetBytes(targetData: TargetData,
                                  purpose: QueryPurpose = .listen) throws -> Data {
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
    if let labelValue = listenLabelValue(for: purpose) {
      w.writeMessage(fieldNumber: 4) { entry in
        entry.writeString(fieldNumber: 1, value: "goog-listen-tags")
        entry.writeString(fieldNumber: 2, value: labelValue)
      }
    }
    return w.data
  }

  private func listenLabelValue(for purpose: QueryPurpose) -> String? {
    switch purpose {
    case .listen:
      return nil
    case .existenceFilterMismatch:
      return "existence-filter-mismatch"
    case .existenceFilterMismatchBloom:
      return "existence-filter-mismatch-bloom"
    case .limboResolution:
      return "limbo-document"
    }
  }

  func encodeListenRemoveTargetBytes(targetID: Int32) -> Data {
    var w = ProtobufWriter()
    w.writeString(fieldNumber: 1, value: databaseName)
    w.writeInt32(fieldNumber: 3, value: targetID, emitDefault: true)
    return w.data
  }
}
