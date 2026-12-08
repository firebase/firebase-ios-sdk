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

@testable import FirestoreCore
import FirestoreTestSupport
import FirestoreTransport
import Foundation
import XCTest

/// Complete JSON Spec Test Oracle driving real `google.firestore.v1.ListenResponse`
/// and `google.firestore.v1.WriteResponse` protobuf wire bytes across `MockFirestoreTransport`
/// with zero `SwiftProtobuf` dependency.
///
/// Mirrors shipping `firebase-ios-sdk` (`FSTLevelDBSpecTests` + `FSTMemorySpecTests`):
/// - All 18 JSON spec files (including `bundle_spec_test.json`)
/// - Excludes tags `no-ios`, `multi-client`, `benchmark`
/// - Zero skipped single-client iOS cases: 188 cases -> 358 runs:
///   - 180 on file-backed `SQLitePersistence` (LRU GC, skipping `eager-gc`, real DB reopen on
/// `restart`)
///   - 178 on `MemoryPersistence` (honoring `config.useEagerGCForMemory`, skipping
/// `durable-persistence`)
final class JSONSpecOracleTests: XCTestCase {
  private static let listenRPCPath = "/google.firestore.v1.Firestore/Listen"
  private static let writeRPCPath = "/google.firestore.v1.Firestore/Write"
  private static let dbPrefix = "projects/test-project/databases/(default)/documents/"
  private static let serializer = FirestoreSerializer(
    databaseID: DatabaseID(projectID: "test-project", databaseID: "(default)")
  )

  private static let excludedFiles: Set<String> = []
  private static let excludedTags: Set<String> = ["no-ios", "multi-client", "benchmark"]

  private static let knownConfigKeys: Set<String> = [
    "maxConcurrentLimboResolutions", "numClients", "useEagerGCForMemory",
  ]

  private static let knownStepKeys: Set<String> = [
    "addSnapshotsInSyncListener", "changeUser", "enableNetwork",
    "expectedSnapshotEvents", "expectedSnapshotsInSyncEvents",
    "expectedState", "expectedWaitForPendingWritesEvents",
    "failWrite", "loadBundle", "removeSnapshotsInSyncListener",
    "restart", "runTimer", "triggerLruGC",
    "userDelete", "userListen", "userPatch", "userSet", "userUnlisten",
    "waitForPendingWrites",
    "watchAck", "watchCurrent", "watchEntity", "watchFilter",
    "watchRemove", "watchReset", "watchSnapshot", "watchStreamClose",
    "writeAck",
  ]

  private static let knownExpectedStateKeys: Set<String> = [
    "activeLimboDocs", "activeTargets", "enqueuedLimboDocs",
    "numOutstandingWrites", "userCallbacks",
    "watchStreamRequestCount", "writeStreamRequestCount",
  ]

  private static let knownSnapshotEventKeys: Set<String> = [
    "added", "errorCode", "fromCache", "hasPendingWrites",
    "metadata", "modified", "query", "removed",
  ]

  private struct SpecCase {
    let file: String
    let name: String
    let tags: Set<String>
    let config: [String: Any]
    let steps: [[String: Any]]
  }

  private struct ExpectedDocumentChange {
    let type: DocumentChange.ChangeType
    let key: DocumentKey
    let data: ObjectValue
    let version: SnapshotVersion
    let hasLocalMutations: Bool
    let hasCommittedMutations: Bool
    let syncState: MutableDocument.DocumentSyncState
  }

  private struct ExpectedActiveTarget {
    let queries: [Query]
    let resumeToken: Data
    let readTime: SnapshotVersion?
    let targetPurpose: String
    let expectedCount: Int32?
  }

  private struct WireListenTarget: Equatable {
    let targetID: Int32
    let queryBytes: Data?
    let documentsBytes: Data?
    let resumeToken: Data
    let readTime: SnapshotVersion?
    let expectedCount: Int32?
    let targetPurpose: String
  }

  private enum DecodedListenRequest {
    case addTarget(WireListenTarget)
    case removeTarget(Int32)
    case empty
  }

  private final class SpecWriteAckObserver: WriteAcknowledgementObserver, Sendable {
    private let state = TestLockBox<([DocumentKey], [DocumentKey])>(([], []))

    func didAcknowledge(keys: [DocumentKey]) {
      state.withLock { $0.0.append(contentsOf: keys) }
    }

    func didReject(keys: [DocumentKey]) {
      state.withLock { $0.1.append(contentsOf: keys) }
    }

    func drain() -> (acknowledged: [DocumentKey], rejected: [DocumentKey]) {
      state.withLock { s in
        let out = s
        s = ([], [])
        return out
      }
    }
  }

  private func loadCoreSpecCases() throws -> [SpecCase] {
    let dir = OraclePaths.specJSONDir
    let files = try FileManager.default.contentsOfDirectory(
      at: dir, includingPropertiesForKeys: nil
    )
    .filter { $0.pathExtension == "json" && !Self.excludedFiles.contains($0.lastPathComponent) }
    .sorted { $0.lastPathComponent < $1.lastPathComponent }

    XCTAssertEqual(
      files.count,
      18,
      "Expected all 18 JSON spec files (including bundle_spec_test.json)"
    )

    var cases: [SpecCase] = []
    for url in files {
      let data = try Data(contentsOf: url)
      guard let dict = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
        XCTFail("Failed to parse JSON object in \(url.lastPathComponent)")
        continue
      }
      for key in dict.keys.sorted() {
        guard let body = dict[key] as? [String: Any] else { continue }
        let tags = Set((body["tags"] as? [String]) ?? [])
        if !tags.isDisjoint(with: Self.excludedTags) { continue }
        let id = "\(url.lastPathComponent)::\(key)"
        let config = (body["config"] as? [String: Any]) ?? [:]
        let steps = (body["steps"] as? [[String: Any]]) ?? []
        cases.append(SpecCase(
          file: url.lastPathComponent,
          name: id,
          tags: tags,
          config: config,
          steps: steps
        ))
      }
    }
    return cases
  }

  func testAll188SpecCasesLoadWithZeroUnknownKeys() throws {
    let cases = try loadCoreSpecCases()
    XCTAssertEqual(
      cases.count,
      188,
      "Expected all 188 single-client iOS spec cases across 18 files (0 skips)"
    )
    XCTAssertEqual(cases.filter { !$0.tags.contains("eager-gc") }.count, 180)
    XCTAssertEqual(cases.filter { !$0.tags.contains("durable-persistence") }.count, 178)

    var unknownConfig: Set<String> = []
    var unknownSteps: Set<String> = []
    var unknownState: Set<String> = []
    var unknownSnap: Set<String> = []

    for spec in cases {
      XCTAssertFalse(spec.steps.isEmpty, "Spec \(spec.name) has no steps")
      for k in spec.config.keys where !Self.knownConfigKeys.contains(k) {
        unknownConfig.insert(k)
      }
      for step in spec.steps {
        for k in step.keys where !Self.knownStepKeys.contains(k) {
          unknownSteps.insert(k)
        }
        if let state = step["expectedState"] as? [String: Any] {
          for k in state.keys
            where !Self.knownExpectedStateKeys.contains(k) {
            unknownState.insert(k)
          }
        }
        if let snaps = step["expectedSnapshotEvents"] as? [[String: Any]] {
          for ev in snaps {
            for k in ev.keys
              where !Self.knownSnapshotEventKeys.contains(k) {
              unknownSnap.insert(k)
            }
          }
        }
      }
    }

    XCTAssertTrue(unknownConfig.isEmpty, "Unknown config keys: \(unknownConfig.sorted())")
    XCTAssertTrue(unknownSteps.isEmpty, "Unknown step keys: \(unknownSteps.sorted())")
    XCTAssertTrue(unknownState.isEmpty, "Unknown expectedState keys: \(unknownState.sorted())")
    XCTAssertTrue(
      unknownSnap.isEmpty,
      "Unknown expectedSnapshotEvents keys: \(unknownSnap.sorted())"
    )
  }

  // MARK: - Spec Parsing & Wire Encoding Helpers (Zero SwiftProtobuf)

  private static func parseSpecValue(_ raw: Any) -> FirestoreValue {
    if raw is NSNull { return .null }
    if let b = raw as? Bool {
      if let n = raw as? NSNumber, CFGetTypeID(n) == CFBooleanGetTypeID() {
        return .boolean(b)
      }
    }
    if let n = raw as? NSNumber {
      if CFGetTypeID(n) == CFBooleanGetTypeID() {
        return .boolean(n.boolValue)
      }
      let d = n.doubleValue
      if d.rounded() == d && d >= Double(Int64.min) && d < 9_223_372_036_854_775_808.0 {
        return .integer(n.int64Value)
      }
      return .double(d)
    }
    if let s = raw as? String { return .string(s) }
    if let arr = raw as? [Any] { return .array(arr.map(parseSpecValue)) }
    if let dict = raw as? [String: Any] {
      if dict.count == 1, let decObj = dict["__decimal128__"] as? [String: Any],
         let decStr = decObj["stringValue"] as? String {
        return .decimal128(decStr)
      }
      var out: [RawUTF8Key: FirestoreValue] = [:]
      for (k, v) in dict {
        out[RawUTF8Key(k)] = parseSpecValue(v)
      }
      return .map(out)
    }
    return .null
  }

  private static func parseSpecDataAndTransforms(_ raw: Any) -> (data: ObjectValue, mask: Set<
    FieldPath
  >, transforms: [FieldTransform]) {
    guard let dict = raw as? [String: Any] else { return (ObjectValue(), [], []) }
    var obj = ObjectValue()
    var mask: Set<FieldPath> = []
    var transforms: [FieldTransform] = []
    for (k, v) in dict {
      let fp = FieldPath(dotted: k)
      if let s = v as? String, s == "<DELETE>" {
        mask.insert(fp)
      } else if let vDict = v as? [String: Any], let method = vDict["_methodName"] as? String {
        switch method {
        case "serverTimestamp":
          transforms.append(FieldTransform(fieldPath: fp, operation: .serverTimestamp))
        case "increment":
          if let opRaw = vDict["_operand"] {
            transforms.append(FieldTransform(
              fieldPath: fp,
              operation: .increment(parseSpecValue(opRaw))
            ))
          }
        case "arrayUnion":
          let elems = ((vDict["_elements"] as? [Any]) ?? []).map(parseSpecValue)
          transforms.append(FieldTransform(fieldPath: fp, operation: .arrayUnion(elems)))
        case "arrayRemove":
          let elems = ((vDict["_elements"] as? [Any]) ?? []).map(parseSpecValue)
          transforms.append(FieldTransform(fieldPath: fp, operation: .arrayRemove(elems)))
        default:
          obj.set(parseSpecValue(v), at: fp)
          mask.insert(fp)
        }
      } else {
        obj.set(parseSpecValue(v), at: fp)
        mask.insert(fp)
      }
    }
    return (obj, mask, transforms)
  }

  private static func parseSpecQuery(_ raw: Any) -> Query {
    if let pathStr = raw as? String {
      return Query(path: ResourcePath(canonical: pathStr))
    }
    guard let dict = raw as? [String: Any] else { return Query() }
    let path = ResourcePath(canonical: (dict["path"] as? String) ?? "")
    let cgroup = dict["collectionGroup"] as? String
    var filters: [Filter] = []
    if let rawFilters = dict["filters"] as? [[Any]] {
      for f in rawFilters where f.count == 3 {
        if let field = f[0] as? String, let opStr = f[1] as? String,
           let op = FilterOperator(rawValue: opStr) {
          filters.append(.field(FieldPath(dotted: field), op, parseSpecValue(f[2])))
        }
      }
    }
    var orderBy: [OrderBy] = []
    if let rawOrders = dict["orderBys"] as? [[String]] {
      for o in rawOrders where o.count == 2 {
        orderBy.append(OrderBy(
          field: FieldPath(dotted: o[0]),
          direction: o[1] == "desc" ? .descending : .ascending
        ))
      }
    }
    let limit = (dict["limit"] as? NSNumber)?.intValue
    let limitType: Query
      .LimitType = ((dict["limitType"] as? String) == "LimitToLast") ? .last : .first
    return Query(
      path: path,
      collectionGroup: cgroup,
      filters: filters,
      orderBy: orderBy,
      limit: limit,
      limitType: limitType
    )
  }

  private static func timestampFromMicros(_ micros: Int64) -> Timestamp {
    Timestamp(seconds: micros / 1_000_000, nanoseconds: Int32((micros % 1_000_000) * 1000))
  }

  private static func parseExpectedDocumentChange(_ jsonDoc: [String: Any],
                                                  type: DocumentChange
                                                    .ChangeType) -> ExpectedDocumentChange {
    let keyStr = (jsonDoc["key"] as? String) ?? ""
    let key = DocumentKey(canonical: keyStr)
    let rawVal = jsonDoc["value"] as Any
    let parsedVal = parseSpecValue(rawVal)
    let fields: [RawUTF8Key: FirestoreValue]
    if case let .map(map) = parsedVal {
      fields = map
    } else {
      fields = [:]
    }
    let options = (jsonDoc["options"] as? [String: Any]) ?? [:]
    let hasLocal = (options["hasLocalMutations"] as? Bool) ?? false
    let hasCommitted = (options["hasCommittedMutations"] as? Bool) ?? false
    let versionMicros = (jsonDoc["version"] as? NSNumber)?.int64Value ?? 0
    // Mirrors FSTSpecTests.mm:502-508: SetHasLocalMutations resets version to zero.
    let expectedVersion: SnapshotVersion = hasLocal ? .zero : timestampFromMicros(versionMicros)
    let expectedSyncState: MutableDocument.DocumentSyncState
    if hasLocal {
      expectedSyncState = .hasLocalMutations
    } else if hasCommitted {
      expectedSyncState = .hasCommittedMutations
    } else {
      expectedSyncState = .synced
    }
    return ExpectedDocumentChange(
      type: type,
      key: key,
      data: ObjectValue(fields),
      version: expectedVersion,
      hasLocalMutations: hasLocal,
      hasCommittedMutations: hasCommitted,
      syncState: expectedSyncState
    )
  }

  private static func targetPurposeFromWireLabel(_ label: String?) -> String {
    guard let label, !label.isEmpty else {
      return "TargetPurposeListen"
    }
    switch label {
    case "existence-filter-mismatch":
      return "TargetPurposeExistenceFilterMismatch"
    case "existence-filter-mismatch-bloom":
      return "TargetPurposeExistenceFilterMismatchBloom"
    case "limbo-document":
      return "TargetPurposeLimboResolution"
    default:
      return "UnknownWireLabel(\(label))"
    }
  }

  private static func extractTargetQueryOrDocumentsPayload(from targetBytes: Data) throws -> (
    queryBytes: Data?,
    documentsBytes: Data?
  ) {
    var r = ProtobufReader(targetBytes)
    var queryBytes: Data? = nil
    var documentsBytes: Data? = nil
    while let (fn, wt) = try r.nextTag() {
      switch fn {
      case 2:
        try r.expectWireType(wt, .lengthDelimited)
        queryBytes = try r.readBytes()
      case 3:
        try r.expectWireType(wt, .lengthDelimited)
        documentsBytes = try r.readBytes()
      default:
        try r.skip(wireType: wt)
      }
    }
    return (queryBytes, documentsBytes)
  }

  private static func decodeListenRequestBytes(_ data: Data) throws -> DecodedListenRequest {
    var r = ProtobufReader(data)
    var targetID: Int32? = nil
    var queryBytes: Data? = nil
    var documentsBytes: Data? = nil
    var resumeToken = Data()
    var readTime: SnapshotVersion? = nil
    var expectedCount: Int32? = nil
    var removeTargetID: Int32? = nil
    var labels: [String: String] = [:]

    while let (fn, wt) = try r.nextTag() {
      switch fn {
      case 2: // add_target (google.firestore.v1.Target)
        try r.expectWireType(wt, .lengthDelimited)
        var t = try r.readSubmessage()
        var tid: Int32 = 0
        while let (tfn, twt) = try t.nextTag() {
          switch tfn {
          case 2:
            try t.expectWireType(twt, .lengthDelimited)
            queryBytes = try t.readBytes()
          case 3:
            try t.expectWireType(twt, .lengthDelimited)
            documentsBytes = try t.readBytes()
          case 4:
            try t.expectWireType(twt, .lengthDelimited)
            resumeToken = try t.readBytes()
          case 5:
            try t.expectWireType(twt, .varint)
            tid = try t.readInt32()
          case 11:
            try t.expectWireType(twt, .lengthDelimited)
            var ts = try t.readSubmessage()
            readTime = try serializer.readTimestamp(from: &ts)
          case 12:
            try t.expectWireType(twt, .lengthDelimited)
            var ec = try t.readSubmessage()
            var count: Int32 = 0
            while let (efn, ewt) = try ec.nextTag() {
              if efn == 1 {
                try ec.expectWireType(ewt, .varint)
                count = try ec.readInt32()
              } else {
                try ec.skip(wireType: ewt)
              }
            }
            expectedCount = count
          default:
            try t.skip(wireType: twt)
          }
        }
        targetID = tid
      case 3: // remove_target
        try r.expectWireType(wt, .varint)
        removeTargetID = try r.readInt32()
      case 4: // labels (map<string, string>)
        try r.expectWireType(wt, .lengthDelimited)
        var entry = try r.readSubmessage()
        var key = ""
        var val = ""
        while let (lfn, lwt) = try entry.nextTag() {
          switch lfn {
          case 1:
            try entry.expectWireType(lwt, .lengthDelimited)
            key = try entry.readString()
          case 2:
            try entry.expectWireType(lwt, .lengthDelimited)
            val = try entry.readString()
          default:
            try entry.skip(wireType: lwt)
          }
        }
        labels[key] = val
      default:
        try r.skip(wireType: wt)
      }
    }

    if let tid = targetID {
      return .addTarget(
        WireListenTarget(
          targetID: tid,
          queryBytes: queryBytes,
          documentsBytes: documentsBytes,
          resumeToken: resumeToken,
          readTime: readTime,
          expectedCount: expectedCount,
          targetPurpose: targetPurposeFromWireLabel(labels["goog-listen-tags"])
        )
      )
    }
    if let rem = removeTargetID {
      return .removeTarget(rem)
    }
    return .empty
  }

  private static func encodeTargetChangeListenResponse(typeRaw: Int32,
                                                       targetIDs: [Int32] = [],
                                                       resumeToken: Data = Data(),
                                                       readTimeMicros: Int64? = nil,
                                                       cause: (code: Int32,
                                                               message: String)? = nil) -> Data {
    var w = ProtobufWriter()
    w.writeMessage(fieldNumber: 2) { tc in
      tc.writeEnum(fieldNumber: 1, rawValue: typeRaw)
      tc.writePackedInt32(fieldNumber: 2, values: targetIDs)
      if let cause {
        tc.writeMessage(fieldNumber: 3) { st in
          st.writeInt32(fieldNumber: 1, value: cause.code)
          st.writeString(fieldNumber: 2, value: cause.message)
        }
      }
      tc.writeBytes(fieldNumber: 4, value: resumeToken)
      if let readTimeMicros {
        let ts = timestampFromMicros(readTimeMicros)
        tc.writeMessage(fieldNumber: 6) { serializer.writeTimestamp(ts, to: &$0) }
      }
    }
    return w.data
  }

  private static func encodeDocumentChangeListenResponse(key: String,
                                                         versionMicros: Int64,
                                                         fields: [RawUTF8Key: FirestoreValue],
                                                         targetIDs: [Int32],
                                                         removedTargetIDs: [Int32]) throws -> Data {
    var w = ProtobufWriter()
    try w.writeMessage(fieldNumber: 3) { dc in
      try dc.writeMessage(fieldNumber: 1) { docW in
        try serializer.writeDocument(
          key: DocumentKey(canonical: key),
          data: ObjectValue(fields),
          to: &docW
        )
        let ts = timestampFromMicros(versionMicros)
        docW.writeMessage(fieldNumber: 4) { serializer.writeTimestamp(ts, to: &$0) }
      }
      dc.writePackedInt32(fieldNumber: 5, values: targetIDs)
      dc.writePackedInt32(fieldNumber: 6, values: removedTargetIDs)
    }
    return w.data
  }

  private static func encodeDocumentDeleteListenResponse(key: String,
                                                         versionMicros: Int64,
                                                         removedTargetIDs: [Int32]) -> Data {
    var w = ProtobufWriter()
    w.writeMessage(fieldNumber: 4) { dd in
      dd.writeString(fieldNumber: 1, value: dbPrefix + key)
      let ts = timestampFromMicros(versionMicros)
      dd.writeMessage(fieldNumber: 4) { serializer.writeTimestamp(ts, to: &$0) }
      dd.writePackedInt32(fieldNumber: 6, values: removedTargetIDs)
    }
    return w.data
  }

  private static func encodeDocumentRemoveListenResponse(key: String,
                                                         removedTargetIDs: [Int32]) -> Data {
    var w = ProtobufWriter()
    w.writeMessage(fieldNumber: 6) { dr in
      dr.writeString(fieldNumber: 1, value: dbPrefix + key)
      dr.writePackedInt32(fieldNumber: 2, values: removedTargetIDs)
    }
    return w.data
  }

  private static func encodeExistenceFilterListenResponse(targetID: Int32,
                                                          count: Int32,
                                                          bloomBitmap: Data?,
                                                          bloomPadding: Int32,
                                                          bloomHashCount: Int32) -> Data {
    var w = ProtobufWriter()
    w.writeMessage(fieldNumber: 5) { ef in
      ef.writeInt32(fieldNumber: 1, value: targetID)
      ef.writeInt32(fieldNumber: 2, value: count)
      if let bloomBitmap {
        ef.writeMessage(fieldNumber: 3) { bf in
          bf.writeMessage(fieldNumber: 1) { bs in
            bs.writeBytes(fieldNumber: 1, value: bloomBitmap)
            bs.writeInt32(fieldNumber: 2, value: bloomPadding)
          }
          bf.writeInt32(fieldNumber: 2, value: bloomHashCount)
        }
      }
    }
    return w.data
  }

  private static func encodeWriteResponse(versionMicros: Int64,
                                          transformResults: [FirestoreValue]) throws -> Data {
    let ts = timestampFromMicros(versionMicros)
    var w = ProtobufWriter()
    try w.writeMessage(fieldNumber: 3) { wr in
      wr.writeMessage(fieldNumber: 1) { serializer.writeTimestamp(ts, to: &$0) }
      for tr in transformResults {
        try wr.writeMessage(fieldNumber: 2) { try serializer.writeValue(tr, to: &$0) }
      }
    }
    w.writeMessage(fieldNumber: 4) { serializer.writeTimestamp(ts, to: &$0) }
    return w.data
  }

  private func runSpecCase(_ spec: SpecCase, durable: Bool) async throws {
    let tmpDir = FileManager.default.temporaryDirectory
      .appendingPathComponent("firestore-spec-\(UUID().uuidString)", isDirectory: true)
    if durable {
      try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
    }
    defer { if durable { try? FileManager.default.removeItem(at: tmpDir) } }

    let dbURL = tmpDir.appendingPathComponent("spec.sqlite3")
    let useEager = (spec.config["useEagerGCForMemory"] as? Bool) ?? true
    let maxLimbo = (spec.config["maxConcurrentLimboResolutions"] as? NSNumber)?.intValue ?? 100
    let mode: PersistenceMode = durable ? .sqlite(fileURL: dbURL) : .memory(eagerGC: useEager)

    var transport = MockFirestoreTransport()
    var currentUser = User.unauthenticated
    let ackObserver = SpecWriteAckObserver()
    var engine = try FirestoreEngine(
      databaseID: DatabaseID(projectID: "test-project", databaseID: "(default)"),
      persistenceMode: mode,
      initialUser: currentUser,
      transport: transport,
      writeObserver: ackObserver,
      maxConcurrentLimboResolutions: maxLimbo
    )
    try await engine.start()

    let capturedSnapshots = TestLockBox<[(Query, Result<ViewSnapshot, GRPCStatus>)]>([])
    let inSyncCount = TestLockBox<Int>(0)
    let pendingWritesCount = TestLockBox<Int>(0)
    var activeListenerTokensByQuery: [String: [Int32]] = [:]
    var inSyncTokens: [Int32] = []
    var networkEnabled = true

    // Sticky expected state across steps (mirrors FSTSpecTests.mm:1034-1108, reset on restart).
    var expectedActiveLimbo: Set<DocumentKey> = []
    var expectedEnqueuedLimbo: Set<DocumentKey> = []
    var expectedActiveTargets: [Int32: ExpectedActiveTarget] = [:]
    var sentWireTargets: [Int32: WireListenTarget] = [:]
    var processedListenRequestCount = 0

    func drainSentListenRequests() async throws {
      let requests = (await transport.sentRequestsByPath[Self.listenRPCPath]) ?? []
      guard processedListenRequestCount < requests.count else { return }
      for i in processedListenRequestCount ..< requests.count {
        switch try Self.decodeListenRequestBytes(requests[i]) {
        case let .addTarget(wireTarget):
          sentWireTargets[wireTarget.targetID] = wireTarget
        case let .removeTarget(tid):
          sentWireTargets.removeValue(forKey: tid)
        case .empty:
          break
        }
      }
      processedListenRequestCount = requests.count
    }

    func pushListenBytes(_ bytes: Data) async throws {
      let maybeStream = await transport.latestStream(forPath: Self.listenRPCPath)
      let stream = try XCTUnwrap(
        maybeStream,
        "[\(spec.name)] No active Listen stream open on MockFirestoreTransport"
      )
      await stream.pushAndWaitProcessed(.message(bytes))
    }

    func pushWriteBytes(_ bytes: Data) async throws {
      let maybeStream = await transport.latestStream(forPath: Self.writeRPCPath)
      let stream = try XCTUnwrap(
        maybeStream,
        "[\(spec.name)] No active Write stream open on MockFirestoreTransport"
      )
      await stream.pushAndWaitProcessed(.message(bytes))
    }

    for (stepIdx, step) in spec.steps.enumerated() {
      if let listenSpec = step["userListen"] as? [String: Any] {
        let q = Self.parseSpecQuery(listenSpec["query"] as Any)
        let opts = listenSpec["options"] as? [String: Any]
        let source: ListenSource = ((opts?["source"] as? String) == "cache") ? .cache : .default
        let token = try await engine
          .listen(to: q, includeMetadataChanges: true, source: source) { result in
            capturedSnapshots.withLock { $0.append((q, result)) }
          }
        if let expectedTargetID = (listenSpec["targetId"] as? NSNumber)?.int32Value {
          let actualTargetID = await engine.activeTargetData(for: q.toTarget())?.targetID
          if source != .cache {
            XCTAssertEqual(
              actualTargetID, expectedTargetID,
              "[\(spec.name)] step \(stepIdx) userListen targetId mismatch"
            )
          } else if let actualTargetID {
            XCTAssertEqual(
              actualTargetID, expectedTargetID,
              "[\(spec.name)] step \(stepIdx) cache userListen targetId mismatch"
            )
          }
        }
        activeListenerTokensByQuery[q.canonicalID, default: []].append(token)
      }
      if let unlistenArr = step["userUnlisten"] as? [Any], unlistenArr.count >= 2 {
        let q = Self.parseSpecQuery(unlistenArr[1])
        if var stack = activeListenerTokensByQuery[q.canonicalID], !stack.isEmpty {
          let token = stack.removeFirst()
          activeListenerTokensByQuery[q.canonicalID] = stack.isEmpty ? nil : stack
          try await engine.unlisten(token: token)
        } else {
          XCTFail(
            "[\(spec.name)] step \(stepIdx) userUnlisten had no active listener for "
              + "\(q.canonicalID)"
          )
        }
      }
      if let setArr = step["userSet"] as? [Any], setArr.count >= 2,
         let keyStr = setArr[0] as? String {
        let parsed = Self.parseSpecDataAndTransforms(setArr[1])
        _ = try await engine.write([
          .set(
            key: DocumentKey(canonical: keyStr),
            data: parsed.data,
            precondition: .none,
            transforms: parsed.transforms
          ),
        ])
      }
      if let patchArr = step["userPatch"] as? [Any], patchArr.count >= 2,
         let keyStr = patchArr[0] as? String {
        let parsed = Self.parseSpecDataAndTransforms(patchArr[1])
        _ = try await engine.write([
          .patch(
            key: DocumentKey(canonical: keyStr),
            data: parsed.data,
            mask: parsed.mask,
            precondition: .exists(true),
            transforms: parsed.transforms
          ),
        ])
      }
      if let bundleStr = step["loadBundle"] as? String {
        _ = try await engine.loadBundle(Data(bundleStr.utf8))
      }
      if let delKey = step["userDelete"] as? String {
        _ = try await engine.write([.delete(
          key: DocumentKey(canonical: delKey),
          precondition: .none
        )])
      }
      if let targets = step["watchAck"] as? [NSNumber] {
        let bytes = Self.encodeTargetChangeListenResponse(
          typeRaw: 1, // ADD
          targetIDs: targets.map(\.int32Value)
        )
        try await pushListenBytes(bytes)
      }
      if let cur = step["watchCurrent"] as? [Any], cur.count >= 2,
         let targets = cur[0] as? [NSNumber], let tokenStr = cur[1] as? String {
        let bytes = Self.encodeTargetChangeListenResponse(
          typeRaw: 3, // CURRENT
          targetIDs: targets.map(\.int32Value),
          resumeToken: Data(tokenStr.utf8)
        )
        try await pushListenBytes(bytes)
      }
      if let resetTargets = step["watchReset"] as? [NSNumber] {
        let bytes = Self.encodeTargetChangeListenResponse(
          typeRaw: 4, // RESET
          targetIDs: resetTargets.map(\.int32Value)
        )
        try await pushListenBytes(bytes)
      }
      if let rem = step["watchRemove"] as? [String: Any] {
        try await drainSentListenRequests()
        let targets = (rem["targetIds"] as? [NSNumber])?.map(\.int32Value) ?? []
        var cause: (Int32, String)? = nil
        if let c = rem["cause"] as? [String: Any], let code = (c["code"] as? NSNumber)?.int32Value {
          cause = (code, (c["message"] as? String) ?? "")
        }
        if cause != nil {
          // Mirrors FSTMockDatastore.mm:137-148: server-side removal with cause drops the target
          // from the wire active set without the client sending removeTarget back.
          for tid in targets {
            let removed = sentWireTargets.removeValue(forKey: tid)
            XCTAssertNotNil(
              removed,
              "[\(spec.name)] step \(stepIdx) watchRemove(cause:) targeted inactive target \(tid)"
            )
          }
        }
        let bytes = Self.encodeTargetChangeListenResponse(
          typeRaw: 2, // REMOVE
          targetIDs: targets,
          cause: cause
        )
        try await pushListenBytes(bytes)
      }
      if let entity = step["watchEntity"] as? [String: Any] {
        let targets = (entity["targets"] as? [NSNumber])?.map(\.int32Value) ?? []
        let removedTargets = (entity["removedTargets"] as? [NSNumber])?.map(\.int32Value) ?? []
        if let keyOnly = entity["key"] as? String, entity["doc"] == nil, entity["docs"] == nil {
          let bytes = Self.encodeDocumentRemoveListenResponse(
            key: keyOnly,
            removedTargetIDs: removedTargets
          )
          try await pushListenBytes(bytes)
        } else {
          let docs: [[String: Any]]
          if let multi = entity["docs"] as? [[String: Any]] {
            docs = multi
          } else if let single = entity["doc"] as? [String: Any] {
            docs = [single]
          } else {
            docs = []
          }
          for d in docs {
            let key = d["key"] as? String ?? ""
            let ver = (d["version"] as? NSNumber)?.int64Value ?? 0
            if let rawVal = d["value"], !(rawVal is NSNull) {
              let parsed = Self.parseSpecValue(rawVal)
              let fields: [RawUTF8Key: FirestoreValue]
              if case let .map(m) = parsed { fields = m } else { fields = [:] }
              let bytes = try Self.encodeDocumentChangeListenResponse(
                key: key,
                versionMicros: ver,
                fields: fields,
                targetIDs: targets,
                removedTargetIDs: removedTargets
              )
              try await pushListenBytes(bytes)
            } else {
              let bytes = Self.encodeDocumentDeleteListenResponse(
                key: key,
                versionMicros: ver,
                removedTargetIDs: removedTargets
              )
              try await pushListenBytes(bytes)
            }
          }
        }
      }
      if let filter = step["watchFilter"] as? [String: Any] {
        let targets = (filter["targetIds"] as? [NSNumber])?.map(\.int32Value) ?? []
        let keys = (filter["keys"] as? [String]) ?? []
        var bitmap: Data? = nil
        var padding: Int32 = 0
        var hashCount: Int32 = 0
        if let bf = filter["bloomFilter"] as? [String: Any],
           let bits = bf["bits"] as? [String: Any],
           let b64 = bits["bitmap"] as? String,
           let decodedBitmap = Data(base64Encoded: b64) {
          bitmap = decodedBitmap
          padding = (bits["padding"] as? NSNumber)?.int32Value ?? 0
          hashCount = (bf["hashCount"] as? NSNumber)?.int32Value ?? 0
        }
        let bytes = Self.encodeExistenceFilterListenResponse(
          targetID: targets.first ?? 0,
          count: Int32(keys.count),
          bloomBitmap: bitmap,
          bloomPadding: padding,
          bloomHashCount: hashCount
        )
        try await pushListenBytes(bytes)
      }
      if let snap = step["watchSnapshot"] as? [String: Any] {
        let targets = (snap["targetIds"] as? [NSNumber])?.map(\.int32Value) ?? []
        let ver = (snap["version"] as? NSNumber)?.int64Value ?? 0
        let token = (snap["resumeToken"] as? String) ?? ""
        let bytes = Self.encodeTargetChangeListenResponse(
          typeRaw: 0, // NO_CHANGE
          targetIDs: targets,
          resumeToken: Data(token.utf8),
          readTimeMicros: ver
        )
        try await pushListenBytes(bytes)
      }
      if let closeSpec = step["watchStreamClose"] as? [String: Any] {
        try await drainSentListenRequests()
        let err = (closeSpec["error"] as? [String: Any]) ?? [:]
        let code = GRPCStatusCode(rawValue: (err["code"] as? NSNumber)?.int32Value ?? 14) ??
          .unavailable
        let msg = (err["message"] as? String) ?? ""
        if let stream = await transport.latestStream(forPath: Self.listenRPCPath) {
          await stream.pushAndWaitProcessed(.closed(GRPCStatus(code: code, message: msg)))
        } else {
          XCTFail("[\(spec.name)] step \(stepIdx) watchStreamClose had no active Listen stream")
        }
        sentWireTargets.removeAll()
        if (closeSpec["runBackoffTimer"] as? Bool) ?? true {
          try await engine.runTimer("listen_stream_connection_backoff")
        }
      }
      if let ack = step["writeAck"] as? [String: Any] {
        let keepInQueue = (ack["keepInQueue"] as? Bool) ?? false
        XCTAssertFalse(
          keepInQueue,
          "[\(spec.name)] step \(stepIdx) writeAck keepInQueue=true is unsupported on iOS"
        )
        let ver = (ack["version"] as? NSNumber)?.int64Value ?? 0
        var trValues: [FirestoreValue] = []
        if let rawTRs = ack["transformResults"] as? [NSDictionary] {
          let bundleReader = BundleReader(databaseID: DatabaseID(
            projectID: "test-project",
            databaseID: "(default)"
          ))
          for trDict in rawTRs {
            try trValues.append(bundleReader.decodeRESTValue(trDict))
          }
        }
        let bytes = try Self.encodeWriteResponse(versionMicros: ver, transformResults: trValues)
        try await pushWriteBytes(bytes)
      }
      if let fail = step["failWrite"] as? [String: Any] {
        let err = (fail["error"] as? [String: Any]) ?? [:]
        let code = GRPCStatusCode(rawValue: (err["code"] as? NSNumber)?.int32Value ?? 9) ??
          .failedPrecondition
        let msg = (err["message"] as? String) ?? ""
        let keepInQueue = (fail["keepInQueue"] as? Bool) ?? false
        if let batchID = await engine.specFirstInFlightWriteBatchID(),
           let stream = await transport.latestStream(forPath: Self.writeRPCPath) {
          await stream.pushAndWaitProcessed(.closed(GRPCStatus(code: code, message: msg)))
          let stillInQueue = try await engine.specHasPendingMutationBatch(id: batchID)
          XCTAssertEqual(
            stillInQueue, keepInQueue,
            "[\(spec.name)] step \(stepIdx) failWrite keepInQueue=\(keepInQueue) mismatch "
              + "for batch \(batchID)"
          )
        } else {
          XCTFail(
            "[\(spec.name)] step \(stepIdx) failWrite requires active Write stream and batch"
          )
        }
      }
      if let enabled = step["enableNetwork"] as? Bool {
        try await drainSentListenRequests()
        networkEnabled = enabled
        if enabled {
          try await engine.enableNetwork()
        } else {
          try await engine.disableNetwork()
          sentWireTargets.removeAll()
        }
      }
      if let uid = step["changeUser"] {
        try await drainSentListenRequests()
        sentWireTargets.removeAll()
        currentUser = User(uid: uid as? String)
        try await engine.handleUserChange(currentUser)
      }
      if (step["restart"] as? Bool) == true {
        await engine.terminate()
        transport = MockFirestoreTransport()
        activeListenerTokensByQuery.removeAll()
        inSyncTokens.removeAll()
        expectedActiveLimbo.removeAll()
        expectedEnqueuedLimbo.removeAll()
        expectedActiveTargets.removeAll()
        sentWireTargets.removeAll()
        processedListenRequestCount = 0
        _ = ackObserver.drain()
        networkEnabled = true
        engine = try FirestoreEngine(
          databaseID: DatabaseID(projectID: "test-project", databaseID: "(default)"),
          persistenceMode: mode,
          initialUser: currentUser,
          transport: transport,
          writeObserver: ackObserver,
          maxConcurrentLimboResolutions: maxLimbo
        )
        try await engine.start()
      }
      if let timer = step["runTimer"] as? String {
        try await engine.runTimer(timer)
      }
      if let gcLimit = (step["triggerLruGC"] as? NSNumber)?.int64Value {
        _ = try await engine.triggerLruGC(targetByteSize: gcLimit)
      }
      if (step["addSnapshotsInSyncListener"] as? Bool) == true {
        let t = try await engine.addSnapshotsInSyncListener {
          inSyncCount.withLock { $0 += 1 }
        }
        inSyncTokens.append(t)
      }
      if (step["removeSnapshotsInSyncListener"] as? Bool) == true, let t = inSyncTokens.popLast() {
        try await engine.removeSnapshotsInSyncListener(token: t)
      }
      if (step["waitForPendingWrites"] as? Bool) == true {
        try await engine.waitForPendingWrites {
          pendingWritesCount.withLock { $0 += 1 }
        }
      }

      // --- Strict per-step validation (mirrors FSTSpecTests.mm:869-1245) ---
      let expectedSnaps = ((step["expectedSnapshotEvents"] as? [[String: Any]]) ?? []).sorted {
        Self.parseSpecQuery($0["query"] as Any).canonicalID < Self
          .parseSpecQuery($1["query"] as Any).canonicalID
      }
      let actualSnaps = capturedSnapshots.withLock { arr -> [(
        Query,
        Result<ViewSnapshot, GRPCStatus>
      )] in
        let copy = arr
        arr.removeAll()
        return copy
      }.sorted { $0.0.canonicalID < $1.0.canonicalID }
      XCTAssertEqual(
        actualSnaps.count, expectedSnaps.count,
        "[\(spec.name)] step \(stepIdx) snapshot count mismatch"
      )
      for (actual, exp) in zip(actualSnaps, expectedSnaps) {
        let expectedQuery = Self.parseSpecQuery(exp["query"] as Any)
        XCTAssertEqual(
          actual.0.canonicalID, expectedQuery.canonicalID,
          "[\(spec.name)] step \(stepIdx) event query canonicalID mismatch"
        )
        let expectedErr = (exp["errorCode"] as? NSNumber)?.int32Value ?? 0
        switch actual.1 {
        case let .failure(st):
          XCTAssertEqual(
            st.code.rawValue,
            expectedErr,
            "[\(spec.name)] step \(stepIdx) errorCode mismatch"
          )
        case let .success(snap):
          XCTAssertEqual(
            expectedErr,
            0,
            "[\(spec.name)] step \(stepIdx) expected error \(expectedErr)"
          )
          XCTAssertEqual(
            snap.query.canonicalID, expectedQuery.canonicalID,
            "[\(spec.name)] step \(stepIdx) snapshot query canonicalID mismatch"
          )

          let expectedFromCache = (exp["fromCache"] as? Bool) ?? false
          let expectedHasPendingWrites = (exp["hasPendingWrites"] as? Bool) ?? false
          XCTAssertEqual(
            snap.isFromCache, expectedFromCache,
            "[\(spec.name)] step \(stepIdx) fromCache mismatch"
          )
          XCTAssertEqual(
            snap.hasPendingWrites, expectedHasPendingWrites,
            "[\(spec.name)] step \(stepIdx) hasPendingWrites mismatch"
          )

          var expectedChanges: [ExpectedDocumentChange] = []
          for item in (exp["removed"] as? [[String: Any]]) ?? [] {
            expectedChanges.append(Self.parseExpectedDocumentChange(item, type: .removed))
          }
          for item in (exp["added"] as? [[String: Any]]) ?? [] {
            expectedChanges.append(Self.parseExpectedDocumentChange(item, type: .added))
          }
          for item in (exp["modified"] as? [[String: Any]]) ?? [] {
            expectedChanges.append(Self.parseExpectedDocumentChange(item, type: .modified))
          }
          for item in (exp["metadata"] as? [[String: Any]]) ?? [] {
            expectedChanges.append(Self.parseExpectedDocumentChange(item, type: .metadata))
          }

          XCTAssertEqual(
            snap.documentChanges.count, expectedChanges.count,
            "[\(spec.name)] step \(stepIdx) documentChanges count mismatch"
          )
          let actualChangesSorted = snap.documentChanges.sorted {
            if $0.document.key != $1.document.key { return $0.document.key < $1.document.key }
            return $0.type.rawValue < $1.type.rawValue
          }
          let expectedChangesSorted = expectedChanges.sorted {
            if $0.key != $1.key { return $0.key < $1.key }
            return $0.type.rawValue < $1.type.rawValue
          }
          for (actualChange, expectedChange) in zip(actualChangesSorted, expectedChangesSorted) {
            let ctx = "[\(spec.name)] step \(stepIdx) doc \(expectedChange.key.canonicalString)"
            XCTAssertEqual(actualChange.type, expectedChange.type, "\(ctx) change type mismatch")
            XCTAssertEqual(actualChange.document.key, expectedChange.key, "\(ctx) key mismatch")
            XCTAssertEqual(actualChange.document.state, .found, "\(ctx) state mismatch")
            XCTAssertEqual(actualChange.document.data, expectedChange.data, "\(ctx) data mismatch")
            XCTAssertEqual(
              actualChange.document.version,
              expectedChange.version,
              "\(ctx) version mismatch"
            )
            XCTAssertEqual(
              actualChange.document.hasLocalMutations, expectedChange.hasLocalMutations,
              "\(ctx) hasLocalMutations mismatch"
            )
            XCTAssertEqual(
              actualChange.document.hasCommittedMutations, expectedChange.hasCommittedMutations,
              "\(ctx) hasCommittedMutations mismatch"
            )
            XCTAssertEqual(
              actualChange.document.syncState, expectedChange.syncState,
              "\(ctx) syncState mismatch"
            )
          }
        }
      }

      let expectedInSync = (step["expectedSnapshotsInSyncEvents"] as? NSNumber)?.intValue ?? 0
      let actualInSync = inSyncCount.withLock { c -> Int in
        let v = c
        c = 0
        return v
      }
      XCTAssertEqual(
        actualInSync,
        expectedInSync,
        "[\(spec.name)] step \(stepIdx) snapshotsInSync mismatch"
      )

      let expectedPending = (step["expectedWaitForPendingWritesEvents"] as? NSNumber)?.intValue ?? 0
      let actualPending = pendingWritesCount.withLock { c -> Int in
        let v = c
        c = 0
        return v
      }
      XCTAssertEqual(
        actualPending,
        expectedPending,
        "[\(spec.name)] step \(stepIdx) waitForPendingWrites mismatch"
      )

      try await drainSentListenRequests()
      let diag = await engine.diagnostics()

      let expState = (step["expectedState"] as? [String: Any]) ?? [:]
      if let rawActiveLimbo = expState["activeLimboDocs"] as? [String] {
        expectedActiveLimbo = Set(rawActiveLimbo.map { DocumentKey(canonical: $0) })
      }
      if let rawEnqueuedLimbo = expState["enqueuedLimboDocs"] as? [String] {
        expectedEnqueuedLimbo = Set(rawEnqueuedLimbo.map { DocumentKey(canonical: $0) })
      }
      if let expTargets = expState["activeTargets"] as? [String: [String: Any]] {
        var nextTargets: [Int32: ExpectedActiveTarget] = [:]
        for (tidStr, tObj) in expTargets {
          if let tid = Int32(tidStr) {
            let tokStr = (tObj["resumeToken"] as? String) ?? ""
            let rt: SnapshotVersion? = (tObj["readTime"] as? NSNumber).map {
              Self.timestampFromMicros($0.int64Value)
            }
            let rawQueries = (tObj["queries"] as? [Any]) ?? []
            let queries = rawQueries.map { Self.parseSpecQuery($0) }
            let purpose = (tObj["targetPurpose"] as? String) ?? "TargetPurposeListen"
            let expectedCount = (tObj["expectedCount"] as? NSNumber)?.int32Value
            nextTargets[tid] = ExpectedActiveTarget(
              queries: queries,
              resumeToken: Data(tokStr.utf8),
              readTime: rt,
              targetPurpose: purpose,
              expectedCount: expectedCount
            )
          }
        }
        expectedActiveTargets = nextTargets
      }

      XCTAssertEqual(
        diag.activeLimboDocs,
        expectedActiveLimbo,
        "[\(spec.name)] step \(stepIdx) activeLimboDocs mismatch"
      )
      XCTAssertEqual(
        diag.enqueuedLimboDocs,
        expectedEnqueuedLimbo,
        "[\(spec.name)] step \(stepIdx) enqueuedLimboDocs mismatch"
      )

      if let expNumWrites = (expState["numOutstandingWrites"] as? NSNumber)?.intValue {
        XCTAssertEqual(
          diag.numOutstandingWrites,
          expNumWrites,
          "[\(spec.name)] step \(stepIdx) numOutstandingWrites mismatch"
        )
      }
      if let expWatchCount = (expState["watchStreamRequestCount"] as? NSNumber)?.intValue {
        XCTAssertEqual(
          diag.watchStreamRequestCount,
          expWatchCount,
          "[\(spec.name)] step \(stepIdx) watchStreamRequestCount mismatch"
        )
      }
      if let expWriteCount = (expState["writeStreamRequestCount"] as? NSNumber)?.intValue {
        XCTAssertEqual(
          diag.writeStreamRequestCount,
          expWriteCount,
          "[\(spec.name)] step \(stepIdx) writeStreamRequestCount mismatch"
        )
      }
      if networkEnabled {
        XCTAssertEqual(
          diag.activeTargets.count, expectedActiveTargets.count,
          "[\(spec.name)] step \(stepIdx) activeTargets count mismatch"
        )
        XCTAssertEqual(
          sentWireTargets.count, expectedActiveTargets.count,
          "[\(spec.name)] step \(stepIdx) sentWireTargets count mismatch "
            + "(actual=\(sentWireTargets.keys.sorted()) "
            + "expected=\(expectedActiveTargets.keys.sorted()))"
        )
        for (tid, expInfo) in expectedActiveTargets {
          XCTAssertEqual(
            diag.activeTargets[tid], expInfo.resumeToken,
            "[\(spec.name)] step \(stepIdx) target \(tid) resumeToken mismatch"
          )
          XCTAssertEqual(
            diag.activeTargetReadTimes[tid], expInfo.readTime,
            "[\(spec.name)] step \(stepIdx) target \(tid) readTime mismatch"
          )
          guard let wireTarget = sentWireTargets[tid] else {
            XCTFail(
              "[\(spec.name)] step \(stepIdx) target \(tid) missing from sent ListenRequest wire targets"
            )
            continue
          }
          XCTAssertEqual(
            wireTarget.resumeToken, expInfo.resumeToken,
            "[\(spec.name)] step \(stepIdx) target \(tid) wire resumeToken mismatch"
          )
          XCTAssertEqual(
            wireTarget.readTime, expInfo.readTime,
            "[\(spec.name)] step \(stepIdx) target \(tid) wire readTime mismatch"
          )
          for expectedQuery in expInfo.queries {
            let encodedExpected = try Self.serializer.encodeTargetBytes(
              query: expectedQuery,
              targetID: tid
            )
            let expectedPayload = try Self
              .extractTargetQueryOrDocumentsPayload(from: encodedExpected)
            XCTAssertEqual(
              wireTarget.queryBytes, expectedPayload.queryBytes,
              "[\(spec.name)] step \(stepIdx) target \(tid) QueryTarget mismatch for \(expectedQuery.canonicalID)"
            )
            XCTAssertEqual(
              wireTarget.documentsBytes, expectedPayload.documentsBytes,
              "[\(spec.name)] step \(stepIdx) target \(tid) DocumentsTarget mismatch for \(expectedQuery.canonicalID)"
            )
          }
          XCTAssertEqual(
            wireTarget.targetPurpose, expInfo.targetPurpose,
            "[\(spec.name)] step \(stepIdx) target \(tid) targetPurpose mismatch"
          )
          if let expCount = expInfo.expectedCount {
            XCTAssertEqual(
              wireTarget.expectedCount, expCount,
              "[\(spec.name)] step \(stepIdx) target \(tid) expectedCount mismatch"
            )
          } else if expInfo.resumeToken.isEmpty && expInfo.readTime == nil {
            XCTAssertNil(
              wireTarget.expectedCount,
              "[\(spec.name)] step \(stepIdx) target \(tid) unexpected expectedCount "
                + "on non-resumed target"
            )
          }
        }
      } else {
        XCTAssertTrue(
          diag.activeTargets.isEmpty,
          "[\(spec.name)] step \(stepIdx) expected empty diag.activeTargets while offline"
        )
        XCTAssertTrue(
          sentWireTargets.isEmpty,
          "[\(spec.name)] step \(stepIdx) expected empty sentWireTargets while offline"
        )
      }
      let callbacks = ackObserver.drain()
      if let cb = expState["userCallbacks"] as? [String: [String]] {
        let expAck = (cb["acknowledgedDocs"] ?? []).map { DocumentKey(canonical: $0) }
        let expRej = (cb["rejectedDocs"] ?? []).map { DocumentKey(canonical: $0) }
        XCTAssertEqual(
          callbacks.acknowledged,
          expAck,
          "[\(spec.name)] step \(stepIdx) acknowledgedDocs mismatch"
        )
        XCTAssertEqual(
          callbacks.rejected,
          expRej,
          "[\(spec.name)] step \(stepIdx) rejectedDocs mismatch"
        )
      } else {
        XCTAssertEqual(
          callbacks.acknowledged,
          [],
          "[\(spec.name)] step \(stepIdx) unexpected acknowledgedDocs"
        )
        XCTAssertEqual(
          callbacks.rejected,
          [],
          "[\(spec.name)] step \(stepIdx) unexpected rejectedDocs"
        )
      }
    }

    await engine.terminate()
  }

  func testExecuteAll180DurableSQLiteLRUSpecCasesThroughProtobufTransport() async throws {
    let cases = try loadCoreSpecCases().filter { !$0.tags.contains("eager-gc") }
    XCTAssertEqual(cases.count, 180)
    for spec in cases {
      try await runSpecCase(spec, durable: true)
    }
  }

  func testExecuteAll178MemoryPersistenceSpecCasesThroughProtobufTransport() async throws {
    let cases = try loadCoreSpecCases().filter { !$0.tags.contains("durable-persistence") }
    XCTAssertEqual(cases.count, 178)
    for spec in cases {
      try await runSpecCase(spec, durable: false)
    }
  }
}

private extension FirestoreClient {
  func specFirstInFlightWriteBatchID() -> Int32? {
    remoteStore.writeStream.inFlightBatchIDs.first
  }

  func specHasPendingMutationBatch(id: Int32) throws -> Bool {
    try localStore.mutationQueue.lookupMutationBatch(id) != nil
  }
}
