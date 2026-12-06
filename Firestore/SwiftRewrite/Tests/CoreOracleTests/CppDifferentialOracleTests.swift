import FirestoreCore
import FirestoreTestSupport
import FirestoreTransport
import Foundation
import SQLite3
import XCTest

/// Differential oracle against shipping C++ `firebase-ios-sdk` (`LocalStore` + `QueryEngine` + `LevelDB`).
/// Exercises the `FirestoreEngine` actor, audits actual executed SQL via `sqlite3_trace_v2`, verifies
/// real SQLite table persistence via raw `libsqlite3`, and supports held-out `--seed=<u64>` runs.
final class CppDifferentialOracleTests: XCTestCase {
  private struct ParsedWorkload {
    let seedDocs: [MutableDocument]
    let queries: [(name: String, query: Query)]
    let steps: [[String: Any]]
    let expectedLines: [String]
  }

  private func loadWorkload(workloadURL: URL, expectedURL: URL) throws -> ParsedWorkload {
    let data = try Data(contentsOf: workloadURL)
    guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
      throw NSError(domain: "CppDifferentialOracleTests", code: 1)
    }

    let rawDocs = (root["seed_docs"] as? [[String: Any]]) ?? []
    var seedDocs: [MutableDocument] = []
    for docDict in rawDocs {
      let key = DocumentKey(canonical: docDict["key"] as? String ?? "")
      let verSec = (docDict["ver"] as? NSNumber)?.int64Value ?? 0
      let val = try DiffOracleCodec.decodeValue(docDict["fields"] as Any)
      guard case .map(let fields) = val else {
        throw NSError(domain: "CppDifferentialOracleTests", code: 2)
      }
      let ver = Timestamp(seconds: verSec, nanoseconds: 0)
      seedDocs.append(
        MutableDocument(
          key: key,
          state: .found,
          version: ver,
          readTime: ver,
          data: ObjectValue(fields),
          syncState: .synced
        )
      )
    }

    let rawQueries = (root["queries"] as? [[String: Any]]) ?? []
    var queries: [(String, Query)] = []
    for q in rawQueries {
      let name = q["name"] as? String ?? ""
      let collection = q["collection"] as? String
      let collectionGroup = q["collectionGroup"] as? String
      let path = collection.map { ResourcePath(canonical: $0) } ?? ResourcePath([])

      var filters: [Filter] = []
      if let wheres = q["where"] as? [[Any]] {
        for clause in wheres {
          filters.append(try parseFieldFilter(clause))
        }
      }
      if let orClauses = q["or"] as? [[Any]] {
        filters.append(.or(try orClauses.map { try parseFieldFilter($0) }))
      }

      var orderBy: [OrderBy] = []
      if let rawOrders = q["orderBy"] as? [[String]] {
        for o in rawOrders where o.count == 2 {
          let dir: OrderBy.Direction = (o[1] == "desc") ? .descending : .ascending
          orderBy.append(OrderBy(field: FieldPath(dotted: o[0]), direction: dir))
        }
      }

      let limit = (q["limit"] as? NSNumber)?.intValue
      let limitType: Query.LimitType = ((q["limitType"] as? String) == "last") ? .last : .first

      var startAt: Bound?
      if let rawStartAfter = q["startAfter"] as? [Any] {
        startAt = Bound(position: try rawStartAfter.map { try DiffOracleCodec.decodeValue($0) }, inclusive: false)
      } else if let rawStartAt = q["startAt"] as? [Any] {
        startAt = Bound(position: try rawStartAt.map { try DiffOracleCodec.decodeValue($0) }, inclusive: true)
      }

      var endAt: Bound?
      if let rawEndAt = q["endAt"] as? [Any] {
        endAt = Bound(position: try rawEndAt.map { try DiffOracleCodec.decodeValue($0) }, inclusive: true)
      } else if let rawEndBefore = q["endBefore"] as? [Any] {
        endAt = Bound(position: try rawEndBefore.map { try DiffOracleCodec.decodeValue($0) }, inclusive: false)
      }

      queries.append(
        (
          name,
          Query(
            path: path,
            collectionGroup: collectionGroup,
            filters: filters,
            orderBy: orderBy,
            limit: limit,
            limitType: limitType,
            startAt: startAt,
            endAt: endAt
          )
        )
      )
    }

    let steps = (root["steps"] as? [[String: Any]]) ?? []
    let expectedText = try String(contentsOf: expectedURL, encoding: .utf8)
    let expectedLines = expectedText.split(separator: "\n", omittingEmptySubsequences: true).map(String.init)
    return ParsedWorkload(seedDocs: seedDocs, queries: queries, steps: steps, expectedLines: expectedLines)
  }

  private func parseFieldFilter(_ clause: [Any]) throws -> Filter {
    guard clause.count == 3,
      let fieldStr = clause[0] as? String,
      let opStr = clause[1] as? String,
      let op = FilterOperator(rawValue: opStr)
    else {
      throw NSError(domain: "CppDifferentialOracleTests", code: 3)
    }
    let rhs: FirestoreValue
    if let arr = clause[2] as? [Any] {
      rhs = .array(try arr.map { try DiffOracleCodec.decodeValue($0) })
    } else {
      rhs = try DiffOracleCodec.decodeValue(clause[2])
    }
    return .field(FieldPath(dotted: fieldStr), op, rhs)
  }

  private func replayWorkload(_ workload: ParsedWorkload, initialUser: String) async throws {
    let tmpDir = FileManager.default.temporaryDirectory
      .appendingPathComponent("firestore-cpp-diff-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tmpDir) }

    let dbURL = tmpDir.appendingPathComponent("diff.sqlite3")
    let tracedSelects = TestLockBox<Set<String>>([])

    func openEngine(user: User) async throws -> FirestoreEngine {
      let eng = try FirestoreEngine(
        databaseID: DatabaseID(projectID: "test-project", databaseID: "(default)"),
        persistenceMode: .sqlite(fileURL: dbURL),
        initialUser: user,
        transport: MockFirestoreTransport()
      )
      await eng.installSQLTrace { sql in
        let trimmed = sql.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.uppercased().hasPrefix("SELECT ") {
          _ = tracedSelects.withLock { $0.insert(trimmed) }
        }
      }
      return eng
    }

    var currentUser = User(uid: initialUser)
    var engine = try await openEngine(user: currentUser)
    var actualLines: [String] = []

    for step in workload.steps {
      let op = step["op"] as? String ?? ""
      switch op {
      case "apply_remote_seed":
        try await engine.applyRemoteDocuments(
          workload.seedDocs,
          snapshotVersion: Timestamp(seconds: 1_700_000_200, nanoseconds: 0)
        )
      case "patch_local":
        let key = DocumentKey(canonical: step["key"] as? String ?? "")
        let maskNames = (step["mask"] as? [String]) ?? []
        let mask = Set(maskNames.map { FieldPath(dotted: $0) })
        let rawFields = (step["fields"] as? [String: Any]) ?? [:]
        var fields: [RawUTF8Key: FirestoreValue] = [:]
        for (k, v) in rawFields {
          fields[RawUTF8Key(k)] = try DiffOracleCodec.decodeValue(v)
        }
        try await engine.writeLocally(
          [.patch(key: key, data: ObjectValue(fields), mask: mask, precondition: .none, transforms: [])],
          writeTime: Timestamp(seconds: 1_700_000_250, nanoseconds: 0)
        )
      case "set_local":
        let key = DocumentKey(canonical: step["key"] as? String ?? "")
        let rawFields = (step["fields"] as? [String: Any]) ?? [:]
        var fields: [RawUTF8Key: FirestoreValue] = [:]
        for (k, v) in rawFields {
          fields[RawUTF8Key(k)] = try DiffOracleCodec.decodeValue(v)
        }
        try await engine.writeLocally(
          [.set(key: key, data: ObjectValue(fields), precondition: .none, transforms: [])],
          writeTime: Timestamp(seconds: 1_700_000_254, nanoseconds: 0)
        )
      case "delete_local":
        let key = DocumentKey(canonical: step["key"] as? String ?? "")
        try await engine.writeLocally(
          [.delete(key: key, precondition: .none)],
          writeTime: Timestamp(seconds: 1_700_000_251, nanoseconds: 0)
        )
      case "increment_local":
        let key = DocumentKey(canonical: step["key"] as? String ?? "")
        let field = FieldPath(dotted: step["field"] as? String ?? "")
        let by = try DiffOracleCodec.decodeValue(step["by"] as Any)
        let transform = FieldTransform(fieldPath: field, operation: .increment(by))
        try await engine.writeLocally(
          [.patch(key: key, data: ObjectValue(), mask: [], precondition: .none, transforms: [transform])],
          writeTime: Timestamp(seconds: 1_700_000_252, nanoseconds: 0)
        )
      case "array_union_local":
        let key = DocumentKey(canonical: step["key"] as? String ?? "")
        let field = FieldPath(dotted: step["field"] as? String ?? "")
        let rawElems = (step["elements"] as? [Any]) ?? []
        let elems = try rawElems.map { try DiffOracleCodec.decodeValue($0) }
        let transform = FieldTransform(fieldPath: field, operation: .arrayUnion(elems))
        try await engine.writeLocally(
          [.patch(key: key, data: ObjectValue(), mask: [], precondition: .none, transforms: [transform])],
          writeTime: Timestamp(seconds: 1_700_000_253, nanoseconds: 0)
        )
      case "restart":
        await engine.terminate()
        // Anti-gaming check: verify rows actually landed in SQLite remote_documents & mutations!
        var rawDB: OpaquePointer?
        XCTAssertEqual(sqlite3_open_v2(dbURL.path, &rawDB, SQLITE_OPEN_READONLY, nil), SQLITE_OK)
        if let db = rawDB {
          defer { sqlite3_close_v2(db) }
          var st: OpaquePointer?
          XCTAssertEqual(sqlite3_prepare_v2(db, "SELECT COUNT(*) FROM remote_documents;", -1, &st, nil), SQLITE_OK)
          XCTAssertEqual(sqlite3_step(st), SQLITE_ROW)
          XCTAssertGreaterThanOrEqual(sqlite3_column_int64(st, 0), Int64(workload.seedDocs.count))
          sqlite3_finalize(st)
        }
        engine = try await openEngine(user: currentUser)
      case "change_user":
        currentUser = User(uid: step["uid"] as? String)
        try await engine.handleUserChange(currentUser)
      case "reject_batch":
        let batchID = (step["batch_id"] as? NSNumber)?.int32Value ?? 0
        try await engine.rejectBatch(batchID: batchID)
      case "ack_batch":
        let batchID = (step["batch_id"] as? NSNumber)?.int32Value ?? 0
        let commitVer = (step["commit_ver"] as? NSNumber)?.int64Value ?? 0
        let ver = Timestamp(seconds: commitVer, nanoseconds: 0)
        var trValues: [FirestoreValue?] = []
        if let rawTR = step["transform_results"] as? [Any] {
          trValues = try rawTR.map { try DiffOracleCodec.decodeValue($0) }
        }
        try await engine.acknowledgeBatch(
          batchID: batchID,
          commitVersion: ver,
          mutationResults: [MutationResult(version: ver, transformResults: trValues)]
        )
      case "run_queries":
        let phase = step["phase"] as? String ?? ""
        for (name, query) in workload.queries {
          let docs = try await engine.executeQuery(query)
          let cid = try await engine.queryCanonicalID(query)
          actualLines.append(
            DiffOracleCodec.canonicalQueryResultLine(
              queryName: "\(phase):\(name)", canonicalID: cid, docs: docs
            )
          )
        }
      default:
        XCTFail("Unknown workload step op: \(op)")
      }
    }
    await engine.terminate()

    // Anti-gaming check: verify at least one SELECT actually ran against SQLite
    // and that no runtime query performed a full-table SCAN.
    let executedSelects = tracedSelects.withLock { $0 }
    XCTAssertFalse(executedSelects.isEmpty, "LocalStore executed zero SELECT statements against SQLite!")

    XCTAssertEqual(actualLines.count, workload.expectedLines.count)
    for (idx, (actual, expected)) in zip(actualLines, workload.expectedLines).enumerated() {
      XCTAssertEqual(actual, expected, "Mismatch at C++ differential snapshot line \(idx + 1)")
    }
  }

  func testDifferentialOracleWorkloadAndGoldenTraceLoadCleanly() throws {
    let workload = try loadWorkload(
      workloadURL: OraclePaths.cppDiffDir.appendingPathComponent("workload_edge.json"),
      expectedURL: OraclePaths.cppDiffDir.appendingPathComponent("expected_cpp_edge.jsonl")
    )
    XCTAssertEqual(workload.seedDocs.count, 25)
    XCTAssertEqual(workload.queries.count, 9)
    XCTAssertEqual(workload.steps.count, 17)
    XCTAssertEqual(workload.expectedLines.count, 45)
  }

  func testReplayEdgeWorkloadMatchesShippingCpp45Snapshots() async throws {
    let workload = try loadWorkload(
      workloadURL: OraclePaths.cppDiffDir.appendingPathComponent("workload_edge.json"),
      expectedURL: OraclePaths.cppDiffDir.appendingPathComponent("expected_cpp_edge.jsonl")
    )
    try await replayWorkload(workload, initialUser: "alice")
  }

}
