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
@testable import FirestoreTransport
import Foundation
import SQLite3
import XCTest

// MARK: - Local & SQLite Pass-2 Audit Helpers

/// Thread-safe SQL statement collector for `SQLitePersistence.installSQLTrace`.
// SAFETY: All reads and writes to `statements` are serialized under `lock`.
private final class Pass2SQLTraceCollector: @unchecked Sendable {
  private let lock = NSLock()
  private var statements: [String] = []

  func record(_ sql: String) {
    lock.lock()
    statements.append(sql.trimmingCharacters(in: .whitespacesAndNewlines))
    lock.unlock()
  }

  func snapshot() -> [String] {
    lock.lock()
    defer { lock.unlock() }
    return statements
  }

  func clear() {
    lock.lock()
    statements.removeAll()
    lock.unlock()
  }
}

/// Captures a deallocation event for `installSQLTrace` box-lifetime checks.
// SAFETY: `flag` is protected by `lock`.
private final class Pass2DeinitFlag: @unchecked Sendable {
  private let lock = NSLock()
  private var didDeinit = false

  func markDeinit() {
    lock.lock()
    didDeinit = true
    lock.unlock()
  }

  var isDeinitialized: Bool {
    lock.lock()
    defer { lock.unlock() }
    return didDeinit
  }
}

private final class Pass2TraceSentinel: Sendable {
  let flag: Pass2DeinitFlag

  init(flag: Pass2DeinitFlag) {
    self.flag = flag
  }

  deinit {
    flag.markDeinit()
  }
}

/// Actor-isolated inspection helpers for `FirestoreClient` under Swift 6 strict concurrency.
private extension FirestoreClient {
  func pass2TargetID(for target: Target) -> Int32? {
    activeTargetDataByID.values.first(where: { $0.target == target })?.targetID
  }

  func pass2RemoteDocExists(_ key: DocumentKey) throws -> Bool {
    try localStore.backend.remoteDocumentCache.get(key).isFoundDocument
  }

  func pass2AllRemoteKeys() throws -> Set<DocumentKey> {
    try Set(localStore.backend.remoteDocumentCache.allKeys())
  }
}

// MARK: - Pass 2 Local & SQLite Audit Regression Suite

final class Pass2LocalAndSQLiteAuditTests: XCTestCase {
  private let testDatabaseID = DatabaseID(
    projectID: "pass2-local-audit",
    databaseID: "(default)"
  )

  private func cleanupSQLiteFiles(at dbURL: URL) {
    for suffix in ["", "-wal", "-shm"] {
      try? FileManager.default.removeItem(atPath: dbURL.path + suffix)
    }
  }

  private func makeSQLiteLocalStore(fileURL: URL? = nil,
                                    user: User = User(uid: "userA")) throws
    -> (store: LocalStore, sqlite: SQLitePersistence) {
    let sqlite = try SQLitePersistence(fileURL: fileURL)
    let store = LocalStore(
      persistence: sqlite,
      initialUser: user,
      databaseID: testDatabaseID
    )
    return (store, sqlite)
  }

  private func makeFoundDoc(_ canonicalPath: String,
                            fields: [String: FirestoreValue],
                            versionSeconds: Int64,
                            readTimeSeconds: Int64? = nil,
                            syncState: MutableDocument
                              .DocumentSyncState = .synced) -> MutableDocument {
    let ver = Timestamp(seconds: versionSeconds, nanoseconds: 0)
    let rt = Timestamp(seconds: readTimeSeconds ?? versionSeconds, nanoseconds: 0)
    return MutableDocument(
      key: DocumentKey(canonical: canonicalPath),
      state: .found,
      version: ver,
      readTime: rt,
      data: ObjectValue(stringKeyed: fields),
      syncState: syncState
    )
  }

  private func bindRawUTF8(_ stmt: OpaquePointer,
                           index: Int32,
                           _ value: String) {
    let bytes = Array(value.utf8)
    bytes.withUnsafeBufferPointer { buf in
      let ptr = buf.baseAddress.map { UnsafeRawPointer($0).assumingMemoryBound(to: CChar.self) }
      _ = sqlite3_bind_text(
        stmt,
        index,
        ptr,
        Int32(buf.count),
        SQLitePersistence.transientDestructor
      )
    }
  }

  private func bindRawBlob(_ stmt: OpaquePointer,
                           index: Int32,
                           _ value: Data) {
    if value.isEmpty {
      _ = sqlite3_bind_zeroblob(stmt, index, 0)
      return
    }
    value.withUnsafeBytes { raw in
      _ = sqlite3_bind_blob(
        stmt,
        index,
        raw.baseAddress,
        Int32(raw.count),
        SQLitePersistence.transientDestructor
      )
    }
  }

  private static func encodeWatchTargetChange(type: WatchTargetChangeType,
                                              targetIDs: [Int32] = [],
                                              resumeToken: Data = Data(),
                                              readTime: SnapshotVersion = .zero,
                                              serializer: FirestoreSerializer) -> Data {
    var outer = ProtobufWriter()
    outer.writeMessage(fieldNumber: 2) { tc in
      tc.writeEnum(fieldNumber: 1, rawValue: type.rawValue)
      for tid in targetIDs {
        tc.writeInt32(fieldNumber: 2, value: tid)
      }
      if !resumeToken.isEmpty {
        tc.writeBytes(fieldNumber: 4, value: resumeToken)
      }
      if readTime != .zero {
        tc.writeMessage(fieldNumber: 6) { ts in
          serializer.writeTimestamp(readTime, to: &ts)
        }
      }
    }
    return outer.data
  }

  private static func encodeWatchDocumentChange(key: DocumentKey,
                                                fields: [String: FirestoreValue],
                                                updateTime: SnapshotVersion,
                                                targetIDs: [Int32] = [],
                                                removedTargetIDs: [Int32] = [],
                                                serializer: FirestoreSerializer) throws -> Data {
    var outer = ProtobufWriter()
    try outer.writeMessage(fieldNumber: 3) { dc in
      try dc.writeMessage(fieldNumber: 1) { docW in
        try serializer.writeDocument(
          key: key,
          data: ObjectValue(stringKeyed: fields),
          to: &docW
        )
        docW.writeMessage(fieldNumber: 4) { tsW in
          serializer.writeTimestamp(updateTime, to: &tsW)
        }
      }
      for tid in targetIDs {
        dc.writeInt32(fieldNumber: 5, value: tid)
      }
      for rtid in removedTargetIDs {
        dc.writeInt32(fieldNumber: 6, value: rtid)
      }
    }
    return outer.data
  }

  private func analyzeWriteTransactions(in sqls: [String])
    -> (beginImmediateCount: Int, autocommitWrites: [
      String
    ]) {
    var inWriteTx = false
    var beginCount = 0
    var autocommitWrites: [String] = []
    for sql in sqls {
      let upper = sql.uppercased()
      if upper.hasPrefix("BEGIN IMMEDIATE") {
        inWriteTx = true
        beginCount += 1
      } else if upper.hasPrefix("COMMIT")
        || (upper.hasPrefix("ROLLBACK") && !upper.hasPrefix("ROLLBACK TO")) {
        inWriteTx = false
      } else if upper.hasPrefix("INSERT")
        || upper.hasPrefix("UPDATE")
        || upper.hasPrefix("DELETE") {
        if !inWriteTx {
          autocommitWrites.append(sql)
        }
      }
    }
    return (beginCount, autocommitWrites)
  }

  private func extractHotCacheNode(from cache: SQLiteRemoteDocumentCache,
                                   field: String) -> AnyObject? {
    let cacheMirror = Mirror(reflecting: cache)
    guard let hotCacheVal = cacheMirror.children
      .first(where: { $0.label == "hotCache" })?.value
    else {
      return nil
    }
    let lruMirror = Mirror(reflecting: hotCacheVal)
    guard let nodeOptVal = lruMirror.children
      .first(where: { $0.label == field })?.value
    else {
      return nil
    }
    let optMirror = Mirror(reflecting: nodeOptVal)
    guard optMirror.displayStyle == .optional,
          let unwrapped = optMirror.children.first?.value,
          Mirror(reflecting: unwrapped).displayStyle == .class
    else {
      return nil
    }
    return unwrapped as AnyObject
  }

  private func readLocalSourceFile(_ relativePath: String) throws -> String {
    let url = AuditPaths.swiftRewriteRoot
      .appendingPathComponent("Sources/FirestoreCore/Local")
      .appendingPathComponent(relativePath)
    return try String(contentsOf: url, encoding: .utf8)
  }

  private func findUndocumentedPublicDeclarations(in relativePath: String) throws -> [String] {
    let source = try readLocalSourceFile(relativePath)
    let lines = source.components(separatedBy: "\n")
    var undocumented: [String] = []
    for idx in 0 ..< lines.count {
      let trimmed = lines[idx].trimmingCharacters(in: .whitespaces)
      guard trimmed.hasPrefix("public ") else { continue }
      if trimmed.hasPrefix("public extension ")
        || trimmed.hasPrefix("public static func == ")
        || trimmed.hasPrefix("public static func < ")
        || trimmed.hasPrefix("public func hash(") {
        continue
      }
      var hasDocC = false
      var j = idx - 1
      while j >= 0 {
        let prev = lines[j].trimmingCharacters(in: .whitespaces)
        if prev.hasPrefix("///") {
          hasDocC = true
          break
        }
        if prev.hasPrefix("@")
          || (prev.hasPrefix("//") && !prev.hasPrefix("// MARK:") && !prev.hasPrefix("///")) {
          j -= 1
          continue
        }
        break
      }
      if !hasDocC {
        undocumented.append("\(relativePath):\(idx + 1): \(trimmed)")
      }
    }
    return undocumented
  }

  // MARK: - P0-01: Composite Index Matching and SQL LIMIT Pushdown Correctness

  func testP0_01a_mismatchedInequalityOrderByDoesNotUseWrongIndex() throws {
    let docs = [
      makeFoundDoc(
        "items/d1",
        fields: ["a": .integer(100), "b": .integer(10)],
        versionSeconds: 10
      ),
      makeFoundDoc(
        "items/d2",
        fields: ["a": .integer(10), "b": .integer(20)],
        versionSeconds: 11
      ),
      makeFoundDoc(
        "items/d3",
        fields: ["a": .integer(50), "b": .integer(30)],
        versionSeconds: 12
      ),
    ]
    let query = Query(
      path: ResourcePath(["items"]),
      filters: [.field(FieldPath(["b"]), .greaterThan, .integer(5))],
      orderBy: [OrderBy(field: FieldPath(["a"]), direction: .ascending)],
      limit: 1
    )

    // Case 1: index (b DESC) must not satisfy `WHERE b > 5 ORDER BY a ASC LIMIT 1`.
    do {
      let (store, sqlite) = try makeSQLiteLocalStore()
      defer { sqlite.close() }
      try store.applyRemoteDocuments(docs, snapshotVersion: Timestamp(seconds: 20, nanoseconds: 0))
      try store.addCompositeIndex(
        FieldIndex(
          collectionGroup: "items",
          segments: [FieldIndexSegment(fieldPath: FieldPath(["b"]), kind: .descending)]
        )
      )
      _ = try store.backfillIndexes()

      let results = try store.executeQuery(query)
      XCTAssertEqual(
        results.map(\.key),
        [DocumentKey(canonical: "items/d2")],
        "Index (b DESC) must not return top doc ordered by b when query orders by a ASC"
      )
    }

    // Case 2: index (b ASC, a ASC) must not satisfy `WHERE b > 5 ORDER BY a ASC LIMIT 1`.
    do {
      let (store, sqlite) = try makeSQLiteLocalStore()
      defer { sqlite.close() }
      try store.applyRemoteDocuments(docs, snapshotVersion: Timestamp(seconds: 20, nanoseconds: 0))
      try store.addCompositeIndex(
        FieldIndex(
          collectionGroup: "items",
          segments: [
            FieldIndexSegment(fieldPath: FieldPath(["b"]), kind: .ascending),
            FieldIndexSegment(fieldPath: FieldPath(["a"]), kind: .ascending),
          ]
        )
      )
      _ = try store.backfillIndexes()

      let results = try store.executeQuery(query)
      XCTAssertEqual(
        results.map(\.key),
        [DocumentKey(canonical: "items/d2")],
        "Index (b ASC, a ASC) must not return smallest b when query orders by a ASC"
      )
    }
  }

  func testP0_01b_partialEqualityIndexWithUnindexedOrderByAndLimit() throws {
    let (store, sqlite) = try makeSQLiteLocalStore()
    defer { sqlite.close() }

    let docs = [
      makeFoundDoc(
        "tasks/a",
        fields: ["status": .string("open"), "priority": .integer(30)],
        versionSeconds: 10
      ),
      makeFoundDoc(
        "tasks/b",
        fields: ["status": .string("open"), "priority": .integer(20)],
        versionSeconds: 11
      ),
      makeFoundDoc(
        "tasks/c",
        fields: ["status": .string("open"), "priority": .integer(10)],
        versionSeconds: 12
      ),
    ]
    try store.applyRemoteDocuments(docs, snapshotVersion: Timestamp(seconds: 20, nanoseconds: 0))
    try store.addCompositeIndex(
      FieldIndex(
        collectionGroup: "tasks",
        segments: [FieldIndexSegment(fieldPath: FieldPath(["status"]), kind: .ascending)]
      )
    )
    _ = try store.backfillIndexes()

    let query = Query(
      path: ResourcePath(["tasks"]),
      filters: [.field(FieldPath(["status"]), .equal, .string("open"))],
      orderBy: [OrderBy(field: FieldPath(["priority"]), direction: .ascending)],
      limit: 2
    )
    let results = try store.executeQuery(query)
    XCTAssertEqual(
      results.map(\.key),
      [DocumentKey(canonical: "tasks/c"), DocumentKey(canonical: "tasks/b")],
      "Partial equality index (status ASC) must not push SQL LIMIT when priority is unindexed"
    )
  }

  func testP0_01c_partialPrefixIndexWithTrailingUnindexedOrderByAndLimit() throws {
    let (store, sqlite) = try makeSQLiteLocalStore()
    defer { sqlite.close() }

    let docs = [
      makeFoundDoc(
        "tasks/a",
        fields: ["cat": .string("c"), "score": .integer(10), "priority": .integer(30)],
        versionSeconds: 10
      ),
      makeFoundDoc(
        "tasks/b",
        fields: ["cat": .string("c"), "score": .integer(10), "priority": .integer(20)],
        versionSeconds: 11
      ),
      makeFoundDoc(
        "tasks/c",
        fields: ["cat": .string("c"), "score": .integer(10), "priority": .integer(10)],
        versionSeconds: 12
      ),
    ]
    try store.applyRemoteDocuments(docs, snapshotVersion: Timestamp(seconds: 20, nanoseconds: 0))
    try store.addCompositeIndex(
      FieldIndex(
        collectionGroup: "tasks",
        segments: [
          FieldIndexSegment(fieldPath: FieldPath(["cat"]), kind: .ascending),
          FieldIndexSegment(fieldPath: FieldPath(["score"]), kind: .ascending),
        ]
      )
    )
    _ = try store.backfillIndexes()

    let query = Query(
      path: ResourcePath(["tasks"]),
      filters: [
        .field(FieldPath(["cat"]), .equal, .string("c")),
        .field(FieldPath(["score"]), .greaterThanOrEqual, .integer(10)),
      ],
      orderBy: [
        OrderBy(field: FieldPath(["score"]), direction: .ascending),
        OrderBy(field: FieldPath(["priority"]), direction: .ascending),
      ],
      limit: 2
    )
    let results = try store.executeQuery(query)
    XCTAssertEqual(
      results.map(\.key),
      [DocumentKey(canonical: "tasks/c"), DocumentKey(canonical: "tasks/b")],
      "Partial prefix index (cat ASC, score ASC) must not drop tied score docs with lower priority"
    )
  }

  func testP0_01d_fullDescendingIndexAndArrayContainsOrderByNameDescTieBreaks() throws {
    let (store, sqlite) = try makeSQLiteLocalStore()
    defer { sqlite.close() }

    // Part 1: full descending index (cat ASC, score DESC) with tied score == 100 and LIMIT 2.
    let tiedDocs = [
      makeFoundDoc(
        "items/doc_a",
        fields: ["cat": .string("c"), "score": .integer(100)],
        versionSeconds: 10
      ),
      makeFoundDoc(
        "items/doc_b",
        fields: ["cat": .string("c"), "score": .integer(100)],
        versionSeconds: 11
      ),
      makeFoundDoc(
        "items/doc_c",
        fields: ["cat": .string("c"), "score": .integer(100)],
        versionSeconds: 12
      ),
    ]
    try store.applyRemoteDocuments(
      tiedDocs,
      snapshotVersion: Timestamp(seconds: 20, nanoseconds: 0)
    )
    try store.addCompositeIndex(
      FieldIndex(
        collectionGroup: "items",
        segments: [
          FieldIndexSegment(fieldPath: FieldPath(["cat"]), kind: .ascending),
          FieldIndexSegment(fieldPath: FieldPath(["score"]), kind: .descending),
        ]
      )
    )
    _ = try store.backfillIndexes()

    let descQuery = Query(
      path: ResourcePath(["items"]),
      filters: [.field(FieldPath(["cat"]), .equal, .string("c"))],
      orderBy: [OrderBy(field: FieldPath(["score"]), direction: .descending)],
      limit: 2
    )
    let descResults = try store.executeQuery(descQuery)
    XCTAssertEqual(
      descResults.map(\.key),
      [DocumentKey(canonical: "items/doc_c"), DocumentKey(canonical: "items/doc_b")],
      "Descending index tie-breaks must order document_key DESC and return [doc_c, doc_b]"
    )

    // Part 2: (tags CONTAINS) index with ORDER BY __name__ DESC LIMIT 1.
    let articleDocs = [
      makeFoundDoc(
        "articles/a",
        fields: ["tags": .array([.string("swift")])],
        versionSeconds: 30
      ),
      makeFoundDoc(
        "articles/b",
        fields: ["tags": .array([.string("swift")])],
        versionSeconds: 31
      ),
      makeFoundDoc(
        "articles/c",
        fields: ["tags": .array([.string("swift")])],
        versionSeconds: 32
      ),
    ]
    try store.applyRemoteDocuments(
      articleDocs,
      snapshotVersion: Timestamp(seconds: 40, nanoseconds: 0)
    )
    try store.addCompositeIndex(
      FieldIndex(
        collectionGroup: "articles",
        segments: [FieldIndexSegment(fieldPath: FieldPath(["tags"]), kind: .contains)]
      )
    )
    _ = try store.backfillIndexes()

    let containsDescQuery = Query(
      path: ResourcePath(["articles"]),
      filters: [.field(FieldPath(["tags"]), .arrayContains, .string("swift"))],
      orderBy: [OrderBy(field: .keyFieldPath, direction: .descending)],
      limit: 1
    )
    let containsResults = try store.executeQuery(containsDescQuery)
    XCTAssertEqual(
      containsResults.map(\.key),
      [DocumentKey(canonical: "articles/c")],
      "CONTAINS index with ORDER BY __name__ DESC LIMIT 1 must return articles/c"
    )
  }

  func testP0_01e_numericIDTieBreakUnderLimitAndFullOverPartialIndexPreference() throws {
    // Part 1: numeric __id<int64>__ tie-break (__id2__ < __id10__) under LIMIT 1.
    do {
      let (store, sqlite) = try makeSQLiteLocalStore()
      defer { sqlite.close() }

      let docs = [
        makeFoundDoc(
          "items/__id10__",
          fields: ["cat": .string("c"), "score": .integer(100)],
          versionSeconds: 10
        ),
        makeFoundDoc(
          "items/__id2__",
          fields: ["cat": .string("c"), "score": .integer(100)],
          versionSeconds: 11
        ),
      ]
      try store.applyRemoteDocuments(docs, snapshotVersion: Timestamp(seconds: 20, nanoseconds: 0))
      try store.addCompositeIndex(
        FieldIndex(
          collectionGroup: "items",
          segments: [
            FieldIndexSegment(fieldPath: FieldPath(["cat"]), kind: .ascending),
            FieldIndexSegment(fieldPath: FieldPath(["score"]), kind: .ascending),
          ]
        )
      )
      _ = try store.backfillIndexes()

      let query = Query(
        path: ResourcePath(["items"]),
        filters: [.field(FieldPath(["cat"]), .equal, .string("c"))],
        orderBy: [OrderBy(field: FieldPath(["score"]), direction: .ascending)],
        limit: 1
      )
      let results = try store.executeQuery(query)
      XCTAssertEqual(
        results.map(\.key),
        [DocumentKey(canonical: "items/__id2__")],
        "Numeric __id2__ sorts before __id10__ under ResourcePath.compare and must win LIMIT 1"
      )
    }

    // Part 2: matchingIndex must prefer a full composite index over an earlier partial index.
    do {
      let (store, sqlite) = try makeSQLiteLocalStore()
      defer { sqlite.close() }

      let docs = [
        makeFoundDoc(
          "items/a",
          fields: ["cat": .string("c"), "score": .integer(30)],
          versionSeconds: 10
        ),
        makeFoundDoc(
          "items/b",
          fields: ["cat": .string("c"), "score": .integer(20)],
          versionSeconds: 11
        ),
        makeFoundDoc(
          "items/c",
          fields: ["cat": .string("c"), "score": .integer(10)],
          versionSeconds: 12
        ),
      ]
      try store.applyRemoteDocuments(docs, snapshotVersion: Timestamp(seconds: 20, nanoseconds: 0))
      // Register the partial index FIRST, then the full composite index SECOND.
      try store.configureCompositeIndexes([
        FieldIndex(
          collectionGroup: "items",
          segments: [FieldIndexSegment(fieldPath: FieldPath(["cat"]), kind: .ascending)]
        ),
        FieldIndex(
          collectionGroup: "items",
          segments: [
            FieldIndexSegment(fieldPath: FieldPath(["cat"]), kind: .ascending),
            FieldIndexSegment(fieldPath: FieldPath(["score"]), kind: .ascending),
          ]
        ),
      ])
      _ = try store.backfillIndexes()

      // If matchingIndex selects the full composite index (cat ASC, score ASC), SQLite filters
      // `score > 20` directly and returns only [items/a] instead of all 3 docs in `cat == "c"`.
      let rangeQuery = Query(
        path: ResourcePath(["items"]),
        filters: [
          .field(FieldPath(["cat"]), .equal, .string("c")),
          .field(FieldPath(["score"]), .greaterThan, .integer(20)),
        ],
        orderBy: [OrderBy(field: FieldPath(["score"]), direction: .ascending)]
      )
      let indexedKeys = try XCTUnwrap(
        store.backend.documentsMatchingIndex(
          for: rangeQuery.toTarget(),
          user: store.currentUser
        )
      )
      XCTAssertEqual(
        indexedKeys,
        [DocumentKey(canonical: "items/a")],
        "matchingIndex must select the full composite index over an earlier partial index"
      )
    }
  }

  // MARK: - P0-02: IndexBackfiller Tombstones, IndexOffset Tie-Break, Bounded Backfill, Empty Scan

  func testP0_02a_tombstoneGhostIndexEntriesPurgedAcrossUserSwitch() throws {
    let (store, sqlite) = try makeSQLiteLocalStore(user: User(uid: "userA"))
    defer { sqlite.close() }

    let t1 = Timestamp(seconds: 100, nanoseconds: 0)
    let t2 = Timestamp(seconds: 200, nanoseconds: 0)
    let key = DocumentKey(canonical: "items/d1")
    let d1 = makeFoundDoc(
      "items/d1",
      fields: ["cat": .string("books"), "score": .integer(10)],
      versionSeconds: 100
    )
    try store.applyRemoteDocuments([d1], snapshotVersion: t1)
    try store.addCompositeIndex(
      FieldIndex(
        collectionGroup: "items",
        segments: [
          FieldIndexSegment(fieldPath: FieldPath(["cat"]), kind: .ascending),
          FieldIndexSegment(fieldPath: FieldPath(["score"]), kind: .ascending),
        ]
      )
    )
    _ = try store.backfillIndexes()
    XCTAssertEqual(
      try sqlite.querySingleString("SELECT COUNT(*) FROM index_entries WHERE uid = 'userA';"),
      "1"
    )

    // Switch to userB and apply remote deletion (.noDocument).
    try store.handleUserChange(User(uid: "userB"))
    try store.applyRemoteDocuments(
      [MutableDocument(key: key, state: .noDocument, version: t2, readTime: t2)],
      snapshotVersion: t2
    )

    // Switch back to userA and run backfillIndexes; userA's stale index entry must be purged.
    try store.handleUserChange(User(uid: "userA"))
    _ = try store.backfillIndexes()

    XCTAssertEqual(
      try sqlite.querySingleString("SELECT COUNT(*) FROM index_entries WHERE uid = 'userA';"),
      "0",
      "backfillIndexes must process .noDocument tombstones and delete ghost index_entries rows"
    )
  }

  func testP0_02b_sameReadTimeIndexOffsetDocumentKeyTieBreakIncluded() throws {
    let (store, sqlite) = try makeSQLiteLocalStore(user: User(uid: "userA"))
    defer { sqlite.close() }

    let t1 = Timestamp(seconds: 100, nanoseconds: 0)
    try store.addCompositeIndex(
      FieldIndex(
        collectionGroup: "items",
        segments: [
          FieldIndexSegment(fieldPath: FieldPath(["cat"]), kind: .ascending),
          FieldIndexSegment(fieldPath: FieldPath(["score"]), kind: .ascending),
        ]
      )
    )

    let docA = makeFoundDoc(
      "items/a",
      fields: ["cat": .string("books"), "score": .integer(10)],
      versionSeconds: 100,
      readTimeSeconds: 100
    )
    try store.applyRemoteDocuments([docA], snapshotVersion: t1)
    _ = try store.backfillIndexes()

    // Insert items/b sharing the exact same readTime T1 directly into remote_documents so
    // userA's index_state offset stops at (T1, items/a) and items/b is not in index_entries.
    let docB = makeFoundDoc(
      "items/b",
      fields: ["cat": .string("books"), "score": .integer(20)],
      versionSeconds: 100,
      readTimeSeconds: 100
    )
    try store.backend.remoteDocumentCache.add(docB, readTime: t1)

    let query = Query(
      path: ResourcePath(["items"]),
      filters: [.field(FieldPath(["cat"]), .equal, .string("books"))],
      orderBy: [OrderBy(field: FieldPath(["score"]), direction: .ascending)]
    )
    let results = try store.executeQuery(query)
    XCTAssertEqual(
      results.map(\.key),
      [docA.key, docB.key],
      "QueryEngine delta merge must include docs sharing IndexOffset.readTime with higher key"
    )

    // Also verify numeric __id<int64>__ tie-break at identical readTime (__id2__ < __id10__
    // in ResourcePath.compare even though EncodedPath text sorts "__id10__" < "__id2__").
    let t2 = Timestamp(seconds: 200, nanoseconds: 0)
    let id2 = makeFoundDoc(
      "items/__id2__",
      fields: ["cat": .string("num"), "score": .integer(1)],
      versionSeconds: 200,
      readTimeSeconds: 200
    )
    try store.applyRemoteDocuments([id2], snapshotVersion: t2)
    _ = try store.backfillIndexes()

    let id10 = makeFoundDoc(
      "items/__id10__",
      fields: ["cat": .string("num"), "score": .integer(2)],
      versionSeconds: 200,
      readTimeSeconds: 200
    )
    try store.backend.remoteDocumentCache.add(id10, readTime: t2)

    let numQuery = Query(
      path: ResourcePath(["items"]),
      filters: [.field(FieldPath(["cat"]), .equal, .string("num"))],
      orderBy: [OrderBy(field: FieldPath(["score"]), direction: .ascending)]
    )
    let numResults = try store.executeQuery(numQuery)
    XCTAssertEqual(
      numResults.map(\.key),
      [id2.key, id10.key],
      "Same-readTime IndexOffset tie-break must use ResourcePath.compare for numeric __id__ keys"
    )
  }

  func testP0_02c_boundedIncrementalBackfillCapsAt50AndAvoidsRescan() throws {
    let (store, sqlite) = try makeSQLiteLocalStore(user: User(uid: "userA"))
    defer { sqlite.close() }

    var docs: [MutableDocument] = []
    docs.reserveCapacity(120)
    for i in 1 ... 120 {
      let padded = i < 10 ? "00\(i)" : (i < 100 ? "0\(i)" : "\(i)")
      docs.append(
        makeFoundDoc(
          "items/doc_\(padded)",
          fields: ["cat": .string("books"), "score": .integer(Int64(i))],
          versionSeconds: Int64(100 + i),
          readTimeSeconds: Int64(100 + i)
        )
      )
    }
    try store.applyRemoteDocuments(
      docs,
      snapshotVersion: Timestamp(seconds: 250, nanoseconds: 0)
    )

    // Configure the index AFTER inserting all 120 docs so none are indexed yet.
    try store.addCompositeIndex(
      FieldIndex(
        collectionGroup: "items",
        segments: [
          FieldIndexSegment(fieldPath: FieldPath(["cat"]), kind: .ascending),
          FieldIndexSegment(fieldPath: FieldPath(["score"]), kind: .ascending),
        ]
      )
    )

    let tick1 = try store.backfillIndexes()
    XCTAssertGreaterThan(tick1, 0)
    XCTAssertLessThanOrEqual(
      tick1,
      50,
      "Each IndexBackfiller.backfill() tick must process at most 50 documents"
    )
    let seq1 = try XCTUnwrap(
      Int64(
        XCTUnwrap(sqlite.querySingleString("SELECT MAX(sequence_number) FROM index_state;"))
      )
    )
    let rt1 = try XCTUnwrap(
      Int64(
        XCTUnwrap(
          sqlite.querySingleString("SELECT MAX(read_time_seconds) FROM index_state;")
        )
      )
    )

    let tick2 = try store.backfillIndexes()
    XCTAssertGreaterThan(tick2, 0)
    XCTAssertLessThanOrEqual(tick2, 50)
    let seq2 = try XCTUnwrap(
      Int64(
        XCTUnwrap(sqlite.querySingleString("SELECT MAX(sequence_number) FROM index_state;"))
      )
    )
    let rt2 = try XCTUnwrap(
      Int64(
        XCTUnwrap(
          sqlite.querySingleString("SELECT MAX(read_time_seconds) FROM index_state;")
        )
      )
    )
    XCTAssertGreaterThan(seq2, seq1, "index_state.sequence_number must advance monotonically")
    XCTAssertGreaterThanOrEqual(rt2, rt1, "index_state.read_time must advance monotonically")

    var totalProcessed = tick1 + tick2
    var ticks = 2
    while totalProcessed < 120 && ticks < 10 {
      let processed = try store.backfillIndexes()
      XCTAssertLessThanOrEqual(processed, 50)
      if processed == 0 { break }
      totalProcessed += processed
      ticks += 1
    }
    XCTAssertEqual(
      totalProcessed,
      120,
      "Incremental backfill ticks must converge to all 120 documents"
    )
    XCTAssertEqual(
      try sqlite.querySingleString("SELECT COUNT(*) FROM index_entries;"),
      "120"
    )

    // A subsequent tick after full backfill must process 0 docs and write 0 index_entries rows.
    let trace = Pass2SQLTraceCollector()
    sqlite.installSQLTrace { trace.record($0) }
    defer { sqlite.installSQLTrace(nil) }

    let idleTick = try store.backfillIndexes()
    let indexWrites = trace.snapshot().filter {
      $0.uppercased().contains("INSERT") && $0.contains("index_entries")
    }
    XCTAssertEqual(
      idleTick,
      0,
      "Backfill tick after catching up must process 0 documents instead of rescanning all 120"
    )
    XCTAssertTrue(
      indexWrites.isEmpty,
      "Idle backfill tick must not rewrite index_entries rows (found \(indexWrites.count) inserts)"
    )
  }

  func testP0_02d_emptyAndOverlayOnlyCollectionGroupAvoidsUnboundedRemoteScan() throws {
    let (store, sqlite) = try makeSQLiteLocalStore(user: User(uid: "userA"))
    defer { sqlite.close() }

    // Advance lastRemoteSnapshotVersion via a document in another collection.
    try store.applyRemoteDocuments(
      [makeFoundDoc("other/d1", fields: ["v": .integer(1)], versionSeconds: 100)],
      snapshotVersion: Timestamp(seconds: 100, nanoseconds: 0)
    )

    // Configure an index on `tasks`, which has zero remote documents and one local overlay.
    try store.addCompositeIndex(
      FieldIndex(
        collectionGroup: "tasks",
        segments: [
          FieldIndexSegment(fieldPath: FieldPath(["status"]), kind: .ascending),
          FieldIndexSegment(fieldPath: FieldPath(["priority"]), kind: .ascending),
        ]
      )
    )
    _ = try store.writeLocally(
      [
        .set(
          key: DocumentKey(canonical: "tasks/local_1"),
          data: ObjectValue(stringKeyed: ["status": .string("open"), "priority": .integer(5)]),
          precondition: .none,
          transforms: []
        ),
      ],
      writeTime: Timestamp(seconds: 110, nanoseconds: 0)
    )
    _ = try store.backfillIndexes()

    let trace = Pass2SQLTraceCollector()
    sqlite.installSQLTrace { trace.record($0) }
    defer { sqlite.installSQLTrace(nil) }

    let query = Query(
      path: ResourcePath(["tasks"]),
      filters: [.field(FieldPath(["status"]), .equal, .string("open"))],
      orderBy: [OrderBy(field: FieldPath(["priority"]), direction: .ascending)]
    )
    let results = try store.executeQuery(query)
    XCTAssertEqual(results.map(\.key), [DocumentKey(canonical: "tasks/local_1")])

    let unboundedRemoteScans = trace.snapshot().filter { sql in
      let whereClause = sql.components(separatedBy: "WHERE").dropFirst().joined(separator: "WHERE")
      return sql.contains("FROM remote_documents")
        && whereClause.contains("collection_path")
        && !whereClause.contains("read_time_seconds")
    }
    XCTAssertTrue(
      unboundedRemoteScans.isEmpty,
      "Backfilled overlay-only collection must not run an unbounded full remote_documents scan "
        + "(traced: \(unboundedRemoteScans))"
    )
  }

  // MARK: - P0-09: Nested runTransaction Savepoint Release Failure Double-Decrement

  func testP0_09_nestedRunTransactionReleaseSavepointErrorDoesNotDoubleDecrementDepth() throws {
    let sqlite = try SQLitePersistence(fileURL: nil)
    defer { sqlite.close() }

    try sqlite.runTransaction("outer") {
      try sqlite.setGlobal(name: "outer_before", value: Data([0x01]))

      // Prematurely release savepoint `sp_1` inside `block()` so SQLitePersistence's own
      // `RELEASE SAVEPOINT sp_1;` fails with SQLITE_ERROR ("no such savepoint: sp_1") while
      // leaving the outer `BEGIN IMMEDIATE` transaction open.
      var innerReleaseFailed = false
      do {
        try sqlite.runTransaction("inner_failing_release") {
          try sqlite.execute("RELEASE SAVEPOINT sp_1;")
        }
      } catch {
        innerReleaseFailed = true
      }
      XCTAssertTrue(innerReleaseFailed, "Inner RELEASE SAVEPOINT sp_1 should fail with SQLiteError")

      // If `transactionDepth` was double-decremented to 0, this subsequent nested write tries to
      // start `BEGIN IMMEDIATE;` inside the still-open outer transaction and fails with
      // "cannot start a transaction within a transaction".
      try sqlite.runTransaction("inner_after_recovery") {
        try sqlite.setGlobal(name: "after_recovery", value: Data([0x42]))
      }
    }

    XCTAssertEqual(try sqlite.getGlobal(name: "outer_before"), Data([0x01]))
    XCTAssertEqual(try sqlite.getGlobal(name: "after_recovery"), Data([0x42]))
  }

  // MARK: - P0-10: SQLiteRemoteDocumentCache.HotDocumentLRU Retain Cycle Leak

  func testP0_10_hotDocumentLRUBreaksRetainCycleOnRemoveAllAndDeinit() throws {
    let localSer = LocalSerializer(
      remoteSerializer: FirestoreSerializer(databaseID: testDatabaseID)
    )
    let t1 = Timestamp(seconds: 10, nanoseconds: 0)

    // Case 1: clearHotCache() / removeAll() must break prev/next cycles across >= 3 nodes.
    do {
      let sqlite = try SQLitePersistence(fileURL: nil)
      defer { sqlite.close() }
      let cache = SQLiteRemoteDocumentCache(sqlite: sqlite, localSerializer: localSer)
      for i in 1 ... 3 {
        let doc = makeFoundDoc("c/d\(i)", fields: ["v": .integer(Int64(i))], versionSeconds: 10)
        try cache.add(doc, readTime: t1)
        _ = try cache.get(doc.key)
      }

      weak var weakHead: AnyObject?
      weak var weakTail: AnyObject?
      autoreleasepool {
        weakHead = extractHotCacheNode(from: cache, field: "head")
        weakTail = extractHotCacheNode(from: cache, field: "tail")
      }
      XCTAssertNotNil(weakHead, "HotDocumentLRU should hold head node while populated")
      XCTAssertNotNil(weakTail, "HotDocumentLRU should hold tail node while populated")

      autoreleasepool {
        cache.clearHotCache()
      }
      XCTAssertNil(
        weakHead,
        "HotDocumentLRU.removeAll() must break strong prev/next retain cycles on head node"
      )
      XCTAssertNil(
        weakTail,
        "HotDocumentLRU.removeAll() must break strong prev/next retain cycles on tail node"
      )
    }

    // Case 2: dropping SQLiteRemoteDocumentCache without clearHotCache() must also free nodes.
    do {
      weak var weakHead: AnyObject?
      weak var weakTail: AnyObject?
      try autoreleasepool {
        let sqlite = try SQLitePersistence(fileURL: nil)
        defer { sqlite.close() }
        let cache = SQLiteRemoteDocumentCache(sqlite: sqlite, localSerializer: localSer)
        for i in 1 ... 3 {
          let doc = makeFoundDoc("c/d\(i)", fields: ["v": .integer(Int64(i))], versionSeconds: 10)
          try cache.add(doc, readTime: t1)
          _ = try cache.get(doc.key)
        }
        weakHead = extractHotCacheNode(from: cache, field: "head")
        weakTail = extractHotCacheNode(from: cache, field: "tail")
        XCTAssertNotNil(weakHead)
        XCTAssertNotNil(weakTail)
      }
      XCTAssertNil(
        weakHead,
        "HotDocumentLRU.deinit must break strong prev/next retain cycles on deallocation"
      )
      XCTAssertNil(
        weakTail,
        "HotDocumentLRU.deinit must release tail node on deallocation"
      )
    }
  }

  // MARK: - P0-11: MemoryPersistence.mutationQueue(for:) Retain Cycle Leak

  func testP0_11_memoryPersistenceDeallocatesWithoutMutationQueueRetainCycle() throws {
    weak var weakMemAfterClose: MemoryPersistence?
    autoreleasepool {
      let mem = MemoryPersistence(eagerGC: false)
      weakMemAfterClose = mem
      _ = mem.mutationQueue(for: .unauthenticated)
      mem.close()
    }
    XCTAssertNil(
      weakMemAfterClose,
      "MemoryPersistence must deallocate after close() when mutationQueue(for:) was accessed"
    )

    weak var weakMemWithoutClose: MemoryPersistence?
    autoreleasepool {
      let mem = MemoryPersistence(eagerGC: false)
      weakMemWithoutClose = mem
      _ = mem.mutationQueue(for: User(uid: "u1"))
    }
    XCTAssertNil(
      weakMemWithoutClose,
      "MemoryPersistence.mutationQueue(for:) must not form a strong retain cycle back to self"
    )

    weak var weakStore: LocalStore?
    try autoreleasepool {
      let store = LocalStore(memoryEagerGC: false, initialUser: .unauthenticated)
      weakStore = store
      _ = try store.writeLocally(
        [
          .set(
            key: DocumentKey(canonical: "c/d1"),
            data: ObjectValue(stringKeyed: ["x": .integer(1)]),
            precondition: .none,
            transforms: []
          ),
        ],
        writeTime: Timestamp(seconds: 10, nanoseconds: 0)
      )
      store.close()
    }
    XCTAssertNil(weakStore, "Memory-backed LocalStore must deallocate cleanly after close()")
  }

  // MARK: - P0-13: SQLitePersistence Required-Reason API & FileProtection Preservation

  // EPHEMERAL: SQLITE_OPEN_FILEPROTECTION_* open flags are compiled under `#if os(iOS) ||
  // os(tvOS) || os(visionOS)` and cannot be observed at runtime on macOS; verify source removes
  // undeclared Required-Reason API `attributesOfItem(atPath:)` and preserves `.completeUnlessOpen`.
  func testP0_13_sqlitePersistenceOmitsAttributesOfItemAndPreservesCompleteUnlessOpen() throws {
    let source = try readLocalSourceFile("SQLitePersistence.swift")
    XCTAssertFalse(
      source.contains("attributesOfItem(atPath:"),
      "SQLitePersistence.swift must not call undeclared Required-Reason attributesOfItem(atPath:)"
    )
    XCTAssertTrue(
      source.contains(".fileProtectionKey"),
      "SQLitePersistence.swift should inspect URL.resourceValues(forKeys: [.fileProtectionKey])"
    )
    XCTAssertTrue(
      source.contains(".complete") && source.contains("SQLITE_OPEN_FILEPROTECTION_COMPLETE"),
      "SQLitePersistence.swift must preserve FileProtectionType.complete"
    )
    XCTAssertTrue(
      source.contains(".completeUnlessOpen")
        && source.contains("SQLITE_OPEN_FILEPROTECTION_COMPLETEUNLESSOPEN"),
      "SQLitePersistence.swift must preserve FileProtectionType.completeUnlessOpen"
    )
  }

  // MARK: - P1-21: LruGarbageCollector Pins, Per-Doc Sequence Numbers, Percentiles & Caps

  func testP1_21a_activeCacheOnlyViewAndLimboDocsSurviveLruGC() async throws {
    let dbURL = makeAuditTempSQLiteURL(prefix: "p1-21a-lru-pins")
    defer { cleanupSQLiteFiles(at: dbURL) }

    let modes: [(String, PersistenceMode)] = [
      ("memory", .memory(eagerGC: false)),
      ("sqlite", .sqlite(fileURL: dbURL)),
    ]

    for (label, mode) in modes {
      let transport = MockFirestoreTransport()
      let client = try FirestoreClient(
        databaseID: testDatabaseID,
        persistenceMode: mode,
        transport: transport
      )
      let serializer = FirestoreSerializer(databaseID: testDatabaseID)

      // 1. Active .cache-only view document (oldest sequence number, not in target_documents).
      let cacheDocKey = DocumentKey(canonical: "pinned_cache/d1")
      try await client.applyRemoteDocuments(
        [makeFoundDoc("pinned_cache/d1", fields: ["v": .integer(1)], versionSeconds: 10)],
        snapshotVersion: Timestamp(seconds: 10, nanoseconds: 0)
      )
      let cacheToken = try await client.listen(
        to: Query(path: ResourcePath(["pinned_cache"])),
        source: .cache
      )

      // 2. Active limbo document (present in remote cache, absent from Watch target snapshot).
      let limboDocKey = DocumentKey(canonical: "pinned_limbo/d1")
      try await client.applyRemoteDocuments(
        [makeFoundDoc("pinned_limbo/d1", fields: ["v": .integer(2)], versionSeconds: 11)],
        snapshotVersion: Timestamp(seconds: 11, nanoseconds: 0)
      )
      let limboQuery = Query(path: ResourcePath(["pinned_limbo"]))
      let limboToken = try await client.listen(to: limboQuery, source: .default)
      let maybeTID = await client.pass2TargetID(for: limboQuery.toTarget())
      let tid = try XCTUnwrap(maybeTID)
      let maybeStream = await transport.latestStream(
        forPath: "/google.firestore.v1.Firestore/Listen"
      )
      let watchStream = try XCTUnwrap(maybeStream)

      let addMsg = Self.encodeWatchTargetChange(
        type: .add,
        targetIDs: [tid],
        serializer: serializer
      )
      let currentMsg = Self.encodeWatchTargetChange(
        type: .current,
        targetIDs: [tid],
        resumeToken: Data([0x01]),
        serializer: serializer
      )
      let snapMsg = Self.encodeWatchTargetChange(
        type: .noChange,
        resumeToken: Data([0x01]),
        readTime: Timestamp(seconds: 20, nanoseconds: 0),
        serializer: serializer
      )
      try await withAuditTimeout(seconds: 2.0, description: "enter limbo (\(label))") {
        await watchStream.pushAndWaitProcessed(.message(addMsg))
        await watchStream.pushAndWaitProcessed(.message(currentMsg))
        await watchStream.pushAndWaitProcessed(.message(snapMsg))
      }
      let activeLimbo = await client.diagnostics().activeLimboDocs
      XCTAssertTrue(
        activeLimbo.contains(limboDocKey),
        "[\(label)] pinned_limbo/d1 should be an active limbo document before LRU GC"
      )

      // Add 15 newer unreferenced documents so the oldest 10% covers the initial sequence numbers.
      for i in 1 ... 15 {
        let ver = Int64(100 + i)
        try await client.applyRemoteDocuments(
          [makeFoundDoc("other/d\(i)", fields: ["v": .integer(ver)], versionSeconds: ver)],
          snapshotVersion: Timestamp(seconds: ver, nanoseconds: 0)
        )
      }

      _ = try await client.triggerLruGC(targetByteSize: 0)

      let cacheSurvived = try await client.pass2RemoteDocExists(cacheDocKey)
      let limboSurvived = try await client.pass2RemoteDocExists(limboDocKey)
      try await client.unlisten(token: cacheToken)
      try await client.unlisten(token: limboToken)
      await client.terminate()

      XCTAssertTrue(
        cacheSurvived,
        "[\(label)] Active .cache-only view document must not be evicted by triggerLruGC"
      )
      XCTAssertTrue(
        limboSurvived,
        "[\(label)] Active limbo document must not be evicted by triggerLruGC"
      )
    }
  }

  func testP1_21b_perDocumentSequenceNumbersPreserveRecentOrphans() throws {
    let memStore = LocalStore(memoryEagerGC: false, initialUser: User(uid: "u1"))
    let (sqlStore, sqlite) = try makeSQLiteLocalStore(user: User(uid: "u1"))
    defer { sqlite.close() }

    let stores: [(String, LocalStore)] = [("memory", memStore), ("sqlite", sqlStore)]
    for (label, store) in stores {
      // Seed 10 older orphaned docs first.
      for i in 1 ... 10 {
        let suffix = i < 10 ? "0\(i)" : "\(i)"
        let key = DocumentKey(canonical: "items/old_\(suffix)")
        let ver = Int64(100 + i)
        let doc = makeFoundDoc(
          key.canonicalString,
          fields: ["v": .integer(ver)],
          versionSeconds: ver
        )
        try store.applyRemoteDocuments(
          [doc],
          snapshotVersion: Timestamp(seconds: ver, nanoseconds: 0)
        )
        _ = try store.localDocuments.getDocument(key)
      }
      // Seed 5 newer fetched remote docs.
      for i in 1 ... 5 {
        let key = DocumentKey(canonical: "items/new_remote_\(i)")
        let ver = Int64(200 + i)
        let doc = makeFoundDoc(
          key.canonicalString,
          fields: ["v": .integer(ver)],
          versionSeconds: ver
        )
        try store.applyRemoteDocuments(
          [doc],
          snapshotVersion: Timestamp(seconds: ver, nanoseconds: 0)
        )
        _ = try store.localDocuments.getDocument(key)
      }
      // Seed 5 newest locally written & acknowledged docs.
      for i in 1 ... 5 {
        let key = DocumentKey(canonical: "items/new_ack_\(i)")
        let ver = Int64(300 + i)
        let batchID = try store.writeLocally(
          [
            .set(
              key: key,
              data: ObjectValue(stringKeyed: ["v": .integer(ver)]),
              precondition: .none,
              transforms: []
            ),
          ],
          writeTime: Timestamp(seconds: ver, nanoseconds: 0)
        )
        try store.acknowledgeBatch(
          batchID: batchID,
          commitVersion: Timestamp(seconds: ver, nanoseconds: 0)
        )
      }

      // Run a default 10%-percentile GC pass (targetByteSize: 0).
      let removed = try store.triggerLruGC(targetByteSize: 0)
      XCTAssertGreaterThan(removed, 0, "[\(label)] 10% GC pass should evict the oldest orphans")
      XCTAssertLessThan(
        removed,
        20,
        "[\(label)] 10% GC pass must not wipe 100% of orphaned documents"
      )
      XCTAssertLessThanOrEqual(
        removed,
        4,
        "[\(label)] 10% GC pass over 20 orphaned docs should only evict roughly 2 oldest docs"
      )
      XCTAssertTrue(
        try store.backend.remoteDocumentCache
          .get(DocumentKey(canonical: "items/new_remote_5")).isFoundDocument,
        "[\(label)] Newly fetched orphaned document must survive a 10%-percentile GC pass"
      )
      XCTAssertTrue(
        try store.backend.remoteDocumentCache
          .get(DocumentKey(canonical: "items/new_ack_5")).isFoundDocument,
        "[\(label)] Newly acknowledged orphaned document must survive a 10%-percentile GC pass"
      )
    }
  }

  func testP1_21c_lruTargetPercentileComputedOverFullPopulation() throws {
    let memStore = LocalStore(memoryEagerGC: false, initialUser: User(uid: "u1"))
    let (sqlStore, sqlite) = try makeSQLiteLocalStore(user: User(uid: "u1"))
    defer { sqlite.close() }

    let stores: [(String, LocalStore)] = [("memory", memStore), ("sqlite", sqlStore)]
    for (label, store) in stores {
      var activeIDs: Set<Int32> = []
      // 90 active targets with sequence numbers 1..90.
      for i in 1 ... 90 {
        let tid = try store.backend.targetCache.allocateTargetID()
        let target = Query(path: ResourcePath(["active_\(i)"])).toTarget()
        try store.backend.targetCache.addTargetData(
          TargetData(target: target, targetID: tid, sequenceNumber: Int64(i))
        )
        activeIDs.insert(tid)
      }
      // 10 recent inactive targets with sequence numbers 91..100.
      var recentInactiveTargets: [Target] = []
      for i in 91 ... 100 {
        let tid = try store.backend.targetCache.allocateTargetID()
        let target = Query(path: ResourcePath(["inactive_\(i)"])).toTarget()
        try store.backend.targetCache.addTargetData(
          TargetData(target: target, targetID: tid, sequenceNumber: Int64(i))
        )
        recentInactiveTargets.append(target)
      }

      // 10% of full population (100 targets, seq 1..100) has upperBoundSeq == 10, so all 10
      // recent inactive targets (seq 91..100) must survive.
      _ = try store.triggerLruGC(targetByteSize: 0, activeTargets: activeIDs)

      for target in recentInactiveTargets {
        XCTAssertNotNil(
          try store.backend.targetCache.targetData(for: target),
          "[\(label)] Recent inactive target (seq 91..100) must survive 10% GC "
            + "when 90 active targets occupy seq 1..90"
        )
      }
    }
  }

  func testP1_21d_lruParamsAllowsZeroAndCapsTiedSequenceEvictions() throws {
    let zeroPct = LruParams(
      minBytesThreshold: 0,
      percentileToCollect: 0,
      maximumSequenceNumbersToCollect: 100
    )
    XCTAssertEqual(
      zeroPct.percentileToCollect,
      0,
      "LruParams must preserve percentileToCollect == 0 without clamping to 1"
    )
    let zeroCap = LruParams(
      minBytesThreshold: 0,
      percentileToCollect: 10,
      maximumSequenceNumbersToCollect: 0
    )
    XCTAssertEqual(
      zeroCap.maximumSequenceNumbersToCollect,
      0,
      "LruParams must preserve maximumSequenceNumbersToCollect == 0 without clamping to 1"
    )

    let memStore = LocalStore(memoryEagerGC: false, initialUser: User(uid: "u1"))
    let (sqlStore, sqlite) = try makeSQLiteLocalStore(user: User(uid: "u1"))
    defer { sqlite.close() }

    let stores: [(String, LocalStore)] = [("memory", memStore), ("sqlite", sqlStore)]
    for (label, store) in stores {
      // Seed 10 inactive targets all sharing the same tied sequenceNumber == 5.
      for i in 1 ... 10 {
        let tid = try store.backend.targetCache.allocateTargetID()
        let target = Query(path: ResourcePath(["tied_\(i)"])).toTarget()
        try store.backend.targetCache.addTargetData(
          TargetData(target: target, targetID: tid, sequenceNumber: 5)
        )
      }
      try store.applyRemoteDocuments(
        [makeFoundDoc("orphans/d1", fields: ["v": .integer(1)], versionSeconds: 10)],
        snapshotVersion: Timestamp(seconds: 10, nanoseconds: 0)
      )

      // percentileToCollect == 0 must collect 0 targets and 0 documents.
      let removedZeroPct = try store.backend.triggerLruGC(
        params: zeroPct,
        activeTargets: [],
        pinnedKeys: []
      )
      XCTAssertEqual(removedZeroPct, 0, "[\(label)] percentileToCollect == 0 must evict 0 docs")
      XCTAssertEqual(
        try store.backend.targetCache.allTargetData().count,
        10,
        "[\(label)] percentileToCollect == 0 must evict 0 targets"
      )

      // maximumSequenceNumbersToCollect == 3 must cap evictions to <= 3 even on tied seq == 5.
      let cappedParams = LruParams(
        minBytesThreshold: 0,
        percentileToCollect: 100,
        maximumSequenceNumbersToCollect: 3
      )
      _ = try store.backend.triggerLruGC(
        params: cappedParams,
        activeTargets: [],
        pinnedKeys: []
      )
      let remainingTargets = try store.backend.targetCache.allTargetData().count
      XCTAssertGreaterThanOrEqual(
        remainingTargets,
        7,
        "[\(label)] maximumSequenceNumbersToCollect == 3 must evict at most 3 tied targets "
          + "(remaining=\(remainingTargets))"
      )
    }
  }

  // MARK: - P1-22: Index Auto-Creation

  func testP1_22_indexAutoCreationCreatesIndexAfterExpensiveFullCollectionScan() throws {
    let (store, sqlite) = try makeSQLiteLocalStore()
    defer { sqlite.close() }

    var docs: [MutableDocument] = []
    docs.reserveCapacity(120)
    for i in 1 ... 120 {
      let status = (i <= 2) ? "urgent" : "normal"
      docs.append(
        makeFoundDoc(
          "orders/doc_\(i)",
          fields: ["status": .string(status), "priority": .integer(Int64(i))],
          versionSeconds: Int64(100 + i)
        )
      )
    }
    try store.applyRemoteDocuments(docs, snapshotVersion: Timestamp(seconds: 250, nanoseconds: 0))

    let query = Query(
      path: ResourcePath(["orders"]),
      filters: [.field(FieldPath(["status"]), .equal, .string("urgent"))],
      orderBy: [OrderBy(field: FieldPath(["priority"]), direction: .ascending)]
    )

    // With auto-creation disabled (default), scanning 120 docs returning 2 matches creates nothing.
    let beforeResults = try store.executeQuery(query)
    XCTAssertEqual(beforeResults.count, 2)
    XCTAssertTrue(try store.backend.fieldIndexes(for: "orders").isEmpty)

    // With auto-creation enabled, 120 >= 100 and 120 > 3.4 * 2 must auto-create a field index.
    store.setIndexAutoCreationEnabled(true)
    let afterResults = try store.executeQuery(query)
    XCTAssertEqual(afterResults.count, 2)

    let autoCreated = try store.backend.fieldIndexes(for: "orders")
    XCTAssertFalse(
      autoCreated.isEmpty,
      "setIndexAutoCreationEnabled(true) must auto-create an index after scanning 120 docs for 2"
    )
  }

  // MARK: - P1-23: sqlite3_bind_* Error Checking & withStaticBlob Unbinding

  func testP1_23_sqliteBindChecksErrorsAndWithStaticBlobUnbindsBeforeExit() throws {
    let sqlite = try SQLitePersistence(fileURL: nil)
    defer { sqlite.close() }
    let db = try XCTUnwrap(sqlite.rawDB)
    let serializer = FirestoreSerializer(databaseID: testDatabaseID)
    let localSer = LocalSerializer(remoteSerializer: serializer)
    let remoteCache = SQLiteRemoteDocumentCache(sqlite: sqlite, localSerializer: localSer)
    let indexMgr = SQLiteIndexManager(sqlite: sqlite, localSerializer: localSer)

    // Seed an index before lowering SQLITE_LIMIT_LENGTH so bindBlob can be tested on lookup.
    try indexMgr.addFieldIndex(
      FieldIndex(
        collectionGroup: "items",
        segments: [FieldIndexSegment(fieldPath: FieldPath(["tag"]), kind: .ascending)]
      )
    )
    let seedDoc = makeFoundDoc("items/seed", fields: ["tag": .string("a")], versionSeconds: 10)
    try indexMgr.updateIndexEntries(for: [seedDoc], user: User(uid: "u1"))
    try indexMgr.updateIndexState(
      for: XCTUnwrap(indexMgr.fieldIndexes(for: "items").first?.indexID),
      user: User(uid: "u1"),
      offset: IndexOffset(
        readTime: Timestamp(seconds: 10, nanoseconds: 0),
        documentKey: seedDoc.key,
        largestBatchID: -1
      )
    )

    // 1. withStaticBlob must unbind SQLITE_STATIC before exiting withUnsafeBytes.
    let staticPayload = Data([0xDE, 0xAD, 0xBE, 0xEF])
    try withExtendedLifetime(staticPayload) {
      try sqlite.withPreparedStatement("SELECT ?1;", cache: false) { stmt in
        try SQLitePersistence.withStaticBlob(stmt, index: 1, staticPayload) {
          // Intentionally exit without stepping to verify the binding is cleared in defer.
        }
        XCTAssertEqual(sqlite3_step(stmt), SQLITE_ROW)
        XCTAssertEqual(
          sqlite3_column_type(stmt, 0),
          SQLITE_NULL,
          "withStaticBlob must clear its SQLITE_STATIC binding before leaving withUnsafeBytes"
        )
      }
    }

    // 2. Lower SQLITE_LIMIT_LENGTH so bind calls fail with SQLITE_TOOBIG and verify all three
    //    bind helpers throw SQLiteError instead of silently writing NULL or returning empty.
    let previousLimit = sqlite3_limit(db, SQLITE_LIMIT_LENGTH, 48)
    defer { _ = sqlite3_limit(db, SQLITE_LIMIT_LENGTH, previousLimit) }

    // 2a. withStaticBlob via SQLiteRemoteDocumentCache.add (remote_documents.contents is nullable).
    let oversizedDoc = makeFoundDoc(
      "items/big",
      fields: ["payload": .string(String(repeating: "x", count: 120))],
      versionSeconds: 20
    )
    XCTAssertThrowsError(
      try remoteCache.add(oversizedDoc, readTime: Timestamp(seconds: 20, nanoseconds: 0)),
      "withStaticBlob must throw on SQLITE_TOOBIG instead of silently storing NULL contents"
    ) { error in
      XCTAssertTrue(error is SQLiteError, "Expected SQLiteError, got \(error)")
    }

    // 2b. bindUTF8 via SQLitePersistence.setGlobal (globals.name allows NULL in rowid table).
    XCTAssertThrowsError(
      try sqlite.setGlobal(name: String(repeating: "k", count: 80), value: Data([0x01])),
      "bindUTF8 must throw on SQLITE_TOOBIG instead of silently binding NULL"
    ) { error in
      XCTAssertTrue(error is SQLiteError, "Expected SQLiteError, got \(error)")
    }

    // 2c. bindBlob via SQLiteIndexManager.documentsMatchingIndex.
    let bigTagTarget = Query(
      path: ResourcePath(["items"]),
      filters: [.field(FieldPath(["tag"]), .equal, .string(String(repeating: "z", count: 80)))]
    ).toTarget()
    XCTAssertThrowsError(
      try indexMgr.documentsMatchingIndex(for: bigTagTarget, user: User(uid: "u1")),
      "bindBlob must throw on SQLITE_TOOBIG instead of silently returning empty results"
    ) { error in
      XCTAssertTrue(error is SQLiteError, "Expected SQLiteError, got \(error)")
    }
  }

  // MARK: - P1-24: Atomic SQLiteTargetCache Mutations & Single-Transaction listen()

  func testP1_24_syncEngineListenAndTargetCacheMutatorsAreAtomicTransactions() async throws {
    // Part 1: SyncEngine.listen() must allocate and persist target data inside one transaction.
    let dbURL = makeAuditTempSQLiteURL(prefix: "p1-24-listen-tx")
    defer { cleanupSQLiteFiles(at: dbURL) }

    let transport = MockFirestoreTransport()
    let client = try FirestoreClient(
      databaseID: testDatabaseID,
      persistenceMode: .sqlite(fileURL: dbURL),
      transport: transport
    )
    let trace = Pass2SQLTraceCollector()
    await client.installSQLTrace { trace.record($0) }

    let token = try await client.listen(to: Query(path: ResourcePath(["items"])))
    let listenAnalysis = analyzeWriteTransactions(in: trace.snapshot())
    XCTAssertTrue(
      listenAnalysis.autocommitWrites.isEmpty,
      "SyncEngine.listen() must not run target-cache writes in autocommit mode "
        + "(found: \(listenAnalysis.autocommitWrites))"
    )
    XCTAssertEqual(
      listenAnalysis.beginImmediateCount,
      1,
      "SyncEngine.listen() must commit target allocation in a single write transaction"
    )

    trace.clear()
    try await client.unlisten(token: token)
    let unlistenAnalysis = analyzeWriteTransactions(in: trace.snapshot())
    XCTAssertTrue(
      unlistenAnalysis.autocommitWrites.isEmpty,
      "SyncEngine.unlisten() must not run target-cache updates in autocommit mode "
        + "(found: \(unlistenAnalysis.autocommitWrites))"
    )
    await client.installSQLTrace(nil)
    await client.terminate()

    // Part 2: Direct SQLiteTargetCache.addTargetData and removeTargetData must wrap writes in a tx.
    let sqlite = try SQLitePersistence(fileURL: nil)
    defer { sqlite.close() }
    let localSer = LocalSerializer(
      remoteSerializer: FirestoreSerializer(databaseID: testDatabaseID)
    )
    let cache = SQLiteTargetCache(sqlite: sqlite, localSerializer: localSer)
    let directTrace = Pass2SQLTraceCollector()
    sqlite.installSQLTrace { directTrace.record($0) }
    defer { sqlite.installSQLTrace(nil) }

    let td = TargetData(
      target: Query(path: ResourcePath(["direct_col"])).toTarget(),
      targetID: 2,
      sequenceNumber: 1
    )

    directTrace.clear()
    try cache.addTargetData(td)
    let addAnalysis = analyzeWriteTransactions(in: directTrace.snapshot())
    XCTAssertTrue(
      addAnalysis.autocommitWrites.isEmpty,
      "SQLiteTargetCache.addTargetData must wrap multi-statement writes in a transaction"
    )
    XCTAssertEqual(addAnalysis.beginImmediateCount, 1)

    directTrace.clear()
    try cache.removeTargetData(td)
    let removeAnalysis = analyzeWriteTransactions(in: directTrace.snapshot())
    XCTAssertTrue(
      removeAnalysis.autocommitWrites.isEmpty,
      "SQLiteTargetCache.removeTargetData must wrap multi-statement writes in a transaction"
    )
    XCTAssertEqual(removeAnalysis.beginImmediateCount, 1)
  }

  // MARK: - P1-25: SQLiteSchema Future-Version Rejection & v1 -> v2 Secondary Index Upgrade

  func testP1_25_sqliteSchemaRejectsFutureVersionAndUpgradesPartialV1ToV2() throws {
    // Part 1: Opening a DB with PRAGMA user_version = 99 must throw SQLiteError.
    do {
      let futureURL = makeAuditTempSQLiteURL(prefix: "p1-25-future-schema")
      defer { cleanupSQLiteFiles(at: futureURL) }

      do {
        let setupDB = try SQLitePersistence(fileURL: futureURL)
        try setupDB.execute("PRAGMA user_version = 99;")
        setupDB.close()
      }

      XCTAssertThrowsError(
        try SQLitePersistence(fileURL: futureURL),
        "Opening a SQLite store with future user_version = 99 must throw unsupportedSchemaVersion"
      ) { error in
        XCTAssertTrue(error is SQLiteError, "Expected SQLiteError, got \(error)")
      }
    }

    // Part 2: Opening a user_version = 1 DB that has idx_mutation_queues_ack_id but is missing
    // idx_remote_docs_group_live (and other secondary indexes) must upgrade to v2 and create all 5.
    do {
      let upgradeURL = makeAuditTempSQLiteURL(prefix: "p1-25-v1-upgrade")
      defer { cleanupSQLiteFiles(at: upgradeURL) }

      do {
        let setupDB = try SQLitePersistence(fileURL: upgradeURL)
        try setupDB.execute("PRAGMA user_version = 1;")
        try setupDB.execute("DROP INDEX IF EXISTS idx_remote_docs_group_live;")
        try setupDB.execute("DROP INDEX IF EXISTS idx_document_mutations_path;")
        try setupDB.execute("DROP INDEX IF EXISTS idx_mutations_batch_id;")
        try setupDB.execute("DROP INDEX IF EXISTS idx_index_entries_doc_key_all;")
        // Keep idx_mutation_queues_ack_id present to reproduce the single-index gating bug.
        XCTAssertEqual(
          try setupDB.querySingleString(
            "SELECT COUNT(*) FROM sqlite_master "
              + "WHERE type = 'index' AND name = 'idx_mutation_queues_ack_id';"
          ),
          "1"
        )
        setupDB.close()
      }

      let upgraded = try SQLitePersistence(fileURL: upgradeURL)
      defer { upgraded.close() }

      XCTAssertEqual(
        try upgraded.schemaVersion(),
        2,
        "Upgrading a v1 SQLite store must bump PRAGMA user_version to 2"
      )
      let requiredIndexes = [
        "idx_remote_docs_group_live",
        "idx_document_mutations_path",
        "idx_mutations_batch_id",
        "idx_mutation_queues_ack_id",
        "idx_index_entries_doc_key_all",
      ]
      for indexName in requiredIndexes {
        let count = try upgraded.querySingleString(
          "SELECT COUNT(*) FROM sqlite_master WHERE type = 'index' AND name = '\(indexName)';"
        )
        XCTAssertEqual(
          count,
          "1",
          "v1 -> v2 schema migration must create secondary index \(indexName)"
        )
      }
    }
  }

  // MARK: - P1-26: configureFieldIndexes Preservation & NFD/NFC Group Isolation

  func testP1_26_configureFieldIndexesPreservesUnchangedStateAndNfdNfcGroups() throws {
    let (store, sqlite) = try makeSQLiteLocalStore(user: User(uid: "userA"))
    defer { sqlite.close() }

    // Part 1: Calling configureCompositeIndexes again with the same config preserves index_entries
    // and index_state watermarks.
    let docs = (1 ... 3).map { i in
      makeFoundDoc(
        "items/d\(i)",
        fields: ["cat": .string("books"), "score": .integer(Int64(i * 10))],
        versionSeconds: Int64(100 + i)
      )
    }
    try store.applyRemoteDocuments(docs, snapshotVersion: Timestamp(seconds: 200, nanoseconds: 0))

    let itemsIndex = FieldIndex(
      collectionGroup: "items",
      segments: [
        FieldIndexSegment(fieldPath: FieldPath(["cat"]), kind: .ascending),
        FieldIndexSegment(fieldPath: FieldPath(["score"]), kind: .ascending),
      ]
    )
    let extraIndex = FieldIndex(
      collectionGroup: "extra",
      segments: [FieldIndexSegment(fieldPath: FieldPath(["tag"]), kind: .ascending)]
    )
    try store.configureCompositeIndexes([itemsIndex, extraIndex])
    _ = try store.backfillIndexes()

    let query = Query(
      path: ResourcePath(["items"]),
      filters: [.field(FieldPath(["cat"]), .equal, .string("books"))],
      orderBy: [OrderBy(field: FieldPath(["score"]), direction: .ascending)]
    )
    let entriesBefore = try sqlite.querySingleString("SELECT COUNT(*) FROM index_entries;")
    let offsetBefore = try XCTUnwrap(
      store.backend.indexOffset(for: query.toTarget(), user: store.currentUser)
    )
    XCTAssertEqual(entriesBefore, "3")

    // Re-apply keeping `itemsIndex` and dropping `extraIndex`.
    try store.configureCompositeIndexes([itemsIndex])

    XCTAssertEqual(
      try sqlite.querySingleString("SELECT COUNT(*) FROM index_entries;"),
      "3",
      "configureFieldIndexes must preserve existing index_entries for unchanged indexes"
    )
    XCTAssertEqual(
      try store.backend.indexOffset(for: query.toTarget(), user: store.currentUser),
      offsetBefore,
      "configureFieldIndexes must preserve existing index_state watermarks for unchanged indexes"
    )
    XCTAssertTrue(
      try store.backend.fieldIndexes(for: "extra").isEmpty,
      "configureFieldIndexes must remove dropped index configurations"
    )

    // Part 2: NFD and NFC collection group names with identical segments must both be preserved.
    let nfdGroup = "cafe\u{0301}"
    let nfcGroup = "caf\u{00E9}"
    let sharedSegments = [FieldIndexSegment(fieldPath: FieldPath(["score"]), kind: .ascending)]
    try store.configureCompositeIndexes([
      FieldIndex(collectionGroup: nfdGroup, segments: sharedSegments),
      FieldIndex(collectionGroup: nfcGroup, segments: sharedSegments),
    ])

    XCTAssertEqual(
      try sqlite.querySingleString("SELECT COUNT(*) FROM index_configuration;"),
      "2",
      "NFD and NFC collection groups with identical segments must not collide in seenByGroup"
    )
    XCTAssertEqual(try store.backend.fieldIndexes(for: nfdGroup).count, 1)
    XCTAssertEqual(try store.backend.fieldIndexes(for: nfcGroup).count, 1)
  }

  // MARK: - P1-27: Non-Blocking Post-Commit WAL Checkpoint Behind Concurrent Reader

  func testP1_27_postCommitWALCheckpointDoesNotStallBehindConcurrentReader() throws {
    let dbURL = makeAuditTempSQLiteURL(prefix: "p1-27-wal-reader")
    defer { cleanupSQLiteFiles(at: dbURL) }

    let (store, sqlite) = try makeSQLiteLocalStore(fileURL: dbURL, user: User(uid: "u1"))
    defer { sqlite.close() }

    // Seed initial document so main DB and WAL exist before opening the second reader connection.
    try store.applyRemoteDocuments(
      [makeFoundDoc("items/seed", fields: ["v": .integer(0)], versionSeconds: 1)],
      snapshotVersion: Timestamp(seconds: 1, nanoseconds: 0)
    )

    // Open a second read connection holding an active WAL read snapshot mark.
    var readerDB: OpaquePointer?
    let openRC = sqlite3_open_v2(
      dbURL.path,
      &readerDB,
      SQLITE_OPEN_READONLY | SQLITE_OPEN_FULLMUTEX,
      nil
    )
    XCTAssertEqual(openRC, SQLITE_OK)
    let reader = try XCTUnwrap(readerDB)
    defer {
      _ = sqlite3_exec(reader, "ROLLBACK;", nil, nil, nil)
      sqlite3_close_v2(reader)
    }
    XCTAssertEqual(sqlite3_exec(reader, "BEGIN DEFERRED;", nil, nil, nil), SQLITE_OK)
    var readStmt: OpaquePointer?
    XCTAssertEqual(
      sqlite3_prepare_v2(reader, "SELECT COUNT(*) FROM remote_documents;", -1, &readStmt, nil),
      SQLITE_OK
    )
    let preparedReadStmt = try XCTUnwrap(readStmt)
    XCTAssertEqual(sqlite3_step(preparedReadStmt), SQLITE_ROW)
    sqlite3_finalize(preparedReadStmt)
    XCTAssertEqual(sqlite3_get_autocommit(reader), 0, "Reader must hold an open read transaction")

    // Commit a 120-document batch on the main connection; post-commit checkpoint must be passive
    // and complete well under 0.5s rather than blocking for busy_timeout = 5000ms on TRUNCATE.
    let batch120 = (1 ... 120).map { i in
      makeFoundDoc(
        "items/doc_\(i)",
        fields: ["v": .integer(Int64(i)), "payload": .string(String(repeating: "a", count: 64))],
        versionSeconds: Int64(10 + i)
      )
    }
    let start = CFAbsoluteTimeGetCurrent()
    try store.applyRemoteDocuments(
      batch120,
      snapshotVersion: Timestamp(seconds: 200, nanoseconds: 0)
    )
    let elapsed = CFAbsoluteTimeGetCurrent() - start

    XCTAssertLessThan(
      elapsed,
      0.5,
      "Post-commit WAL checkpoint blocked for \(String(format: "%.2f", elapsed))s "
        + "behind an active reader (expected non-blocking passive checkpoint < 0.5s)"
    )
  }

  // MARK: - P2-25: Memory Eager GC on Watch Target Removals

  func testP2_25_memoryEagerGCEvictsDocumentsRemovedFromActiveWatchTarget() async throws {
    let transport = MockFirestoreTransport()
    let client = try FirestoreClient(
      databaseID: testDatabaseID,
      persistenceMode: .memory(eagerGC: true),
      transport: transport
    )
    let serializer = FirestoreSerializer(databaseID: testDatabaseID)

    let query = Query(
      path: ResourcePath(["items"]),
      filters: [.field(FieldPath(["active"]), .equal, .boolean(true))]
    )
    let token = try await client.listen(to: query)
    let maybeTID = await client.pass2TargetID(for: query.toTarget())
    let tid = try XCTUnwrap(maybeTID)
    let maybeStream = await transport.latestStream(forPath: "/google.firestore.v1.Firestore/Listen")
    let watchStream = try XCTUnwrap(maybeStream)

    let keyRemoved = DocumentKey(canonical: "items/d1")
    let keyKept = DocumentKey(canonical: "items/d2")
    let t1 = Timestamp(seconds: 100, nanoseconds: 0)
    let t2 = Timestamp(seconds: 200, nanoseconds: 0)

    // Snapshot 1 adds both items/d1 and items/d2 to the active target.
    let addTargetMsg = Self.encodeWatchTargetChange(
      type: .add,
      targetIDs: [tid],
      serializer: serializer
    )
    let d1Add = try Self.encodeWatchDocumentChange(
      key: keyRemoved,
      fields: ["active": .boolean(true)],
      updateTime: t1,
      targetIDs: [tid],
      serializer: serializer
    )
    let d2Add = try Self.encodeWatchDocumentChange(
      key: keyKept,
      fields: ["active": .boolean(true)],
      updateTime: t1,
      targetIDs: [tid],
      serializer: serializer
    )
    let currentMsg = Self.encodeWatchTargetChange(
      type: .current,
      targetIDs: [tid],
      resumeToken: Data([0x01]),
      serializer: serializer
    )
    let snap1 = Self.encodeWatchTargetChange(
      type: .noChange,
      resumeToken: Data([0x01]),
      readTime: t1,
      serializer: serializer
    )
    try await withAuditTimeout(seconds: 2.0, description: "deliver initial Watch snapshot") {
      await watchStream.pushAndWaitProcessed(.message(addTargetMsg))
      await watchStream.pushAndWaitProcessed(.message(d1Add))
      await watchStream.pushAndWaitProcessed(.message(d2Add))
      await watchStream.pushAndWaitProcessed(.message(currentMsg))
      await watchStream.pushAndWaitProcessed(.message(snap1))
    }

    let keysAfterSnap1 = try await client.pass2AllRemoteKeys()
    XCTAssertEqual(keysAfterSnap1, [keyRemoved, keyKept])

    // Snapshot 2 removes items/d1 from the target (active changed to false).
    let d1Removed = try Self.encodeWatchDocumentChange(
      key: keyRemoved,
      fields: ["active": .boolean(false)],
      updateTime: t2,
      targetIDs: [],
      removedTargetIDs: [tid],
      serializer: serializer
    )
    let snap2 = Self.encodeWatchTargetChange(
      type: .noChange,
      resumeToken: Data([0x02]),
      readTime: t2,
      serializer: serializer
    )
    try await withAuditTimeout(seconds: 2.0, description: "deliver Watch removal snapshot") {
      await watchStream.pushAndWaitProcessed(.message(d1Removed))
      await watchStream.pushAndWaitProcessed(.message(snap2))
    }

    let keysAfterRemoval = try await client.pass2AllRemoteKeys()
    try await client.unlisten(token: token)
    await client.terminate()

    XCTAssertFalse(
      keysAfterRemoval.contains(keyRemoved),
      "In .memory(eagerGC: true), documents removed from Watch target must be eagerly evicted"
    )
    XCTAssertTrue(
      keysAfterRemoval.contains(keyKept),
      "Documents still matching an active Watch target must remain cached"
    )
  }

  // MARK: - P2-26: 32-Bit Safe LocalBlobCompression & LocalSerializer Bounds Checking

  func testP2_26_localBlobCompressionAndSerializerReject32BitOverflowPatterns() throws {
    // Part 1 (behavioral): reject 0x01-prefixed BLOBs with rawLen = 0x8000_0000 and 0xFFFF_FFFF,
    // plus long 0xFF-chained literal and match lengths in decompressPrefixIfNeeded.
    for rawLength: UInt32 in [0x8000_0000, 0xFFFF_FFFF] {
      var malformed = Data([LocalBlobCompression.lz4MagicByte])
      var le = rawLength.littleEndian
      withUnsafeBytes(of: &le) { malformed.append(contentsOf: $0) }
      malformed.append(0x00)

      try malformed.withUnsafeBytes { raw in
        let buf = raw.bindMemory(to: UInt8.self)
        var scratch: [UInt8] = []
        XCTAssertThrowsError(
          try LocalBlobCompression.decompressIfNeeded(buf, into: &scratch),
          "decompressIfNeeded must reject rawLen = \(String(format: "0x%X", rawLength))"
        )
        XCTAssertThrowsError(
          try LocalBlobCompression.decompressPrefixIfNeeded(buf, maxBytes: 64, into: &scratch),
          "decompressPrefixIfNeeded must reject rawLen = \(String(format: "0x%X", rawLength))"
        )
        XCTAssertEqual(
          LocalBlobCompression.uncompressedByteCount(buf),
          buf.count,
          "uncompressedByteCount must fall back to buf.count on out-of-range rawLen"
        )
      }
    }

    // Extreme chained literal length (token 0xF0 followed by 1024 0xFF bytes).
    var longLit = Data([LocalBlobCompression.lz4MagicByte])
    var claimLen = UInt32(64).littleEndian
    withUnsafeBytes(of: &claimLen) { longLit.append(contentsOf: $0) }
    longLit.append(0xF0)
    longLit.append(Data(repeating: 0xFF, count: 1024))
    longLit.append(0x01)
    try longLit.withUnsafeBytes { raw in
      let buf = raw.bindMemory(to: UInt8.self)
      var scratch: [UInt8] = []
      let result = try LocalBlobCompression.decompressPrefixIfNeeded(
        buf,
        maxBytes: 64,
        into: &scratch
      )
      XCTAssertTrue(result.wasCompressed)
      XCTAssertFalse(result.complete)
    }

    // Extreme chained match length (1 literal byte, offset 1, match token 0x0F + 1024 0xFFs).
    var longMatch = Data([LocalBlobCompression.lz4MagicByte])
    withUnsafeBytes(of: &claimLen) { longMatch.append(contentsOf: $0) }
    longMatch.append(contentsOf: [0x1F, 0x41, 0x01, 0x00])
    longMatch.append(Data(repeating: 0xFF, count: 1024))
    longMatch.append(0x00)
    try longMatch.withUnsafeBytes { raw in
      let buf = raw.bindMemory(to: UInt8.self)
      var scratch: [UInt8] = []
      let result = try LocalBlobCompression.decompressPrefixIfNeeded(
        buf,
        maxBytes: 64,
        into: &scratch
      )
      XCTAssertTrue(result.wasCompressed)
      XCTAssertLessThanOrEqual(scratch.count, 64)
    }

    // Part 2:
    // EPHEMERAL: 32-bit `arm64_32` watchOS `Int(UInt32(...))` / `&+=` / `Int(Int64)` overflow
    // traps cannot trigger on 64-bit macOS; verify source checks `UInt32` bounds before converting
    // to `Int` and avoids wrapping `&+=` accumulation and unchecked `Int(value)`.
    let compressionSource = try readLocalSourceFile("LocalBlobCompression.swift")
    XCTAssertFalse(
      compressionSource.contains("Int(UInt32(littleEndian:"),
      "LocalBlobCompression.swift must bounds-check rawLen as UInt32 before converting to Int"
    )
    XCTAssertFalse(
      compressionSource.contains("litLen &+="),
      "LocalBlobCompression.decompressPrefixIfNeeded must not use wrapping &+= on litLen"
    )
    XCTAssertFalse(
      compressionSource.contains("matchLen &+="),
      "LocalBlobCompression.decompressPrefixIfNeeded must not use wrapping &+= on matchLen"
    )

    let serializerSource = try readLocalSourceFile("LocalSerializer.swift")
    XCTAssertFalse(
      serializerSource.contains("return Int(value)"),
      "LocalSerializer.readInt64Wrapper must use Int(exactly: value) instead of trapping Int(value)"
    )
  }

  // MARK: - P2-27: Bundled Documents & NamedQuery Sequence Refresh and NoDocument(.zero) Removal

  func testP2_27_bundledDocumentsAndNamedQueryRefreshSeqAndRemoveZeroNoDocument() throws {
    let (store, sqlite) = try makeSQLiteLocalStore()
    defer { sqlite.close() }

    let t100 = Timestamp(seconds: 100, nanoseconds: 0)
    let t200 = Timestamp(seconds: 200, nanoseconds: 0)
    let doc1 = makeFoundDoc("items/d1", fields: ["v": .integer(1)], versionSeconds: 100)
    let doc2 = makeFoundDoc("items/d2", fields: ["v": .integer(2)], versionSeconds: 200)

    // 1. Reusing an umbrella target in applyBundledDocuments must advance its sequenceNumber.
    _ = try store.applyBundledDocuments([doc1], bundleID: "bundle-1")
    let umbrellaTarget = Target(path: ResourcePath(["__bundle__", "docs", "bundle-1"]))
    let umbrellaSeq1 = try XCTUnwrap(
      store.backend.targetCache.targetData(for: umbrellaTarget)?.sequenceNumber
    )

    _ = try store.applyBundledDocuments([doc1, doc2], bundleID: "bundle-1")
    let umbrellaSeq2 = try XCTUnwrap(
      store.backend.targetCache.targetData(for: umbrellaTarget)?.sequenceNumber
    )
    XCTAssertGreaterThan(
      umbrellaSeq2,
      umbrellaSeq1,
      "Reusing an umbrella bundle target in applyBundledDocuments must advance its sequenceNumber"
    )

    // 2. Updating a reused target in saveNamedQuery must advance its sequenceNumber.
    let namedTarget = Query(path: ResourcePath(["items"])).toTarget()
    let nq1 = NamedQuery(
      name: "all-items",
      bundledQuery: BundledQuery(target: namedTarget, limitType: .first),
      readTime: t100
    )
    try store.saveNamedQuery(nq1, matchingKeys: [doc1.key])
    let namedSeq1 = try XCTUnwrap(
      store.backend.targetCache.targetData(for: namedTarget)?.sequenceNumber
    )

    let nq2 = NamedQuery(
      name: "all-items",
      bundledQuery: BundledQuery(target: namedTarget, limitType: .first),
      readTime: t200
    )
    try store.saveNamedQuery(nq2, matchingKeys: [doc1.key, doc2.key])
    let namedSeq2 = try XCTUnwrap(
      store.backend.targetCache.targetData(for: namedTarget)?.sequenceNumber
    )
    XCTAssertGreaterThan(
      namedSeq2,
      namedSeq1,
      "Updating a reused target in saveNamedQuery must advance its sequenceNumber"
    )

    // 3. applyBundledDocuments must remove NoDocument(version: .zero) from remoteDocumentCache.
    let existingKey = DocumentKey(canonical: "items/remove_me")
    let freshZeroKey = DocumentKey(canonical: "items/fresh_zero_nodoc")
    try store.applyRemoteDocuments(
      [makeFoundDoc(existingKey.canonicalString, fields: ["v": .integer(1)], versionSeconds: 100)],
      snapshotVersion: t100
    )
    XCTAssertEqual(try store.backend.remoteDocumentCache.get(existingKey).state, .found)

    _ = try store.applyBundledDocuments(
      [
        MutableDocument(key: existingKey, state: .noDocument, version: .zero, readTime: .zero),
        MutableDocument(key: freshZeroKey, state: .noDocument, version: .zero, readTime: .zero),
      ],
      bundleID: "bundle-zero-nodoc"
    )

    XCTAssertEqual(
      try store.backend.remoteDocumentCache.get(existingKey).state,
      .invalid,
      "applyBundledDocuments must remove existing doc when given NoDocument(version: .zero)"
    )
    XCTAssertEqual(
      try store.backend.remoteDocumentCache.get(freshZeroKey).state,
      .invalid,
      "applyBundledDocuments must not insert a zero-version NoDocument tombstone"
    )
  }

  // MARK: - P2-28: Closed-Database Mutators Throw & close() Increments rollbackGeneration

  func testP2_28_closedSQLiteMutatorsThrowAndCloseIncrementsRollbackGeneration() throws {
    let sqlite = try SQLitePersistence(fileURL: nil)
    let serializer = FirestoreSerializer(databaseID: testDatabaseID)
    let localSer = LocalSerializer(remoteSerializer: serializer)

    let mq = SQLiteMutationQueue(sqlite: sqlite, uid: "u1", localSerializer: localSer)
    let tc = SQLiteTargetCache(sqlite: sqlite, localSerializer: localSer)
    let oc = SQLiteDocumentOverlayCache(sqlite: sqlite, uid: "u1", serializer: serializer)
    let bc = SQLiteBundleCache(sqlite: sqlite, localSerializer: localSer)
    let im = SQLiteIndexManager(sqlite: sqlite, localSerializer: localSer)
    let rc = SQLiteRemoteDocumentCache(sqlite: sqlite, localSerializer: localSer)

    // Seed baseline records before closing so caches have warm state.
    let key = DocumentKey(canonical: "c/d1")
    let t1 = Timestamp(seconds: 10, nanoseconds: 0)
    let mut = Mutation.set(
      key: key,
      data: ObjectValue(stringKeyed: ["v": .integer(1)]),
      precondition: .none,
      transforms: []
    )
    let seedBatch = try mq.addMutationBatch(
      localWriteTime: t1,
      baseMutations: [],
      mutations: [mut]
    )
    let tid = try tc.allocateTargetID()
    let seedTarget = Query(path: ResourcePath(["c"])).toTarget()
    let td = TargetData(target: seedTarget, targetID: tid, sequenceNumber: 1)
    try tc.addTargetData(td)
    try oc.saveOverlays(largestBatchID: seedBatch.batchID, overlays: [key: mut])
    let meta = BundleMetadata(
      bundleID: "b1",
      schemaVersion: 1,
      createTime: t1,
      totalDocuments: 1,
      totalBytes: 64
    )
    let nq = NamedQuery(
      name: "q1",
      bundledQuery: BundledQuery(target: seedTarget),
      readTime: t1
    )
    try bc.saveBundleMetadata(meta)
    try bc.saveNamedQuery(nq)
    let idx = FieldIndex(
      collectionGroup: "c",
      segments: [FieldIndexSegment(fieldPath: FieldPath(["v"]), kind: .ascending)]
    )
    try im.addFieldIndex(idx)
    let doc = makeFoundDoc("c/d1", fields: ["v": .integer(1)], versionSeconds: 10)
    try rc.add(doc, readTime: t1)

    let genBefore = sqlite.rollbackGeneration
    sqlite.close()

    XCTAssertGreaterThan(
      sqlite.rollbackGeneration,
      genBefore,
      "SQLitePersistence.close() must increment rollbackGeneration to invalidate sibling caches"
    )

    func assertThrowsSQLite(_ label: String, _ block: () throws -> Void) {
      XCTAssertThrowsError(try block(), "\(label) must throw SQLiteError after sqlite.close()") {
        error in
        XCTAssertTrue(error is SQLiteError, "\(label) expected SQLiteError, got \(error)")
      }
    }

    assertThrowsSQLite("SQLitePersistence.setGlobal") {
      try sqlite.setGlobal(name: "after_close", value: Data([1]))
    }
    assertThrowsSQLite("SQLitePersistence.recordDataMigration") {
      try sqlite.recordDataMigration("after_close")
    }
    assertThrowsSQLite("SQLiteMutationQueue.addMutationBatch") {
      _ = try mq.addMutationBatch(localWriteTime: t1, baseMutations: [], mutations: [mut])
    }
    assertThrowsSQLite("SQLiteMutationQueue.removeMutationBatch") {
      try mq.removeMutationBatch(seedBatch)
    }
    assertThrowsSQLite("SQLiteMutationQueue.acknowledgeBatch") {
      try mq.acknowledgeBatch(seedBatch, streamToken: Data([1]))
    }
    assertThrowsSQLite("SQLiteMutationQueue.setLastStreamToken") {
      try mq.setLastStreamToken(Data([1]))
    }
    assertThrowsSQLite("SQLiteTargetCache.allocateTargetID") {
      _ = try tc.allocateTargetID()
    }
    assertThrowsSQLite("SQLiteTargetCache.nextSequenceNumber") {
      _ = try tc.nextSequenceNumber()
    }
    assertThrowsSQLite("SQLiteTargetCache.addTargetData") {
      try tc.addTargetData(td)
    }
    assertThrowsSQLite("SQLiteTargetCache.removeTargetData") {
      try tc.removeTargetData(td)
    }
    assertThrowsSQLite("SQLiteTargetCache.addMatchingKeys") {
      try tc.addMatchingKeys([key], forTargetID: tid)
    }
    assertThrowsSQLite("SQLiteTargetCache.removeMatchingKeys(forTargetID:)") {
      try tc.removeMatchingKeys(forTargetID: tid)
    }
    assertThrowsSQLite("SQLiteTargetCache.setLastRemoteSnapshotVersion") {
      try tc.setLastRemoteSnapshotVersion(Timestamp(seconds: 20, nanoseconds: 0))
    }
    assertThrowsSQLite("SQLiteDocumentOverlayCache.saveOverlays") {
      try oc.saveOverlays(largestBatchID: 99, overlays: [key: mut])
    }
    assertThrowsSQLite("SQLiteDocumentOverlayCache.removeOverlays(forBatchID:)") {
      try oc.removeOverlays(forBatchID: seedBatch.batchID)
    }
    assertThrowsSQLite("SQLiteDocumentOverlayCache.removeOverlays(for:)") {
      try oc.removeOverlays(for: [key])
    }
    assertThrowsSQLite("SQLiteBundleCache.saveBundleMetadata") {
      try bc.saveBundleMetadata(meta)
    }
    assertThrowsSQLite("SQLiteBundleCache.saveNamedQuery") {
      try bc.saveNamedQuery(nq)
    }
    assertThrowsSQLite("SQLiteIndexManager.addFieldIndex") {
      try im.addFieldIndex(
        FieldIndex(
          collectionGroup: "other",
          segments: [FieldIndexSegment(fieldPath: FieldPath(["x"]), kind: .ascending)]
        )
      )
    }
    assertThrowsSQLite("SQLiteIndexManager.configureFieldIndexes") {
      try im.configureFieldIndexes([idx])
    }
    assertThrowsSQLite("SQLiteIndexManager.deleteAllFieldIndexes") {
      try im.deleteAllFieldIndexes()
    }
    assertThrowsSQLite("SQLiteIndexManager.updateIndexState") {
      try im.updateIndexState(for: 1, user: User(uid: "u1"), offset: .none)
    }
    assertThrowsSQLite("SQLiteIndexManager.updateIndexEntries") {
      try im.updateIndexEntries(for: [doc], user: User(uid: "u1"))
    }
    assertThrowsSQLite("SQLiteIndexManager.removeIndexEntries") {
      try im.removeIndexEntries(for: [key])
    }
    assertThrowsSQLite("SQLiteRemoteDocumentCache.removeAll") {
      try rc.removeAll([key])
    }
  }

  // MARK: - P2-29: SQLitePersistence+Helpers Column Call Order & OOM Handling

  // EPHEMERAL: SQLite C API `sqlite3_column_text`/`sqlite3_column_blob` call ordering before
  // `sqlite3_column_bytes` and `SQLITE_NOMEM` nil-pointer handling cannot be safely fault-injected
  // in-process without destabilizing the XCTest process; verify source order directly.
  func testP2_29_sqliteColumnHelpersCallTextAndBlobBeforeBytesAndDoNotMaskOOM() throws {
    let source = try readLocalSourceFile("SQLitePersistence+Helpers.swift")

    let utf8Start = try XCTUnwrap(source.range(of: "static func columnUTF8(")?.lowerBound)
    let blobStart = try XCTUnwrap(source.range(of: "static func columnBlob(")?.lowerBound)
    let stepStart = try XCTUnwrap(source.range(of: "func stepDone(")?.lowerBound)

    let utf8Body = String(source[utf8Start ..< blobStart])
    let textCall = try XCTUnwrap(utf8Body.range(of: "sqlite3_column_text")?.lowerBound)
    let utf8BytesCall = try XCTUnwrap(utf8Body.range(of: "sqlite3_column_bytes")?.lowerBound)
    XCTAssertLessThan(
      textCall,
      utf8BytesCall,
      "columnUTF8 must call sqlite3_column_text before sqlite3_column_bytes"
    )

    let blobBody = String(source[blobStart ..< stepStart])
    let blobCall = try XCTUnwrap(blobBody.range(of: "sqlite3_column_blob")?.lowerBound)
    let blobBytesCall = try XCTUnwrap(blobBody.range(of: "sqlite3_column_bytes")?.lowerBound)
    XCTAssertLessThan(
      blobCall,
      blobBytesCall,
      "columnBlob must call sqlite3_column_blob before sqlite3_column_bytes"
    )
    XCTAssertFalse(
      blobBody.contains("guard let ptr = sqlite3_column_blob(stmt, index) else { return Data() }"),
      "columnBlob must not mask an OOM nil pointer as empty Data()"
    )
  }

  // MARK: - P2-30: Cache State Monotonicity & Unbounded Target RAM Map Prevention

  func testP2_30_sqliteCacheStateMonotonicityAndUnboundedTargetMapPrevention() throws {
    let localSer = LocalSerializer(
      remoteSerializer: FirestoreSerializer(databaseID: testDatabaseID)
    )

    // 1. SQLiteMutationQueue.acknowledgeBatch must never regress last_acknowledged_batch_id in SQL.
    do {
      let sqlite = try SQLitePersistence(fileURL: nil)
      defer { sqlite.close() }
      let mq = SQLiteMutationQueue(sqlite: sqlite, uid: "u1", localSerializer: localSer)
      let t1 = Timestamp(seconds: 10, nanoseconds: 0)
      let mut1 = Mutation.set(
        key: DocumentKey(canonical: "c/d1"),
        data: ObjectValue(stringKeyed: ["v": .integer(1)]),
        precondition: .none,
        transforms: []
      )
      let mut2 = Mutation.set(
        key: DocumentKey(canonical: "c/d2"),
        data: ObjectValue(stringKeyed: ["v": .integer(2)]),
        precondition: .none,
        transforms: []
      )
      let b1 = try mq.addMutationBatch(localWriteTime: t1, baseMutations: [], mutations: [mut1])
      let b2 = try mq.addMutationBatch(localWriteTime: t1, baseMutations: [], mutations: [mut2])
      XCTAssertGreaterThan(b2.batchID, b1.batchID)

      try mq.acknowledgeBatch(b2, streamToken: Data([0x02]))
      try mq.acknowledgeBatch(b1, streamToken: Data([0x03]))

      XCTAssertEqual(
        try sqlite.querySingleString(
          "SELECT last_acknowledged_batch_id FROM mutation_queues WHERE uid = 'u1';"
        ),
        String(b2.batchID),
        "acknowledgeBatch must not regress last_acknowledged_batch_id in SQLite"
      )
      let freshMQ = SQLiteMutationQueue(sqlite: sqlite, uid: "u1", localSerializer: localSer)
      XCTAssertEqual(try freshMQ.highestAcknowledgedBatchID(), b2.batchID)
    }

    // 2. SQLiteIndexManager.nextIndexSequenceNumber must stay monotonic across DB reopen/restart.
    do {
      let dbURL = makeAuditTempSQLiteURL(prefix: "p2-30-index-seq")
      defer { cleanupSQLiteFiles(at: dbURL) }

      var indexID: Int32 = -1
      var maxSeqBefore: Int64 = 0
      do {
        let sqlite = try SQLitePersistence(fileURL: dbURL)
        defer { sqlite.close() }
        let im = SQLiteIndexManager(sqlite: sqlite, localSerializer: localSer)
        try im.addFieldIndex(
          FieldIndex(
            collectionGroup: "items",
            segments: [FieldIndexSegment(fieldPath: FieldPath(["score"]), kind: .ascending)]
          )
        )
        indexID = try XCTUnwrap(im.fieldIndexes(for: "items").first?.indexID)
        for step in Int64(1) ... 3 {
          try im.updateIndexState(
            for: indexID,
            user: User(uid: "u1"),
            offset: IndexOffset(
              readTime: Timestamp(seconds: step * 10, nanoseconds: 0),
              documentKey: DocumentKey(canonical: "items/d\(step)"),
              largestBatchID: -1
            )
          )
        }
        maxSeqBefore = try XCTUnwrap(
          Int64(
            XCTUnwrap(
              sqlite.querySingleString("SELECT MAX(sequence_number) FROM index_state;")
            )
          )
        )
        XCTAssertGreaterThanOrEqual(maxSeqBefore, 3)
      }

      do {
        let reopened = try SQLitePersistence(fileURL: dbURL)
        defer { reopened.close() }
        let im2 = SQLiteIndexManager(sqlite: reopened, localSerializer: localSer)
        try im2.updateIndexState(
          for: indexID,
          user: User(uid: "u1"),
          offset: IndexOffset(
            readTime: Timestamp(seconds: 40, nanoseconds: 0),
            documentKey: DocumentKey(canonical: "items/d4"),
            largestBatchID: -1
          )
        )
        let seqSQL =
          "SELECT sequence_number FROM index_state WHERE index_id = \(indexID) AND uid = 'u1';"
        let newSeq = try XCTUnwrap(
          Int64(XCTUnwrap(reopened.querySingleString(seqSQL)))
        )
        XCTAssertGreaterThan(
          newSeq,
          maxSeqBefore,
          "SQLiteIndexManager.nextIndexSequenceNumber must continue monotonically after DB reopen"
        )
      }
    }

    // 3. SQLiteTargetCache.allTargetData() must not unconditionally bloat inMemoryTargetsByTarget.
    do {
      let dbURL = makeAuditTempSQLiteURL(prefix: "p2-30-target-ram")
      defer { cleanupSQLiteFiles(at: dbURL) }

      do {
        let sqlite = try SQLitePersistence(fileURL: dbURL)
        defer { sqlite.close() }
        let tc = SQLiteTargetCache(sqlite: sqlite, localSerializer: localSer)
        try sqlite.runTransaction("seed-targets") {
          for i in 1 ... 50 {
            let tid = try tc.allocateTargetID()
            let seq = try tc.nextSequenceNumber()
            let target = Query(path: ResourcePath(["col_\(i)"])).toTarget()
            try tc.addTargetData(TargetData(target: target, targetID: tid, sequenceNumber: seq))
          }
        }
      }

      do {
        let reopened = try SQLitePersistence(fileURL: dbURL)
        defer { reopened.close() }
        let coldCache = SQLiteTargetCache(sqlite: reopened, localSerializer: localSer)
        let allTargets = try coldCache.allTargetData()
        XCTAssertEqual(allTargets.count, 50)

        let inMemoryCount = Mirror(reflecting: coldCache).children
          .first(where: { $0.label == "inMemoryTargetsByTarget" })
          .map { Mirror(reflecting: $0.value).children.count } ?? 0
        XCTAssertEqual(
          inMemoryCount,
          0,
          "SQLiteTargetCache.allTargetData() must not populate inMemoryTargetsByTarget"
        )
      }
    }
  }

  // MARK: - P2-31: Unindexed Group DELETE Skip & DESC Inequality Type-Range Clamping

  func testP2_31_updateIndexEntriesSkipsUnindexedGroupsAndClampsDescInequalityBounds() throws {
    let (store, sqlite) = try makeSQLiteLocalStore()
    defer { sqlite.close() }

    // Part 1: updateIndexEntries skips DELETE FROM index_entries for unindexed collection groups.
    try store.addCompositeIndex(
      FieldIndex(
        collectionGroup: "indexed_col",
        segments: [FieldIndexSegment(fieldPath: FieldPath(["a"]), kind: .ascending)]
      )
    )

    let trace = Pass2SQLTraceCollector()
    sqlite.installSQLTrace { trace.record($0) }
    defer { sqlite.installSQLTrace(nil) }

    try store.applyRemoteDocuments(
      [makeFoundDoc("unindexed_col/d1", fields: ["a": .integer(1)], versionSeconds: 10)],
      snapshotVersion: Timestamp(seconds: 10, nanoseconds: 0)
    )
    let deletesOnUnindexed = trace.snapshot().filter {
      $0.uppercased().contains("DELETE FROM INDEX_ENTRIES")
    }
    XCTAssertTrue(
      deletesOnUnindexed.isEmpty,
      "updateIndexEntries must skip DELETE FROM index_entries for documents in unindexed groups"
    )

    // Part 2: DESC one-sided inequality `score > 5` must bound scan to numeric type range.
    sqlite.installSQLTrace(nil)
    try store.addCompositeIndex(
      FieldIndex(
        collectionGroup: "scores_desc",
        segments: [FieldIndexSegment(fieldPath: FieldPath(["score"]), kind: .descending)]
      )
    )
    try store.applyRemoteDocuments(
      [
        makeFoundDoc("scores_desc/num_low", fields: ["score": .integer(2)], versionSeconds: 20),
        makeFoundDoc("scores_desc/num_high", fields: ["score": .integer(10)], versionSeconds: 21),
        makeFoundDoc(
          "scores_desc/str_doc",
          fields: ["score": .string("hello")],
          versionSeconds: 22
        ),
        makeFoundDoc(
          "scores_desc/map_doc",
          fields: ["score": .mapFromStrings(["k": .integer(1)])],
          versionSeconds: 23
        ),
      ],
      snapshotVersion: Timestamp(seconds: 30, nanoseconds: 0)
    )
    _ = try store.backfillIndexes()

    let descQuery = Query(
      path: ResourcePath(["scores_desc"]),
      filters: [.field(FieldPath(["score"]), .greaterThan, .integer(5))],
      orderBy: [OrderBy(field: FieldPath(["score"]), direction: .descending)]
    )
    let descMatchedKeys = try XCTUnwrap(
      store.backend.documentsMatchingIndex(for: descQuery.toTarget(), user: store.currentUser)
    )
    XCTAssertEqual(
      descMatchedKeys,
      [DocumentKey(canonical: "scores_desc/num_high")],
      "DESC inequality score > 5 must clamp bounds to numeric type range and skip string/map docs"
    )

    // Symmetric ASC one-sided inequality `score < 5` must exclude null/boolean docs.
    try store.addCompositeIndex(
      FieldIndex(
        collectionGroup: "scores_asc",
        segments: [FieldIndexSegment(fieldPath: FieldPath(["score"]), kind: .ascending)]
      )
    )
    try store.applyRemoteDocuments(
      [
        makeFoundDoc("scores_asc/null_doc", fields: ["score": .null], versionSeconds: 40),
        makeFoundDoc("scores_asc/bool_doc", fields: ["score": .boolean(true)], versionSeconds: 41),
        makeFoundDoc("scores_asc/num_low", fields: ["score": .integer(2)], versionSeconds: 42),
        makeFoundDoc("scores_asc/num_high", fields: ["score": .integer(10)], versionSeconds: 43),
      ],
      snapshotVersion: Timestamp(seconds: 50, nanoseconds: 0)
    )
    _ = try store.backfillIndexes()

    let ascQuery = Query(
      path: ResourcePath(["scores_asc"]),
      filters: [.field(FieldPath(["score"]), .lessThan, .integer(5))],
      orderBy: [OrderBy(field: FieldPath(["score"]), direction: .ascending)]
    )
    let ascMatchedKeys = try XCTUnwrap(
      store.backend.documentsMatchingIndex(for: ascQuery.toTarget(), user: store.currentUser)
    )
    XCTAssertEqual(
      ascMatchedKeys,
      [DocumentKey(canonical: "scores_asc/num_low")],
      "ASC inequality score < 5 must clamp bounds to numeric type range and skip null/boolean docs"
    )
  }

  // MARK: - P2-32: installSQLTrace Keeps Previous TraceBox Alive Across sqlite3_trace_v2

  func testP2_32_installSQLTraceReplacesCleanlyAndKeepsPriorBoxAliveAcrossTraceV2() throws {
    // Part 1 (behavioral): replacing trace callback routes SQL only to the new callback and
    // releases the prior callback after replacement.
    let sqlite = try SQLitePersistence(fileURL: nil)
    defer { sqlite.close() }

    let flag1 = Pass2DeinitFlag()
    let trace1 = Pass2SQLTraceCollector()
    let trace2 = Pass2SQLTraceCollector()

    autoreleasepool {
      let sentinel = Pass2TraceSentinel(flag: flag1)
      sqlite.installSQLTrace { sql in
        _ = sentinel
        trace1.record(sql)
      }
      _ = try? sqlite.querySingleString("SELECT 1;")
      XCTAssertFalse(trace1.snapshot().isEmpty)
      XCTAssertFalse(flag1.isDeinitialized)

      sqlite.installSQLTrace { sql in
        trace2.record(sql)
      }
    }
    XCTAssertTrue(flag1.isDeinitialized, "Previous TraceBox must deallocate after replacement")
    let count1AfterReplace = trace1.snapshot().count
    _ = try sqlite.querySingleString("SELECT 2;")
    XCTAssertEqual(trace1.snapshot().count, count1AfterReplace)
    XCTAssertFalse(trace2.snapshot().isEmpty)
    sqlite.installSQLTrace(nil)

    // Part 2:
    // EPHEMERAL: A concurrent FULLMUTEX use-after-free window between `traceBox = box` and
    // `sqlite3_trace_v2` cannot be deterministically reproduced without triggering UB; verify
    // `SQLitePersistence.installSQLTrace` keeps prior `traceBox` alive across `sqlite3_trace_v2`.
    let source = try readLocalSourceFile("SQLitePersistence.swift")
    let fnStart = try XCTUnwrap(source.range(of: "public func installSQLTrace(")?.lowerBound)
    let fnEnd = try XCTUnwrap(source.range(of: "private func excludeFromBackup(")?.lowerBound)
    let body = String(source[fnStart ..< fnEnd])
    let boxInitIdx = try XCTUnwrap(body.range(of: "let box = TraceBox(callback)")?.lowerBound)
    let tail = String(body[boxInitIdx...])
    let assignIdx = try XCTUnwrap(tail.range(of: "traceBox = box")?.lowerBound)
    let traceV2Idx = try XCTUnwrap(tail.range(of: "sqlite3_trace_v2(")?.lowerBound)

    let assignsAfterTraceV2 = assignIdx > traceV2Idx
    let prefixBeforeAssign = String(tail[..<assignIdx])
    let retainsPreviousBox = prefixBeforeAssign.contains("= traceBox")
      || tail.contains("withExtendedLifetime")
    XCTAssertTrue(
      assignsAfterTraceV2 || retainsPreviousBox,
      "installSQLTrace must retain the previous TraceBox until after sqlite3_trace_v2 returns"
    )
  }

  // MARK: - P3-14: WireFieldPredicate Corrupt Map Entry Missing Value Fallback

  func testP3_14_wireFieldPredicateFallsBackToFullDecodeWhenMapEntryValueMissing() throws {
    let serializer = FirestoreSerializer(databaseID: testDatabaseID)
    let localSer = LocalSerializer(remoteSerializer: serializer)

    // Craft a corrupt MaybeDocument payload whose embedded Document map entry has field 1 (key)
    // = "status" and omits field 2 (value).
    var corrupt = ProtobufWriter()
    corrupt.writeInt64(fieldNumber: 1, value: 10)
    corrupt.writeMessage(fieldNumber: 4) { docW in
      docW.writeMessage(fieldNumber: 2) { entryW in
        entryW.writeString(fieldNumber: 1, value: "status")
        // Intentionally omit field 2 (`value`).
      }
    }
    let corruptBlob = corrupt.data

    // Confirm full decode rejects this corrupt payload with SerializerError.
    XCTAssertThrowsError(
      try localSer.decodeMaybeDocument(
        corruptBlob,
        key: DocumentKey(canonical: "items/corrupt"),
        state: .found,
        readTime: Timestamp(seconds: 10, nanoseconds: 0)
      )
    ) { error in
      XCTAssertTrue(error is SerializerError, "Expected SerializerError, got \(error)")
    }

    // Unit check: WireFieldPredicate must return true so full decode surfaces the corruption error.
    let predicate = WireFieldPredicate(
      conditions: [
        WireFieldPredicate.Condition(fieldName: "status", op: .equal, rhs: .string("open")),
      ]
    )
    let mightMatch = corruptBlob.withUnsafeBytes { raw in
      predicate.mightMatch(
        maybeDocumentBytes: raw.bindMemory(to: UInt8.self),
        serializer: serializer
      )
    }
    XCTAssertTrue(
      mightMatch,
      "WireFieldPredicate must return true when a corrupt map entry omits field 2 (value)"
    )

    // End-to-end SQLite scan check: querying the collection must surface the decode error.
    let (store, sqlite) = try makeSQLiteLocalStore()
    defer { sqlite.close() }
    let encodedPath = EncodedPath.encode(ResourcePath(["items", "corrupt"]))
    let encodedCol = EncodedPath.encode(ResourcePath(["items"]))
    try sqlite.withPreparedStatement(
      """
      INSERT INTO remote_documents
        (path, collection_path, collection_group, document_type,
         read_time_seconds, read_time_nanos, contents)
      VALUES (?1, ?2, 'items', 1, 10, 0, ?3);
      """
    ) { stmt in
      bindRawUTF8(stmt, index: 1, encodedPath)
      bindRawUTF8(stmt, index: 2, encodedCol)
      bindRawBlob(stmt, index: 3, corruptBlob)
      try sqlite.stepDone(stmt)
    }

    let query = Query(
      path: ResourcePath(["items"]),
      filters: [.field(FieldPath(["status"]), .equal, .string("open"))]
    )
    XCTAssertThrowsError(
      try store.executeQuery(query),
      "SQLite filtered scan must not swallow map-entry corruption behind WireFieldPredicate"
    ) { error in
      XCTAssertTrue(error is SerializerError, "Expected SerializerError, got \(error)")
    }
  }

  // MARK: - P3-15, P3-16, P3-17: Overlay Pruning, Unknown Enums, Empty Path & DocC Hygiene

  func testP3_15_memoryOverlayPrunesByBatchAndLocalSerializerRejectsUnknownEnums() throws {
    // 1. MemoryDocumentOverlayCache.saveOverlays must prune empty batch sets from byBatch.
    let overlayCache = MemoryDocumentOverlayCache()
    let key = DocumentKey(canonical: "c/d1")
    for batchID in Int32(1) ... 10 {
      let mut = Mutation.set(
        key: key,
        data: ObjectValue(stringKeyed: ["step": .integer(Int64(batchID))]),
        precondition: .none,
        transforms: []
      )
      try overlayCache.saveOverlays(largestBatchID: batchID, overlays: [key: mut])
    }
    let byBatchCount = Mirror(reflecting: overlayCache).children
      .first(where: { $0.label == "byBatch" })
      .map { Mirror(reflecting: $0.value).children.count }
    XCTAssertEqual(
      byBatchCount,
      1,
      "MemoryDocumentOverlayCache.saveOverlays must prune empty sets from byBatch"
    )

    // 2. LocalSerializer must throw SerializerError on unknown FieldIndexSegment.Kind codes.
    let localSer = LocalSerializer(
      remoteSerializer: FirestoreSerializer(databaseID: testDatabaseID)
    )
    var badOrderIndex = ProtobufWriter()
    badOrderIndex.writeString(fieldNumber: 1, value: "items")
    badOrderIndex.writeMessage(fieldNumber: 3) { segW in
      segW.writeString(fieldNumber: 1, value: "score")
      segW.writeEnum(fieldNumber: 2, rawValue: 99)
    }
    XCTAssertThrowsError(
      try localSer.decodeFieldIndex(badOrderIndex.data, indexID: 1),
      "LocalSerializer.decodeFieldIndex must reject unknown segment order enum code 99"
    ) { error in
      XCTAssertTrue(error is SerializerError, "Expected SerializerError, got \(error)")
    }

    var badArrayConfigIndex = ProtobufWriter()
    badArrayConfigIndex.writeString(fieldNumber: 1, value: "items")
    badArrayConfigIndex.writeMessage(fieldNumber: 3) { segW in
      segW.writeString(fieldNumber: 1, value: "tags")
      segW.writeEnum(fieldNumber: 3, rawValue: 99)
    }
    XCTAssertThrowsError(
      try localSer.decodeFieldIndex(badArrayConfigIndex.data, indexID: 2),
      "LocalSerializer.decodeFieldIndex must reject unknown array_config enum code 99"
    ) { error in
      XCTAssertTrue(error is SerializerError, "Expected SerializerError, got \(error)")
    }

    // 3. LocalSerializer must throw SerializerError on unknown CompositeFilter.op codes.
    var badCompositeBundledQuery = ProtobufWriter()
    badCompositeBundledQuery.writeMessage(fieldNumber: 1) { targetW in
      targetW.writeString(fieldNumber: 1, value: "items")
      targetW.writeMessage(fieldNumber: 3) { filterW in
        filterW.writeMessage(fieldNumber: 1) { compW in
          compW.writeEnum(fieldNumber: 1, rawValue: 99)
        }
      }
    }
    XCTAssertThrowsError(
      try localSer.decodeBundledQuery(badCompositeBundledQuery.data),
      "LocalSerializer.decodeBundledQuery must reject unknown CompositeFilter.op enum code 99"
    ) { error in
      XCTAssertTrue(error is SerializerError, "Expected SerializerError, got \(error)")
    }
  }

  func testP3_17_sqliteRemoteDocumentCacheRejectsEmptyEncodedPath() throws {
    let sqlite = try SQLitePersistence(fileURL: nil)
    defer { sqlite.close() }
    let localSer = LocalSerializer(
      remoteSerializer: FirestoreSerializer(databaseID: testDatabaseID)
    )
    let cache = SQLiteRemoteDocumentCache(sqlite: sqlite, localSerializer: localSer)

    let encodedCol = EncodedPath.encode(ResourcePath(["items"]))
    try sqlite.withPreparedStatement(
      """
      INSERT INTO remote_documents
        (path, collection_path, collection_group, document_type,
         read_time_seconds, read_time_nanos, contents)
      VALUES ('', ?1, 'items', 1, 10, 0, NULL);
      """
    ) { stmt in
      bindRawUTF8(stmt, index: 1, encodedCol)
      try sqlite.stepDone(stmt)
    }

    XCTAssertThrowsError(
      try cache.getDocumentsInCollection(ResourcePath(["items"]), sinceReadTime: .zero),
      "SQLiteRemoteDocumentCache must reject empty meta.pathLength == 0 as invalidEncodedPath"
    ) { error in
      XCTAssertTrue(error is SQLiteError, "Expected SQLiteError, got \(error)")
    }
  }

  // EPHEMERAL: Documentation completeness, `// SAFETY:` annotation coverage, and unused schema
  // table disposition are static source invariants checked directly on the Local/SQLite files.
  func testP3_15_16_17_localAndSQLiteDocCSafetyAndSchemaHygiene() throws {
    // 1. Public DocC coverage on SQLite*, LocalSerializer, and WireFieldPredicate (P3-15, P3-17).
    let filesToAudit = [
      "LocalSerializer.swift",
      "WireFieldPredicate.swift",
      "SQLitePersistence.swift",
      "SQLitePersistence+Helpers.swift",
      "SQLiteSchema.swift",
    ]
    var allUndocumented: [String] = []
    for file in filesToAudit {
      try allUndocumented.append(contentsOf: findUndocumentedPublicDeclarations(in: file))
    }
    XCTAssertTrue(
      allUndocumented.isEmpty,
      "All public declarations in Local/SQLite files must have /// DocC comments; missing:\n"
        + allUndocumented.joined(separator: "\n")
    )

    // 2. LocalBlobCompression.compressIfBeneficial must annotate Unsafe* pointer math with SAFETY.
    let compressionSource = try readLocalSourceFile("LocalBlobCompression.swift")
    let compressStart = try XCTUnwrap(
      compressionSource.range(of: "static func compressIfBeneficial(")?.lowerBound
    )
    let decompressStart = try XCTUnwrap(
      compressionSource.range(of: "static func decompressIfNeeded(")?.lowerBound
    )
    let compressBody = String(compressionSource[compressStart ..< decompressStart])
    XCTAssertTrue(
      compressBody.contains("// SAFETY:"),
      "LocalBlobCompression.compressIfBeneficial must include // SAFETY: comments for pointer math"
    )

    // 3. P3-16: unused `collection_parents` table in SQLiteSchema.swift must be removed or
    // explicitly documented.
    let schemaSource = try readLocalSourceFile("SQLiteSchema.swift")
    let createsCollectionParents = schemaSource.contains(
      "CREATE TABLE IF NOT EXISTS collection_parents"
    )
    let documentsCollectionParents = schemaSource
      .components(separatedBy: "\n")
      .contains { line in
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        return trimmed.hasPrefix("//") && trimmed.contains("collection_parents")
      }
    XCTAssertTrue(
      !createsCollectionParents || documentsCollectionParents,
      "SQLiteSchema.swift must remove or explicitly document the unused collection_parents table"
    )
  }
}
