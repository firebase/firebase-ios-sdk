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
//   C++:     Firestore/core/src/remote/serializer.{h,cc} (`EncodeMutation`, `EncodeTarget`, `EncodeQueryTarget`, `RunAggregationQuery`, `BatchGetDocuments`, `Write`)
//   Android: firebase-firestore/.../remote/RemoteSerializer.java
//   Web:     packages/firestore/src/remote/serializer.ts
// Swift divergence: query, mutation, aggregation, and RPC wire codecs split into a focused
// extension on `FirestoreSerializer` to keep files concise and maintainable.

import Foundation

extension Query {
  /// Converts this query to an aggregation target mirroring `Query::CalculateAggregateTarget`
  /// (`core/query.cc:303-334`). Explicit order-bys are preserved without adding the implicit
  /// `__name__` tiebreaker, while `limitType == .last` reverses order-by directions and swaps
  /// `startAt` and `endAt` to match `Query.toTarget()`.
  func toAggregateTarget() -> Target {
    if limit != nil && limitType == .last {
      let flippedOrders = orderBy.map {
        OrderBy(field: $0.field, direction: $0.direction == .descending ? .ascending : .descending)
      }
      let newStartAt = endAt.map { Bound(position: $0.position, inclusive: $0.inclusive) }
      let newEndAt = startAt.map { Bound(position: $0.position, inclusive: $0.inclusive) }
      return Target(
        path: path,
        collectionGroup: collectionGroup,
        filters: filters,
        orderBy: flippedOrders,
        limit: limit,
        startAt: newStartAt,
        endAt: newEndAt
      )
    }
    return Target(
      path: path,
      collectionGroup: collectionGroup,
      filters: filters,
      orderBy: orderBy,
      limit: limit,
      startAt: startAt,
      endAt: endAt
    )
  }
}

public extension FirestoreSerializer {
  // MARK: - Precondition, FieldTransform, Mutation (`google.firestore.v1.Write`)

  private func writePrecondition(_ precondition: Precondition, fieldNumber: Int,
                                 to w: inout ProtobufWriter) {
    switch precondition {
    case .none:
      return
    case let .exists(exists):
      w.writeMessage(fieldNumber: fieldNumber) { pw in
        pw.writeBool(fieldNumber: 1, value: exists, emitDefault: true)
      }
    case let .updateTime(ver):
      w.writeMessage(fieldNumber: fieldNumber) { pw in
        pw.writeMessage(fieldNumber: 2) { writeTimestamp(ver, to: &$0) }
      }
    }
  }

  private func readPrecondition(from r: inout ProtobufReader) throws -> Precondition {
    var pre: Precondition = .none
    while let (fn, wt) = try r.nextTag() {
      switch fn {
      case 1: // exists
        try r.expectWireType(wt, .varint)
        pre = try .exists(r.readBool())
      case 2: // update_time
        try r.expectWireType(wt, .lengthDelimited)
        var tsReader = try r.readSubmessage()
        pre = try .updateTime(readTimestamp(from: &tsReader))
      default:
        try r.skip(wireType: wt, fieldNumber: fn)
      }
    }
    return pre
  }

  private func writeFieldTransform(_ transform: FieldTransform, to w: inout ProtobufWriter) throws {
    w.writeString(fieldNumber: 1, value: transform.fieldPath.serverFormatString)
    switch transform.operation {
    case .serverTimestamp:
      w.writeEnum(fieldNumber: 2, rawValue: 1, emitDefault: true) // REQUEST_TIME = 1
    case let .increment(operand):
      try w.writeMessage(fieldNumber: 3) { try writeValue(operand, to: &$0) }
    case let .maximum(operand):
      try w.writeMessage(fieldNumber: 4) { try writeValue(operand, to: &$0) }
    case let .minimum(operand):
      try w.writeMessage(fieldNumber: 5) { try writeValue(operand, to: &$0) }
    case let .arrayUnion(elems):
      try w.writeMessage(fieldNumber: 6) { try writeArrayValue(elems, to: &$0) }
    case let .arrayRemove(elems):
      try w.writeMessage(fieldNumber: 7) { try writeArrayValue(elems, to: &$0) }
    }
  }

  private func readFieldTransform(from r: inout ProtobufReader) throws -> FieldTransform {
    var fieldPathStr = ""
    var op: FieldTransformOperation? = nil
    while let (fn, wt) = try r.nextTag() {
      switch fn {
      case 1:
        try r.expectWireType(wt, .lengthDelimited)
        fieldPathStr = try r.readString()
      case 2: // set_to_server_value (REQUEST_TIME = 1)
        try r.expectWireType(wt, .varint)
        let rawServerValue = try r.readInt32()
        guard rawServerValue == 1 else {
          throw SerializerError
            .invalidProto("Invalid FieldTransform.set_to_server_value: \(rawServerValue)")
        }
        op = .serverTimestamp
      case 3: // increment
        try r.expectWireType(wt, .lengthDelimited)
        var sub = try r.readSubmessage()
        op = try .increment(readValue(from: &sub))
      case 4: // maximum
        try r.expectWireType(wt, .lengthDelimited)
        var sub = try r.readSubmessage()
        op = try .maximum(readValue(from: &sub))
      case 5: // minimum
        try r.expectWireType(wt, .lengthDelimited)
        var sub = try r.readSubmessage()
        op = try .minimum(readValue(from: &sub))
      case 6: // append_missing_elements
        try r.expectWireType(wt, .lengthDelimited)
        var sub = try r.readSubmessage()
        op = try .arrayUnion(readArrayValue(from: &sub))
      case 7: // remove_all_from_array
        try r.expectWireType(wt, .lengthDelimited)
        var sub = try r.readSubmessage()
        op = try .arrayRemove(readArrayValue(from: &sub))
      default:
        try r.skip(wireType: wt, fieldNumber: fn)
      }
    }
    let fp = try FieldPath.parseServerFormat(fieldPathStr)
    guard let op else {
      throw SerializerError.invalidProto("Empty FieldTransform.transformType")
    }
    return FieldTransform(fieldPath: fp, operation: op)
  }

  func encodeMutationBytes(_ mutation: Mutation) throws -> Data {
    var w = ProtobufWriter()
    try writeMutation(mutation, to: &w)
    return w.data
  }

  func decodeMutationBytes(_ data: Data) throws -> Mutation {
    var r = ProtobufReader(data)
    return try readMutation(from: &r)
  }

  func writeMutation(_ mutation: Mutation, to w: inout ProtobufWriter) throws {
    switch mutation {
    case let .set(key, data, precondition, transforms):
      try w.writeMessage(fieldNumber: 1) { try writeDocument(key: key, data: data, to: &$0) }
      writePrecondition(precondition, fieldNumber: 4, to: &w)
      for t in transforms {
        try w.writeMessage(fieldNumber: 7) { try writeFieldTransform(t, to: &$0) }
      }
    case let .patch(key, data, mask, precondition, transforms):
      try w.writeMessage(fieldNumber: 1) { try writeDocument(key: key, data: data, to: &$0) }
      w.writeMessage(fieldNumber: 3) { mw in
        for fp in mask.sorted() {
          mw.writeString(fieldNumber: 1, value: fp.serverFormatString)
        }
      }
      writePrecondition(precondition, fieldNumber: 4, to: &w)
      for t in transforms {
        try w.writeMessage(fieldNumber: 7) { try writeFieldTransform(t, to: &$0) }
      }
    case let .delete(key, precondition):
      w.writeString(fieldNumber: 2, value: encodeKey(key), emitDefault: true)
      writePrecondition(precondition, fieldNumber: 4, to: &w)
    case let .verify(key, precondition):
      w.writeString(fieldNumber: 5, value: encodeKey(key), emitDefault: true)
      writePrecondition(precondition, fieldNumber: 4, to: &w)
    }
  }

  func readMutation(from r: inout ProtobufReader) throws -> Mutation {
    enum Op {
      case update(MutableDocument)
      case delete(String)
      case verify(String)
      case legacyTransform
    }
    var op: Op? = nil
    var hasMask = false
    var maskPaths: [String] = []
    var precondition: Precondition = .none
    var transforms: [FieldTransform] = []

    while let (fn, wt) = try r.nextTag() {
      switch fn {
      case 1: // update (Document)
        try r.expectWireType(wt, .lengthDelimited)
        var sub = try r.readSubmessage()
        op = try .update(readDocument(from: &sub))
      case 2: // delete
        try r.expectWireType(wt, .lengthDelimited)
        op = try .delete(r.readString())
      case 3: // update_mask (DocumentMask)
        try r.expectWireType(wt, .lengthDelimited)
        hasMask = true
        var sub = try r.readSubmessage()
        while let (mfn, mwt) = try sub.nextTag() {
          if mfn == 1 {
            try sub.expectWireType(mwt, .lengthDelimited)
            try maskPaths.append(sub.readString())
          } else {
            try sub.skip(wireType: mwt, fieldNumber: mfn)
          }
        }
      case 4: // current_document (Precondition)
        try r.expectWireType(wt, .lengthDelimited)
        var sub = try r.readSubmessage()
        precondition = try readPrecondition(from: &sub)
      case 5: // verify
        try r.expectWireType(wt, .lengthDelimited)
        op = try .verify(r.readString())
      case 6: // legacy transform
        try r.skip(wireType: wt, fieldNumber: fn)
        op = .legacyTransform
      case 7: // update_transforms
        try r.expectWireType(wt, .lengthDelimited)
        var sub = try r.readSubmessage()
        try transforms.append(readFieldTransform(from: &sub))
      default:
        try r.skip(wireType: wt, fieldNumber: fn)
      }
    }

    guard let op else {
      throw SerializerError.invalidProto("Empty Write.operation")
    }
    switch op {
    case let .update(doc):
      if hasMask {
        let paths = try Set(maskPaths.map { try FieldPath.parseServerFormat($0) })
        return .patch(
          key: doc.key,
          data: doc.data,
          mask: paths,
          precondition: precondition,
          transforms: transforms
        )
      }
      return .set(key: doc.key, data: doc.data, precondition: precondition, transforms: transforms)
    case let .delete(name):
      return try .delete(key: decodeKey(name), precondition: precondition)
    case let .verify(name):
      return try .verify(key: decodeKey(name), precondition: precondition)
    case .legacyTransform:
      throw SerializerError.invalidProto("Legacy Write.transform not supported")
    }
  }

  // MARK: - Target & StructuredQuery Encoding (`google.firestore.v1.Target`)

  func encodeTargetBytes(query: Query,
                         targetID: Int32,
                         resumeToken: Data = Data(),
                         readTime: SnapshotVersion = .zero,
                         expectedCount: Int32? = nil) throws -> Data {
    let target = query.toTarget()
    var w = ProtobufWriter()
    try writeTarget(
      target: target,
      targetID: targetID,
      resumeToken: resumeToken,
      readTime: readTime,
      expectedCount: expectedCount,
      to: &w
    )
    return w.data
  }

  internal func writeTarget(target: Target,
                            targetID: Int32,
                            resumeToken: Data,
                            readTime: SnapshotVersion = .zero,
                            expectedCount: Int32?,
                            to w: inout ProtobufWriter) throws {
    if target.isDocumentQuery {
      w.writeMessage(fieldNumber: 3) { dw in
        dw.writeString(fieldNumber: 2, value: encodeQueryPath(target.path))
      }
    } else {
      try w.writeMessage(fieldNumber: 2) { qw in
        try writeQueryTarget(target, to: &qw)
      }
    }
    if !resumeToken.isEmpty {
      w.writeBytes(fieldNumber: 4, value: resumeToken, emitDefault: true)
      if let expectedCount {
        w.writeMessage(fieldNumber: 12) { ew in
          ew.writeInt32(fieldNumber: 1, value: expectedCount)
        }
      }
    } else if readTime != .zero {
      w.writeMessage(fieldNumber: 11) { writeTimestamp(readTime, to: &$0) }
      if let expectedCount {
        w.writeMessage(fieldNumber: 12) { ew in
          ew.writeInt32(fieldNumber: 1, value: expectedCount)
        }
      }
    }
    w.writeInt32(fieldNumber: 5, value: targetID)
  }

  private func writeStructuredQuery(_ target: Target, to sq: inout ProtobufWriter) throws {
    let collectionID: String
    let allDescendants: Bool
    if let cg = target.collectionGroup {
      collectionID = cg
      allDescendants = true
    } else {
      collectionID = target.path.lastSegment ?? ""
      allDescendants = false
    }
    // from = 2 (CollectionSelector { collection_id = 2, all_descendants = 3 })
    sq.writeMessage(fieldNumber: 2) { sel in
      sel.writeString(fieldNumber: 2, value: collectionID)
      sel.writeBool(fieldNumber: 3, value: allDescendants)
    }
    if !target.filters.isEmpty {
      try sq.writeMessage(fieldNumber: 3) { fw in
        if target.filters.count == 1 {
          try writeFilter(target.filters[0], to: &fw)
        } else {
          try writeFilter(.and(target.filters), to: &fw)
        }
      }
    }
    for ob in target.orderBy {
      sq.writeMessage(fieldNumber: 4) { ow in
        ow.writeMessage(fieldNumber: 1) { fr in
          fr.writeString(fieldNumber: 2, value: ob.field.serverFormatString)
        }
        // Direction: ASCENDING = 1, DESCENDING = 2
        ow.writeEnum(fieldNumber: 2, rawValue: ob.direction == .descending ? 2 : 1)
      }
    }
    if let limit = target.limit {
      guard let limit32 = Int32(exactly: limit) else {
        throw SerializerError.invalidProto("Query limit exceeds Int32 range: \(limit)")
      }
      sq.writeMessage(fieldNumber: 5) { lw in
        lw.writeInt32(fieldNumber: 1, value: limit32)
      }
    }
    if let startAt = target.startAt {
      try sq.writeMessage(fieldNumber: 7) { cw in
        for v in startAt.position {
          try cw.writeMessage(fieldNumber: 1) { try writeValue(v, to: &$0) }
        }
        cw.writeBool(fieldNumber: 2, value: startAt.inclusive)
      }
    }
    if let endAt = target.endAt {
      try sq.writeMessage(fieldNumber: 8) { cw in
        for v in endAt.position {
          try cw.writeMessage(fieldNumber: 1) { try writeValue(v, to: &$0) }
        }
        cw.writeBool(fieldNumber: 2, value: !endAt.inclusive)
      }
    }
  }

  private func writeQueryTarget(_ target: Target, to w: inout ProtobufWriter) throws {
    let parentPath = (target.collectionGroup != nil)
      ? encodeQueryPath(target.path)
      : encodeQueryPath(target.path.parent)
    w.writeString(fieldNumber: 1, value: parentPath)
    try w.writeMessage(fieldNumber: 2) { sq in
      try writeStructuredQuery(target, to: &sq)
    }
  }

  // MARK: - RunAggregationQuery Encoding / Decoding

  func encodeRunAggregationQueryRequestBytes(query: Query,
                                             aggregates: [AggregateField]) throws -> Data {
    let target = query.toAggregateTarget()
    let parentPath = (target.collectionGroup != nil)
      ? encodeQueryPath(target.path)
      : encodeQueryPath(target.path.parent)
    var w = ProtobufWriter()
    w.writeString(fieldNumber: 1, value: parentPath)
    try w.writeMessage(fieldNumber: 2) { saq in
      try saq.writeMessage(fieldNumber: 1) { sq in
        try writeStructuredQuery(target, to: &sq)
      }
      for agg in aggregates {
        writeAggregateField(agg, to: &saq)
      }
    }
    return w.data
  }

  private func writeAggregateField(_ agg: AggregateField, to saq: inout ProtobufWriter) {
    saq.writeMessage(fieldNumber: 3) { aw in
      switch agg {
      case let .count(alias, upTo):
        aw.writeMessage(fieldNumber: 1) { cw in
          if let upTo {
            cw.writeMessage(fieldNumber: 1) { iw in
              iw.writeInt64(fieldNumber: 1, value: upTo)
            }
          }
        }
        aw.writeString(fieldNumber: 7, value: alias)
      case let .sum(field, alias):
        aw.writeMessage(fieldNumber: 2) { sw in
          sw.writeMessage(fieldNumber: 1) { fr in
            fr.writeString(fieldNumber: 2, value: field.serverFormatString)
          }
        }
        aw.writeString(fieldNumber: 7, value: alias)
      case let .average(field, alias):
        aw.writeMessage(fieldNumber: 3) { avgw in
          avgw.writeMessage(fieldNumber: 1) { fr in
            fr.writeString(fieldNumber: 2, value: field.serverFormatString)
          }
        }
        aw.writeString(fieldNumber: 7, value: alias)
      }
    }
  }

  func decodeRunAggregationQueryResponseBytes(_ data: Data) throws -> [String: FirestoreValue] {
    var r = ProtobufReader(data)
    var results: [String: FirestoreValue] = [:]
    while let (fn, wt) = try r.nextTag() {
      if fn == 1 { // result (`AggregationResult`)
        try r.expectWireType(wt, .lengthDelimited)
        var ar = try r.readSubmessage()
        while let (afn, awt) = try ar.nextTag() {
          if afn == 2 { // aggregate_fields (map<string, Value>)
            try ar.expectWireType(awt, .lengthDelimited)
            var entry = try ar.readSubmessage()
            let (k, v) = try readMapEntry(from: &entry)
            results[k.rawValue] = v
          } else {
            try ar.skip(wireType: awt, fieldNumber: afn)
          }
        }
      } else {
        try r.skip(wireType: wt, fieldNumber: fn)
      }
    }
    return results
  }

  private func writeFilter(_ filter: Filter, to w: inout ProtobufWriter) throws {
    switch filter {
    case let .and(sub):
      if sub.count == 1 {
        try writeFilter(sub[0], to: &w)
        return
      }
      try w.writeMessage(fieldNumber: 1) { cf in
        cf.writeEnum(fieldNumber: 1, rawValue: 1) // AND = 1
        for child in sub {
          try cf.writeMessage(fieldNumber: 2) { try writeFilter(child, to: &$0) }
        }
      }
    case let .or(sub):
      if sub.count == 1 {
        try writeFilter(sub[0], to: &w)
        return
      }
      try w.writeMessage(fieldNumber: 1) { cf in
        cf.writeEnum(fieldNumber: 1, rawValue: 2) // OR = 2
        for child in sub {
          try cf.writeMessage(fieldNumber: 2) { try writeFilter(child, to: &$0) }
        }
      }
    case let .field(fp, op, val):
      if op == .equal || op == .notEqual {
        if case .null = val {
          w.writeMessage(fieldNumber: 3) { uf in
            // IS_NULL = 3, IS_NOT_NULL = 5
            uf.writeEnum(fieldNumber: 1, rawValue: op == .equal ? 3 : 5)
            uf.writeMessage(fieldNumber: 2) { fr in
              fr.writeString(fieldNumber: 2, value: fp.serverFormatString)
            }
          }
          return
        }
        if case let .double(d) = val, d.isNaN {
          w.writeMessage(fieldNumber: 3) { uf in
            // IS_NAN = 2, IS_NOT_NAN = 4
            uf.writeEnum(fieldNumber: 1, rawValue: op == .equal ? 2 : 4)
            uf.writeMessage(fieldNumber: 2) { fr in
              fr.writeString(fieldNumber: 2, value: fp.serverFormatString)
            }
          }
          return
        }
      }
      try w.writeMessage(fieldNumber: 2) { ff in
        ff.writeMessage(fieldNumber: 1) { fr in
          fr.writeString(fieldNumber: 2, value: fp.serverFormatString)
        }
        ff.writeEnum(fieldNumber: 2, rawValue: fieldFilterOpRawValue(op))
        try ff.writeMessage(fieldNumber: 3) { try writeValue(val, to: &$0) }
      }
    }
  }

  private func fieldFilterOpRawValue(_ op: FilterOperator) -> Int32 {
    switch op {
    case .lessThan: return 1
    case .lessThanOrEqual: return 2
    case .greaterThan: return 3
    case .greaterThanOrEqual: return 4
    case .equal: return 5
    case .notEqual: return 6
    case .arrayContains: return 7
    case .in: return 8
    case .arrayContainsAny: return 9
    case .notIn: return 10
    }
  }

  // MARK: - RPC Request / Response Codecs (`Commit`, `BatchGetDocuments`, `Write`)

  func encodeCommitRequestBytes(mutations: [Mutation], transaction: Data = Data()) throws -> Data {
    var w = ProtobufWriter()
    w.writeString(fieldNumber: 1, value: databaseName)
    for m in mutations {
      try w.writeMessage(fieldNumber: 2) { try writeMutation(m, to: &$0) }
    }
    w.writeBytes(fieldNumber: 3, value: transaction)
    return w.data
  }

  func encodeBatchGetDocumentsRequestBytes(keys: [DocumentKey]) -> Data {
    var w = ProtobufWriter()
    w.writeString(fieldNumber: 1, value: databaseName)
    for k in keys {
      w.writeString(fieldNumber: 2, value: encodeKey(k))
    }
    return w.data
  }

  func decodeBatchGetDocumentsResponseBytes(_ data: Data) throws -> DecodedBatchGetDocument {
    let parsed = try decodeBatchGetDocumentFields(data)
    if let doc = parsed.found {
      return .found(doc)
    }
    if let missingKey = parsed.missingKey {
      return .missing(missingKey)
    }
    return .empty
  }

  /// Decodes a `BatchGetDocumentsResponse` into a `MutableDocument` while preserving field 4
  /// (`read_time`) on both found and missing document responses.
  internal func decodeBatchGetDocumentResult(_ data: Data) throws -> MutableDocument? {
    let parsed = try decodeBatchGetDocumentFields(data)
    if let doc = parsed.found {
      return doc
    }
    if let missingKey = parsed.missingKey {
      guard let rt = parsed.readTime, rt != .zero else {
        throw SerializerError.invalidProto("Got a no document response with no snapshot version")
      }
      return MutableDocument(key: missingKey, state: .noDocument, version: rt, readTime: rt)
    }
    return nil
  }

  private func decodeBatchGetDocumentFields(_ data: Data) throws -> (
    found: MutableDocument?,
    missingKey: DocumentKey?,
    readTime: SnapshotVersion?
  ) {
    var r = ProtobufReader(data)
    var foundDoc: MutableDocument?
    var missingKey: DocumentKey?
    var readTime: SnapshotVersion?
    while let (fn, wt) = try r.nextTag() {
      switch fn {
      case 1: // found (Document)
        try r.expectWireType(wt, .lengthDelimited)
        var sub = try r.readSubmessage()
        let decoded = try readDocument(from: &sub, requireUpdateTime: true)
        guard decoded.version != .zero else {
          throw SerializerError.invalidProto("Got a document response with no snapshot version")
        }
        foundDoc = decoded
      case 2: // missing (string)
        try r.expectWireType(wt, .lengthDelimited)
        missingKey = try decodeKey(r.readString())
      case 4: // read_time (Timestamp)
        try r.expectWireType(wt, .lengthDelimited)
        var ts = try r.readSubmessage()
        readTime = try readTimestamp(from: &ts)
      default:
        try r.skip(wireType: wt, fieldNumber: fn)
      }
    }
    if let doc = foundDoc, let rt = readTime {
      foundDoc = MutableDocument(
        key: doc.key,
        state: doc.state,
        version: doc.version,
        readTime: rt,
        data: doc.data,
        syncState: doc.syncState
      )
    }
    return (foundDoc, missingKey, readTime)
  }

  func encodeWriteHandshakeBytes() -> Data {
    var w = ProtobufWriter()
    w.writeString(fieldNumber: 1, value: databaseName)
    return w.data
  }

  func encodeWriteMutationsBytes(mutations: [Mutation], streamToken: Data) throws -> Data {
    var w = ProtobufWriter()
    w.writeString(fieldNumber: 1, value: databaseName)
    for m in mutations {
      try w.writeMessage(fieldNumber: 3) { try writeMutation(m, to: &$0) }
    }
    w.writeBytes(fieldNumber: 4, value: streamToken)
    return w.data
  }

  func decodeWriteResponseBytes(_ data: Data) throws -> DecodedWriteResponse {
    var r = ProtobufReader(data)
    var streamID = ""
    var streamToken = Data()
    var commitTime: SnapshotVersion? = nil
    var rawResults: [(updateTime: SnapshotVersion?, transformResults: [FirestoreValue?])] = []

    while let (fn, wt) = try r.nextTag() {
      switch fn {
      case 1: // stream_id
        try r.expectWireType(wt, .lengthDelimited)
        streamID = try r.readString()
      case 2: // stream_token
        try r.expectWireType(wt, .lengthDelimited)
        streamToken = try r.readBytes()
      case 3: // write_results (repeated WriteResult)
        try r.expectWireType(wt, .lengthDelimited)
        var wr = try r.readSubmessage()
        var upd: SnapshotVersion? = nil
        var tr: [FirestoreValue?] = []
        while let (wfn, wwt) = try wr.nextTag() {
          switch wfn {
          case 1: // update_time
            try wr.expectWireType(wwt, .lengthDelimited)
            var ts = try wr.readSubmessage()
            upd = try readTimestamp(from: &ts)
          case 2: // transform_results
            try wr.expectWireType(wwt, .lengthDelimited)
            var vs = try wr.readSubmessage()
            try tr.append(readValue(from: &vs))
          default:
            try wr.skip(wireType: wwt, fieldNumber: wfn)
          }
        }
        rawResults.append((upd, tr))
      case 4: // commit_time
        try r.expectWireType(wt, .lengthDelimited)
        var ts = try r.readSubmessage()
        commitTime = try readTimestamp(from: &ts)
      default:
        try r.skip(wireType: wt, fieldNumber: fn)
      }
    }

    let fallback = commitTime ?? .zero
    let results = rawResults.map {
      MutationResult(version: $0.updateTime ?? fallback, transformResults: $0.transformResults)
    }
    return DecodedWriteResponse(
      streamID: streamID,
      streamToken: streamToken,
      commitTime: commitTime,
      writeResults: results
    )
  }
}
