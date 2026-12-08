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
//   C++:     Firestore/core/src/local/leveldb_index_manager.{h,cc}
//   Android: firebase-firestore/.../local/SQLiteIndexManager.java
//   Web:     packages/firestore/src/local/indexeddb_index_manager.ts

import Foundation
import SQLite3

extension SQLiteIndexManager {
  /// Returns the coverage classification of configured composite indexes for `target`, handling
  /// DNF `OR` sub-targets and returning `.partial` for limited `OR` queries (mirrors Android
  /// `SQLiteIndexManager.getIndexType`).
  func indexType(for target: Target) throws -> IndexType {
    let subTargets = target.subTargets()
    var result: IndexType = .full
    for subTarget in subTargets {
      guard let match = try bestIndex(forConjunctiveTarget: subTarget) else {
        return .none
      }
      if match.type == .partial {
        result = .partial
      }
    }
    if target.limit != nil && subTargets.count > 1 && result == .full {
      return .partial
    }
    return result
  }

  /// Returns the minimum `IndexOffset` across the indexes serving all DNF sub-targets of `target`
  /// (mirrors Android `SQLiteIndexManager.getMinOffset(Target)`).
  func indexOffset(for target: Target) throws -> IndexOffset? {
    let subTargets = target.subTargets()
    var minOffset: IndexOffset?
    var maxBatchID: Int32 = -1
    var sawAny = false
    for subTarget in subTargets {
      guard let match = try bestIndex(forConjunctiveTarget: subTarget) else {
        return nil
      }
      if !sawAny {
        minOffset = match.offset
        maxBatchID = match.offset.largestBatchID
        sawAny = true
      } else if let current = minOffset {
        if match.offset.readTime < current.readTime
          || (match.offset.readTime == current.readTime
            && match.offset.documentKey < current.documentKey) {
          minOffset = match.offset
        }
        maxBatchID = max(maxBatchID, match.offset.largestBatchID)
      }
    }
    guard let resolved = minOffset else { return nil }
    return IndexOffset(
      readTime: resolved.readTime,
      documentKey: resolved.documentKey,
      largestBatchID: maxBatchID
    )
  }

  /// Executes `target` over `index_entries`, supporting DNF `OR` sub-target `UNION`, `IN`,
  /// `NOT_IN`, `NOT_EQUAL`, `ARRAY_CONTAINS_ANY`, `startAt`/`endAt` cursor bounds, and SQL
  /// `LIMIT` pushdown (mirrors Android `SQLiteIndexManager.getDocumentsMatchingTarget`).
  func documentsMatchingIndex(for target: Target) throws -> [DocumentKey]? {
    guard sqlite.rawDB != nil else { return nil }
    let subTargets = target.subTargets()
    var matchedSubTargets: [(target: Target, match: MatchedIndex)] = []
    matchedSubTargets.reserveCapacity(subTargets.count)

    for subTarget in subTargets {
      guard let match = try bestIndex(forConjunctiveTarget: subTarget) else {
        return nil
      }
      matchedSubTargets.append((subTarget, match))
    }

    // Fast path for the common single-conjunctive-target query without OR/IN/NOT_IN expansion,
    // preserving numeric-ID boundary tie resolution for SQL LIMIT pushdown.
    if matchedSubTargets.count == 1 {
      let (singleTarget, singleMatch) = matchedSubTargets[0]
      if singleTarget.notInValues(for: singleMatch.index) == nil {
        let arrayVals = singleTarget.arrayValues(for: singleMatch.index)
        let arrayCount = arrayVals?.count ?? 1
        if arrayCount == 0 { return [] }
        if !hasUnsatisfiableFilters(singleTarget) {
          let lower = singleTarget.lowerBound(for: singleMatch.index)
          let upper = singleTarget.upperBound(for: singleMatch.index)
          let encodedLowers = encodeBound(singleMatch.index, target: singleTarget, bound: lower)
          let encodedUppers = encodeBound(singleMatch.index, target: singleTarget, bound: upper)
          if encodedLowers.isEmpty || encodedUppers.isEmpty { return [] }
          if arrayCount == 1, encodedLowers.count == 1, encodedUppers.count == 1 {
            return try executeSingleRangeQuery(
              target: singleTarget,
              match: singleMatch,
              arrayValue: arrayVals.map { IndexByteEncoder.encode($0[0], descending: false) }
                ?? Data(),
              lowerBound: encodedLowers[0],
              lowerInclusive: lower.inclusive,
              upperBound: encodedUppers[0],
              upperInclusive: upper.inclusive
            )
          }
        } else {
          return []
        }
      }
    }

    // General path: UNION across DNF sub-targets, IN / ARRAY_CONTAINS_ANY expansions, and
    // NOT_IN / NOT_EQUAL exclusions.
    enum SQLBindValue {
      case int32(Int32)
      case utf8(String)
      case blob(Data)
    }

    var subQueries: [String] = []
    var bindings: [SQLBindValue] = []

    for (subTarget, match) in matchedSubTargets {
      if hasUnsatisfiableFilters(subTarget) {
        continue
      }
      let index = match.index
      let arrayValues = subTarget.arrayValues(for: index)
      if let arrayValues, arrayValues.isEmpty {
        continue
      }
      let lower = subTarget.lowerBound(for: index)
      let upper = subTarget.upperBound(for: index)
      let encodedLowers = encodeBound(index, target: subTarget, bound: lower)
      let encodedUppers = encodeBound(index, target: subTarget, bound: upper)
      if encodedLowers.isEmpty || encodedUppers.isEmpty {
        continue
      }
      let lowerOp = lower.inclusive ? ">=" : ">"
      let upperOp = upper.inclusive ? "<=" : "<"

      let arrayEncoded: [Data]
      if let arrayValues {
        arrayEncoded = arrayValues.map { IndexByteEncoder.encode($0, descending: false) }
      } else {
        arrayEncoded = [Data()]
      }

      let boundCount = max(encodedLowers.count, encodedUppers.count)
      var branchSelects: [String] = []
      var branchBindings: [SQLBindValue] = []
      for arrBytes in arrayEncoded {
        for i in 0 ..< boundCount {
          let lb = encodedLowers[i % encodedLowers.count]
          let ub = encodedUppers[i % encodedUppers.count]
          if ub.lexicographicallyPrecedes(lb)
            || (lb == ub && (!lower.inclusive || !upper.inclusive)) {
            continue
          }
          branchSelects.append(
            "SELECT document_key, directional_value FROM index_entries "
              + "WHERE index_id = ? AND uid = ? AND array_value = ? "
              + "AND directional_value \(lowerOp) ? AND directional_value \(upperOp) ?"
          )
          branchBindings.append(.int32(index.indexID))
          branchBindings.append(.utf8(uid))
          branchBindings.append(.blob(arrBytes))
          branchBindings.append(.blob(lb))
          branchBindings.append(.blob(ub))
        }
      }
      guard !branchSelects.isEmpty else { continue }

      var branchSQL = branchSelects.joined(separator: " UNION ")
      if let notInPairs = subTarget.notInValues(for: index) {
        let dirSegments = index.segments.filter { $0.kind != .contains }
        let encodedNotIn = encodeNotInPrefixes(
          dirSegments: dirSegments,
          pairs: notInPairs
        )
        if !encodedNotIn.isEmpty {
          if notInPairs.count == dirSegments.count {
            let placeholders = Array(repeating: "?", count: encodedNotIn.count)
              .joined(separator: ", ")
            branchSQL =
              "SELECT document_key, directional_value FROM (\(branchSQL)) "
                + "WHERE directional_value NOT IN (\(placeholders))"
            for bytes in encodedNotIn {
              branchBindings.append(.blob(bytes))
            }
          } else {
            var clauses: [String] = []
            for bytes in encodedNotIn {
              if let succ = bytePrefixSuccessor(bytes) {
                clauses.append("NOT (directional_value >= ? AND directional_value < ?)")
                branchBindings.append(.blob(bytes))
                branchBindings.append(.blob(succ))
              } else {
                clauses.append("directional_value < ?")
                branchBindings.append(.blob(bytes))
              }
            }
            branchSQL =
              "SELECT document_key, directional_value FROM (\(branchSQL)) "
                + "WHERE \(clauses.joined(separator: " AND "))"
          }
        }
      }

      // Guard SQLite's 999 bind parameter limit cleanly by falling back to full scan if exceeded.
      if bindings.count + branchBindings.count >= 990 {
        return nil
      }
      subQueries.append(branchSQL)
      bindings.append(contentsOf: branchBindings)
    }

    guard !subQueries.isEmpty else { return [] }

    let keyDir = (target.keyOrder == .descending) ? "DESC" : "ASC"
    let unionSQL =
      subQueries.joined(separator: " UNION ")
        + " ORDER BY directional_value ASC, document_key \(keyDir)"
    var fullSQL = "SELECT DISTINCT document_key FROM (\(unionSQL))"
    let applyLimit = (subTargets.count == 1)
      && matchedSubTargets[0].match.type == .full
      && !hasCursorOnKeyField(target)
      && (target.limit ?? 0) > 0
    if applyLimit, let limit = target.limit {
      fullSQL += " LIMIT ?"
      bindings.append(.int32(Int32(clamping: limit)))
    }
    fullSQL += ";"

    return try sqlite.withPreparedStatement(fullSQL, cache: false) { stmt in
      for (idx, val) in bindings.enumerated() {
        let paramIndex = Int32(idx + 1)
        switch val {
        case let .int32(v):
          try SQLitePersistence.bindInt(stmt, index: paramIndex, v)
        case let .utf8(s):
          try SQLitePersistence.bindUTF8(stmt, index: paramIndex, s)
        case let .blob(d):
          try SQLitePersistence.bindBlob(stmt, index: paramIndex, d)
        }
      }
      var keys: [DocumentKey] = []
      try sqlite.stepRows(stmt) {
        guard let rawPtr = sqlite3_column_text(stmt, 0) else { return }
        let pathLen = Int(sqlite3_column_bytes(stmt, 0))
        // SAFETY: SQLite keeps `rawPtr` valid for `pathLen` bytes until the next `sqlite3_step`.
        let resPath = try EncodedPath.decodeUTF8(
          UnsafeBufferPointer(start: rawPtr, count: pathLen)
        )
        keys.append(DocumentKey(path: resPath))
      }
      return keys
    }
  }

  private func executeSingleRangeQuery(target: Target,
                                       match: MatchedIndex,
                                       arrayValue: Data,
                                       lowerBound: Data,
                                       lowerInclusive: Bool,
                                       upperBound: Data,
                                       upperInclusive: Bool) throws -> [DocumentKey] {
    if upperBound.lexicographicallyPrecedes(lowerBound)
      || (lowerBound == upperBound && (!lowerInclusive || !upperInclusive)) {
      return []
    }
    let canApplySQLLimit = match.type == .full && !hasCursorOnKeyField(target)
    let limit = canApplySQLLimit
      ? target.limit.flatMap { $0 > 0 ? Int32(clamping: $0) : nil }
      : nil
    let keyDescending = (target.keyOrder == .descending)
    let lowerOp = lowerInclusive ? ">=" : ">"
    let upperOp = upperInclusive ? "<=" : "<"
    let keyDir = keyDescending ? "DESC" : "ASC"
    let limitClause = limit != nil ? " LIMIT ?6" : ""
    let sql = """
    SELECT document_key, directional_value FROM index_entries
    WHERE index_id = ?1 AND uid = ?2 AND array_value = ?3
      AND directional_value \(lowerOp) ?4 AND directional_value \(upperOp) ?5
    ORDER BY directional_value ASC, document_key \(keyDir)\(limitClause);
    """

    let rows: [(key: DocumentKey, dirValue: Data)] = try sqlite.withPreparedStatement(sql) { stmt in
      try SQLitePersistence.bindInt(stmt, index: 1, match.index.indexID)
      try SQLitePersistence.bindUTF8(stmt, index: 2, uid)
      try SQLitePersistence.bindBlob(stmt, index: 3, arrayValue)
      try SQLitePersistence.bindBlob(stmt, index: 4, lowerBound)
      try SQLitePersistence.bindBlob(stmt, index: 5, upperBound)
      if let limit {
        try SQLitePersistence.bindInt(stmt, index: 6, limit)
      }
      var collected: [(DocumentKey, Data)] = []
      try sqlite.stepRows(stmt) {
        guard let rawPtr = sqlite3_column_text(stmt, 0) else { return }
        let pathLen = Int(sqlite3_column_bytes(stmt, 0))
        // SAFETY: SQLite keeps `rawPtr` valid for `pathLen` bytes until the next `sqlite3_step`.
        let resPath = try EncodedPath.decodeUTF8(
          UnsafeBufferPointer(start: rawPtr, count: pathLen)
        )
        let dirVal = try SQLitePersistence.columnBlob(stmt, index: 1) ?? Data()
        collected.append((DocumentKey(path: resPath), dirVal))
      }
      return collected
    }

    guard let limit, rows.count == Int(limit), let lastDirValue = rows.last?.dirValue else {
      return rows.map(\.key)
    }

    // Resolve numeric `__id<int64>__` tie-groups at the LIMIT boundary using
    // `ResourcePath.compare`.
    let tieStart = rows.firstIndex(where: { $0.dirValue == lastDirValue }) ?? rows.count
    let returnedTieHasNumeric = rows[tieStart...].contains { Self.hasNumericSegment($0.key) }
    let needsBoundaryResolve: Bool
    if returnedTieHasNumeric {
      needsBoundaryResolve = true
    } else {
      needsBoundaryResolve = try boundaryTieGroupHasNumericID(
        indexID: match.index.indexID,
        uid: uid,
        arrayValue: arrayValue,
        directionalValue: lastDirValue,
        target: target
      )
    }
    guard needsBoundaryResolve else {
      return rows.map(\.key)
    }

    var tieKeys = try fetchBoundaryTieKeys(
      indexID: match.index.indexID,
      uid: uid,
      arrayValue: arrayValue,
      directionalValue: lastDirValue
    )
    tieKeys.sort { a, b in
      let cmp = ResourcePath.compare(a.path, b.path)
      return keyDescending ? (cmp == .descending) : (cmp == .ascending)
    }
    let slotsForTie = Int(limit) - tieStart
    var resolvedKeys = rows[..<tieStart].map(\.key)
    resolvedKeys.append(contentsOf: tieKeys.prefix(slotsForTie))
    return resolvedKeys
  }

  /// Selects the best configured `FieldIndex` for a conjunctive `subTarget`. Indexes without an
  /// explicit `index_state` row for `uid` default to `IndexOffset.none` (`INITIAL_STATE`),
  /// matching Android `SQLiteIndexManager.java:155-158`.
  func bestIndex(forConjunctiveTarget target: Target) throws -> MatchedIndex? {
    let group = target.collectionGroup ?? target.path.lastSegment ?? ""
    let indexes = try fieldIndexes(for: group)
    guard !indexes.isEmpty else { return nil }
    var best: MatchedIndex?
    for idx in indexes {
      let type = TargetIndexMatcher.indexType(target: target, index: idx)
      guard type != .none else { continue }
      let offset = try readIndexStateWithSequence(indexID: idx.indexID, uid: uid)?.offset ?? .none
      if let current = best {
        let betterType = (type == .full && current.type == .partial)
        let sameTypeMoreSpecific =
          (type == current.type && idx.segments.count > current.index.segments.count)
        if betterType || sameTypeMoreSpecific {
          best = MatchedIndex(index: idx, type: type, offset: offset)
        }
      } else {
        best = MatchedIndex(index: idx, type: type, offset: offset)
      }
    }
    return best
  }

  private func hasUnsatisfiableFilters(_ target: Target) -> Bool {
    for (_, op, rhs) in target.conjunctiveFieldFilters() {
      switch op {
      case .lessThan, .lessThanOrEqual, .greaterThan, .greaterThanOrEqual:
        if case let .double(d) = rhs, d.isNaN { return true }
        if let decStr = rhs.decimal128String,
           let decNum = Decimal128Number.parse(decStr),
           decNum.isNaN {
          return true
        }
      case .notIn:
        guard case let .array(elems) = rhs else { return true }
        if elems.contains(where: { if case .null = $0 { return true }; return false }) {
          return true
        }
      case .in, .arrayContainsAny:
        guard case let .array(elems) = rhs, !elems.isEmpty else { return true }
      default:
        break
      }
    }
    return false
  }

  private func hasCursorOnKeyField(_ target: Target) -> Bool {
    if let startAt = target.startAt, startAt.position.count >= target.orderBy.count,
       target.orderBy.last?.field.isKeyFieldPath == true {
      return true
    }
    if let endAt = target.endAt, endAt.position.count >= target.orderBy.count,
       target.orderBy.last?.field.isKeyFieldPath == true {
      return true
    }
    return false
  }

  private func encodeBound(_ index: FieldIndex, target: Target, bound: IndexBound) -> [Data] {
    let dirSegments = index.segments.filter { $0.kind != .contains }
    guard bound.values.count == dirSegments.count else { return [] }
    var encoders = [IndexByteEncoder()]
    let flatFilters = target.conjunctiveFieldFilters()

    for (seg, boundVal) in zip(dirSegments, bound.values) {
      if case let .value(.array(elems)) = boundVal,
         flatFilters
         .contains(where: { $0.0 == seg.fieldPath && $0.1 == .in && $0.2 == .array(elems) }) {
        guard !elems.isEmpty else { return [] }
        let prefixes = encoders
        var expanded: [IndexByteEncoder] = []
        expanded.reserveCapacity(prefixes.count * elems.count)
        for elem in elems {
          for prefix in prefixes {
            let clone = IndexByteEncoder()
            clone.seed(prefix.encodedBytes())
            FirestoreIndexValueWriter.writeIndexValue(elem, encoder: clone.forKind(seg.kind))
            expanded.append(clone)
          }
        }
        encoders = expanded
      } else {
        for encoder in encoders {
          FirestoreIndexValueWriter.writeIndexBoundValue(
            boundVal,
            encoder: encoder.forKind(seg.kind)
          )
        }
      }
    }
    return encoders.map { $0.encodedData() }
  }

  private func encodeNotInPrefixes(dirSegments: [FieldIndexSegment],
                                   pairs: [(fieldPath: FieldPath, value: FirestoreValue)])
    -> [Data] {
    var encoders = [IndexByteEncoder()]
    for (idx, pair) in pairs.enumerated() {
      guard idx < dirSegments.count else { break }
      let seg = dirSegments[idx]
      if case let .array(elems) = pair.value {
        guard !elems.isEmpty else { return [] }
        let prefixes = encoders
        var expanded: [IndexByteEncoder] = []
        expanded.reserveCapacity(prefixes.count * elems.count)
        for elem in elems {
          for prefix in prefixes {
            let clone = IndexByteEncoder()
            clone.seed(prefix.encodedBytes())
            FirestoreIndexValueWriter.writeIndexValue(elem, encoder: clone.forKind(seg.kind))
            expanded.append(clone)
          }
        }
        encoders = expanded
      } else {
        for encoder in encoders {
          FirestoreIndexValueWriter.writeIndexValue(pair.value, encoder: encoder.forKind(seg.kind))
        }
      }
    }
    return encoders.map { $0.encodedData() }
  }

  private static func hasNumericSegment(_ key: DocumentKey) -> Bool {
    key.path.segments.contains { FirestoreCompare.parseNumericID($0) != nil }
  }

  private func boundaryTieGroupHasNumericID(indexID: Int32,
                                            uid: String,
                                            arrayValue: Data,
                                            directionalValue: Data,
                                            target: Target) throws -> Bool {
    if target.collectionGroup == nil {
      let colEnc = EncodedPath.encode(target.path)
      let low = colEnc + "__id"
      let high = colEnc + "__ie"
      let sql = """
      SELECT 1 FROM index_entries
      WHERE index_id = ?1 AND uid = ?2 AND array_value = ?3 AND directional_value = ?4
        AND document_key >= ?5 AND document_key < ?6
      LIMIT 1;
      """
      return try sqlite.withPreparedStatement(sql) { stmt in
        try SQLitePersistence.bindInt(stmt, index: 1, indexID)
        try SQLitePersistence.bindUTF8(stmt, index: 2, uid)
        try SQLitePersistence.bindBlob(stmt, index: 3, arrayValue)
        try SQLitePersistence.bindBlob(stmt, index: 4, directionalValue)
        try SQLitePersistence.bindUTF8(stmt, index: 5, low)
        try SQLitePersistence.bindUTF8(stmt, index: 6, high)
        return try sqlite.stepRow(stmt)
      }
    }
    let sql = """
    SELECT 1 FROM index_entries
    WHERE index_id = ?1 AND uid = ?2 AND array_value = ?3 AND directional_value = ?4
      AND instr(document_key, '__id') > 0
    LIMIT 1;
    """
    return try sqlite.withPreparedStatement(sql) { stmt in
      try SQLitePersistence.bindInt(stmt, index: 1, indexID)
      try SQLitePersistence.bindUTF8(stmt, index: 2, uid)
      try SQLitePersistence.bindBlob(stmt, index: 3, arrayValue)
      try SQLitePersistence.bindBlob(stmt, index: 4, directionalValue)
      return try sqlite.stepRow(stmt)
    }
  }

  private func fetchBoundaryTieKeys(indexID: Int32,
                                    uid: String,
                                    arrayValue: Data,
                                    directionalValue: Data) throws -> [DocumentKey] {
    let sql = """
    SELECT document_key FROM index_entries
    WHERE index_id = ?1 AND uid = ?2 AND array_value = ?3 AND directional_value = ?4;
    """
    return try sqlite.withPreparedStatement(sql) { stmt in
      try SQLitePersistence.bindInt(stmt, index: 1, indexID)
      try SQLitePersistence.bindUTF8(stmt, index: 2, uid)
      try SQLitePersistence.bindBlob(stmt, index: 3, arrayValue)
      try SQLitePersistence.bindBlob(stmt, index: 4, directionalValue)
      var keys: [DocumentKey] = []
      try sqlite.stepRows(stmt) {
        guard let rawPtr = sqlite3_column_text(stmt, 0) else { return }
        let pathLen = Int(sqlite3_column_bytes(stmt, 0))
        // SAFETY: SQLite keeps `rawPtr` valid for `pathLen` bytes until the next `sqlite3_step`.
        let resPath = try EncodedPath.decodeUTF8(
          UnsafeBufferPointer(start: rawPtr, count: pathLen)
        )
        keys.append(DocumentKey(path: resPath))
      }
      return keys
    }
  }

  private func bytePrefixSuccessor(_ prefix: Data) -> Data? {
    guard !prefix.isEmpty else { return nil }
    var up = Array(prefix)
    for i in stride(from: up.count - 1, through: 0, by: -1) {
      if up[i] < 0xFF {
        up[i] &+= 1
        return Data(up)
      } else {
        up[i] = 0
      }
    }
    return nil
  }
}
