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
import Foundation
import XCTest

final class LocalIndexAndPersistenceTests: XCTestCase {
  private let databaseID = DatabaseID(projectID: "local-index-test", databaseID: "(default)")

  private func makeTempDBURL(_ prefix: String) -> URL {
    FileManager.default.temporaryDirectory
      .appendingPathComponent("\(prefix)-\(UUID().uuidString).sqlite3")
  }

  private func cleanupDB(at url: URL) {
    for suffix in ["", "-wal", "-shm"] {
      try? FileManager.default.removeItem(atPath: url.path + suffix)
    }
  }

  private func makeDoc(_ path: String,
                       fields: [String: FirestoreValue],
                       versionSeconds: Int64) -> MutableDocument {
    let ver = Timestamp(seconds: versionSeconds, nanoseconds: 0)
    return MutableDocument(
      key: DocumentKey(canonical: path),
      state: .found,
      version: ver,
      readTime: ver,
      data: ObjectValue(stringKeyed: fields)
    )
  }

  func testOverlayCacheCompletesTruncatedBatchOnBoundedQuery() throws {
    let url = makeTempDBURL("overlay-batch-completion")
    defer { cleanupDB(at: url) }
    let sqlite = try SQLitePersistence(fileURL: url)
    defer { sqlite.close() }

    let serializer = FirestoreSerializer(databaseID: databaseID)
    let cache = SQLiteDocumentOverlayCache(sqlite: sqlite, uid: "u1", serializer: serializer)

    // Batch 1 has 2 docs, Batch 2 has 4 docs in the same collection group.
    try cache.saveOverlays(
      largestBatchID: 1,
      overlays: [
        DocumentKey(canonical: "items/a1"): .set(
          key: DocumentKey(canonical: "items/a1"),
          data: ObjectValue(stringKeyed: ["v": .integer(1)]),
          precondition: .none,
          transforms: []
        ),
        DocumentKey(canonical: "items/a2"): .set(
          key: DocumentKey(canonical: "items/a2"),
          data: ObjectValue(stringKeyed: ["v": .integer(2)]),
          precondition: .none,
          transforms: []
        ),
      ]
    )
    try cache.saveOverlays(
      largestBatchID: 2,
      overlays: [
        DocumentKey(canonical: "items/b1"): .set(
          key: DocumentKey(canonical: "items/b1"),
          data: ObjectValue(stringKeyed: ["v": .integer(3)]),
          precondition: .none,
          transforms: []
        ),
        DocumentKey(canonical: "items/b2"): .set(
          key: DocumentKey(canonical: "items/b2"),
          data: ObjectValue(stringKeyed: ["v": .integer(4)]),
          precondition: .none,
          transforms: []
        ),
        DocumentKey(canonical: "items/b3"): .set(
          key: DocumentKey(canonical: "items/b3"),
          data: ObjectValue(stringKeyed: ["v": .integer(5)]),
          precondition: .none,
          transforms: []
        ),
        DocumentKey(canonical: "items/b4"): .set(
          key: DocumentKey(canonical: "items/b4"),
          data: ObjectValue(stringKeyed: ["v": .integer(6)]),
          precondition: .none,
          transforms: []
        ),
      ]
    )

    // Requesting count = 3 lands mid-way inside Batch 2; the second query must append b2, b3, b4.
    let result = try cache.getOverlays(inCollectionGroup: "items", sinceBatchID: -1, count: 3)
    XCTAssertEqual(result.count, 6)
    XCTAssertNotNil(result[DocumentKey(canonical: "items/b4")])
  }

  func testCompositeIndexSupportsOrInNotInNotEqualArrayContainsAnyCursorsAndLimitToLast() throws {
    let url = makeTempDBURL("composite-index-operators")
    defer { cleanupDB(at: url) }
    let sqlite = try SQLitePersistence(fileURL: url)
    defer { sqlite.close() }

    let store = LocalStore(
      persistence: sqlite,
      initialUser: User(uid: "u1"),
      databaseID: databaseID
    )

    let docs = [
      makeDoc("products/p1", fields: [
        "cat": .string("books"),
        "price": .integer(10),
        "tags": .array([.string("a"), .string("x")]),
      ], versionSeconds: 10),
      makeDoc("products/p2", fields: [
        "cat": .string("books"),
        "price": .integer(20),
        "tags": .array([.string("b")]),
      ], versionSeconds: 11),
      makeDoc("products/p3", fields: [
        "cat": .string("games"),
        "price": .integer(30),
        "tags": .array([.string("c"), .string("y")]),
      ], versionSeconds: 12),
      makeDoc("products/p4", fields: [
        "cat": .string("music"),
        "price": .integer(40),
        "tags": .array([.string("d")]),
      ], versionSeconds: 13),
      makeDoc("products/p5", fields: [
        "cat": .string("books"),
        "price": .integer(50),
        "tags": .array([.string("a")]),
      ], versionSeconds: 14),
    ]
    try store.applyRemoteDocuments(docs, snapshotVersion: Timestamp(seconds: 20, nanoseconds: 0))

    try store.configureCompositeIndexes([
      FieldIndex(
        collectionGroup: "products",
        segments: [
          FieldIndexSegment(fieldPath: FieldPath(["cat"]), kind: .ascending),
          FieldIndexSegment(fieldPath: FieldPath(["price"]), kind: .ascending),
        ]
      ),
      FieldIndex(
        collectionGroup: "products",
        segments: [
          FieldIndexSegment(fieldPath: FieldPath(["cat"]), kind: .ascending),
          FieldIndexSegment(fieldPath: FieldPath(["price"]), kind: .descending),
        ]
      ),
      FieldIndex(
        collectionGroup: "products",
        segments: [
          FieldIndexSegment(fieldPath: FieldPath(["price"]), kind: .ascending),
        ]
      ),
      FieldIndex(
        collectionGroup: "products",
        segments: [
          FieldIndexSegment(fieldPath: FieldPath(["tags"]), kind: .contains),
          FieldIndexSegment(fieldPath: FieldPath(["price"]), kind: .ascending),
        ]
      ),
    ])
    _ = try store.backfillIndexes()

    // 1. IN filter
    let inQuery = Query(
      path: ResourcePath(["products"]),
      filters: [.field(FieldPath(["cat"]), .in, .array([.string("books"), .string("games")]))],
      orderBy: [OrderBy(field: FieldPath(["price"]), direction: .ascending)]
    )
    XCTAssertEqual(try store.testingIndexType(for: inQuery.toTarget()), .full)
    let inKeys = try XCTUnwrap(store.testingDocumentsMatchingIndex(for: inQuery.toTarget()))
    XCTAssertEqual(
      Set(inKeys),
      Set(["products/p1", "products/p2", "products/p3", "products/p5"]
        .map { DocumentKey(canonical: $0) })
    )
    XCTAssertEqual(
      try store.executeQuery(inQuery).map(\.key),
      ["products/p1", "products/p2", "products/p3", "products/p5"]
        .map { DocumentKey(canonical: $0) }
    )

    // 2. NOT_EQUAL and NOT_IN
    let neqQuery = Query(
      path: ResourcePath(["products"]),
      filters: [.field(FieldPath(["price"]), .notEqual, .integer(20))],
      orderBy: [OrderBy(field: FieldPath(["price"]), direction: .ascending)]
    )
    XCTAssertEqual(try store.testingIndexType(for: neqQuery.toTarget()), .full)
    XCTAssertEqual(
      try store.executeQuery(neqQuery).map(\.key),
      ["products/p1", "products/p3", "products/p4", "products/p5"]
        .map { DocumentKey(canonical: $0) }
    )

    let notInQuery = Query(
      path: ResourcePath(["products"]),
      filters: [.field(FieldPath(["price"]), .notIn, .array([.integer(20), .integer(40)]))],
      orderBy: [OrderBy(field: FieldPath(["price"]), direction: .ascending)]
    )
    XCTAssertEqual(try store.testingIndexType(for: notInQuery.toTarget()), .full)
    XCTAssertEqual(
      try store.executeQuery(notInQuery).map(\.key),
      ["products/p1", "products/p3", "products/p5"].map { DocumentKey(canonical: $0) }
    )

    // 3. ARRAY_CONTAINS_ANY
    let acaQuery = Query(
      path: ResourcePath(["products"]),
      filters: [.field(
        FieldPath(["tags"]),
        .arrayContainsAny,
        .array([.string("a"), .string("y")])
      )],
      orderBy: [OrderBy(field: FieldPath(["price"]), direction: .ascending)]
    )
    XCTAssertEqual(try store.testingIndexType(for: acaQuery.toTarget()), .full)
    XCTAssertEqual(
      try store.executeQuery(acaQuery).map(\.key),
      ["products/p1", "products/p3", "products/p5"].map { DocumentKey(canonical: $0) }
    )

    // 4. OR / DNF sub-target UNION
    let orQuery = Query(
      path: ResourcePath(["products"]),
      filters: [
        .or([
          .field(FieldPath(["cat"]), .equal, .string("games")),
          .field(FieldPath(["price"]), .equal, .integer(50)),
        ]),
      ],
      orderBy: [OrderBy(field: FieldPath(["price"]), direction: .ascending)]
    )
    XCTAssertNotEqual(try store.testingIndexType(for: orQuery.toTarget()), .none)
    XCTAssertEqual(
      try store.executeQuery(orQuery).map(\.key),
      ["products/p3", "products/p5"].map { DocumentKey(canonical: $0) }
    )

    // 5. startAt / endAt cursor bounds
    let cursorQuery = Query(
      path: ResourcePath(["products"]),
      orderBy: [OrderBy(field: FieldPath(["price"]), direction: .ascending)],
      startAt: Bound(position: [.integer(20)], inclusive: false),
      endAt: Bound(position: [.integer(40)], inclusive: true)
    )
    let cursorIndexed = try XCTUnwrap(
      store.testingDocumentsMatchingIndex(for: cursorQuery.toTarget())
    )
    XCTAssertEqual(
      cursorIndexed,
      ["products/p3", "products/p4"].map { DocumentKey(canonical: $0) }
    )
    XCTAssertEqual(
      try store.executeQuery(cursorQuery).map(\.key),
      ["products/p3", "products/p4"].map { DocumentKey(canonical: $0) }
    )

    // 6. LIMIT_TO_LAST SQL pushdown (flips order to DESC on target and uses (cat ASC, price DESC))
    let limitToLastQuery = Query(
      path: ResourcePath(["products"]),
      filters: [.field(FieldPath(["cat"]), .equal, .string("books"))],
      orderBy: [OrderBy(field: FieldPath(["price"]), direction: .ascending)],
      limit: 2,
      limitType: .last
    )
    XCTAssertEqual(try store.testingIndexType(for: limitToLastQuery.toTarget()), .full)
    let limitToLastResults = try store.executeQuery(limitToLastQuery)
    XCTAssertEqual(
      limitToLastResults.map(\.key),
      ["products/p2", "products/p5"].map { DocumentKey(canonical: $0) }
    )
  }

  func testGlobalsCachePersistsSessionTokenAndBackfillerDoesNotFastForwardReadTime() throws {
    let url = makeTempDBURL("globals-and-backfill")
    defer { cleanupDB(at: url) }
    do {
      let sqlite = try SQLitePersistence(fileURL: url)
      defer { sqlite.close() }
      let store = LocalStore(
        persistence: sqlite,
        initialUser: User(uid: "u1"),
        databaseID: databaseID
      )

      XCTAssertEqual(try store.getSessionToken(), Data())
      try store.setSessionToken(Data([0xAA, 0xBB, 0xCC]))
      XCTAssertEqual(try store.getSessionToken(), Data([0xAA, 0xBB, 0xCC]))

      // Advance lastRemoteSnapshotVersion via an unrelated collection.
      try store.applyRemoteDocuments(
        [makeDoc("unrelated/u1", fields: ["v": .integer(1)], versionSeconds: 500)],
        snapshotVersion: Timestamp(seconds: 500, nanoseconds: 0)
      )
      try store.addCompositeIndex(
        FieldIndex(
          collectionGroup: "orders",
          segments: [FieldIndexSegment(fieldPath: FieldPath(["amount"]), kind: .ascending)]
        )
      )
      _ = try store.backfillIndexes()

      let query = Query(
        path: ResourcePath(["orders"]),
        orderBy: [OrderBy(field: FieldPath(["amount"]), direction: .ascending)]
      )
      let offset = try XCTUnwrap(store.testingIndexOffset(for: query.toTarget()))
      XCTAssertEqual(
        offset.readTime,
        .zero,
        "IndexBackfiller must not fast-forward index_state.read_time to an unrelated collection's lastRemoteSnapshotVersion"
      )
    }

    // Reopen and verify session_token persisted across restarts.
    do {
      let reopened = try SQLitePersistence(fileURL: url)
      defer { reopened.close() }
      let store2 = LocalStore(
        persistence: reopened,
        initialUser: User(uid: "u1"),
        databaseID: databaseID
      )
      XCTAssertEqual(try store2.getSessionToken(), Data([0xAA, 0xBB, 0xCC]))
    }
  }

  func testSQLiteLruPaginatedOrphanRemovalDeletesMoreThan100Orphans() throws {
    let url = makeTempDBURL("lru-paginated-orphans")
    defer { cleanupDB(at: url) }
    let sqlite = try SQLitePersistence(fileURL: url)
    defer { sqlite.close() }
    let store = LocalStore(
      persistence: sqlite,
      initialUser: User(uid: "u1"),
      databaseID: databaseID
    )

    let docs = (1 ... 150).map { i in
      makeDoc("bulk/d\(i)", fields: ["n": .integer(Int64(i))], versionSeconds: Int64(i))
    }
    try store.applyRemoteDocuments(docs, snapshotVersion: Timestamp(seconds: 200, nanoseconds: 0))

    let params = LruParams(
      minBytesThreshold: 0,
      percentileToCollect: 100,
      maximumSequenceNumbersToCollect: 200
    )
    let removed = try store.testingTriggerLruGC(params: params)
    XCTAssertEqual(removed, 150)
    XCTAssertTrue(try store.testingAllRemoteDocumentKeys().isEmpty)
  }
}
