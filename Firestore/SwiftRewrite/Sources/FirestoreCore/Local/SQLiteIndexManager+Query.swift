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
// Swift divergence: query execution, ordered directional byte-prefix bound computation, and
// numeric-ID tie-group resolution for `SQLiteIndexManager`.

import Foundation
import SQLite3

extension SQLiteIndexManager {
  func documentsMatchingIndex(for target: Target, user: User) throws -> [DocumentKey]? {
    guard sqlite.rawDB != nil else { return nil }
    let uid = user.uid ?? ""
    guard let match = try bestBackfilledIndex(for: target, uid: uid) else {
      return nil
    }
    let matchedIndex = match.index
    let arrayValue = computeArrayValueBound(target: target, index: matchedIndex)
    guard let bounds = computeIndexBounds(target: target, index: matchedIndex) else {
      return []
    }

    let canApplySQLLimit =
      match.type == .full && target.startAt == nil && target.endAt == nil
    let limit = canApplySQLLimit
      ? target.limit.flatMap { $0 > 0 ? Int32(clamping: $0) : nil }
      : nil
    let keyDescending = (target.orderBy.last?.direction == .descending)
    let sql = buildIndexSelectSQL(
      hasLower: bounds.lower != nil,
      hasUpper: bounds.upper != nil,
      keyDescending: keyDescending,
      hasLimit: limit != nil
    )
    let rows: [(key: DocumentKey, dirValue: Data)] = try sqlite.withPreparedStatement(sql) { stmt in
      try SQLitePersistence.bindInt(stmt, index: 1, matchedIndex.indexID)
      try SQLitePersistence.bindUTF8(stmt, index: 2, uid)
      try SQLitePersistence.bindBlob(stmt, index: 3, arrayValue)
      var nextBind: Int32 = 4
      if let lower = bounds.lower {
        try SQLitePersistence.bindBlob(stmt, index: nextBind, lower)
        nextBind += 1
      }
      if let upper = bounds.upper {
        try SQLitePersistence.bindBlob(stmt, index: nextBind, upper)
        nextBind += 1
      }
      if let limit {
        try SQLitePersistence.bindInt(stmt, index: nextBind, limit)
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

    // Because `ResourcePath.compare` orders numeric `__id<int64>__` segments numerically and before
    // string IDs whereas SQLite compares `document_key` as raw UTF-8 bytes, check whether the
    // boundary `directional_value` tie group contains any numeric ID and resolve that tie group
    // using `ResourcePath.compare` so `LIMIT` never drops a numeric-ID winner.
    let tieStart = rows.firstIndex(where: { $0.dirValue == lastDirValue }) ?? rows.count
    let returnedTieHasNumeric = rows[tieStart...].contains { Self.hasNumericSegment($0.key) }
    let needsBoundaryResolve: Bool
    if returnedTieHasNumeric {
      needsBoundaryResolve = true
    } else {
      needsBoundaryResolve = try boundaryTieGroupHasNumericID(
        indexID: matchedIndex.indexID,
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
      indexID: matchedIndex.indexID,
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

  private func buildIndexSelectSQL(hasLower: Bool,
                                   hasUpper: Bool,
                                   keyDescending: Bool,
                                   hasLimit: Bool) -> String {
    var whereClause = "WHERE index_id = ?1 AND uid = ?2 AND array_value = ?3"
    var nextParam = 4
    if hasLower {
      whereClause += " AND directional_value >= ?\(nextParam)"
      nextParam += 1
    }
    if hasUpper {
      whereClause += " AND directional_value < ?\(nextParam)"
      nextParam += 1
    }
    let keyDir = keyDescending ? "DESC" : "ASC"
    let limitClause = hasLimit ? " LIMIT ?\(nextParam)" : ""
    return """
    SELECT document_key, directional_value FROM index_entries
    \(whereClause)
    ORDER BY directional_value ASC, document_key \(keyDir)\(limitClause);
    """
  }

  func bestBackfilledIndex(for target: Target,
                           uid: String) throws -> BackfilledIndexMatch? {
    guard !containsOrFilter(target.filters) else { return nil }
    let group = target.collectionGroup ?? target.path.lastSegment ?? ""
    let indexes = try fieldIndexes(for: group)
    var best: BackfilledIndexMatch?
    for idx in indexes {
      let type = TargetIndexMatcher.indexType(target: target, index: idx)
      guard type != .none else { continue }
      guard let state = try readIndexStateWithSequence(indexID: idx.indexID, uid: uid) else {
        continue
      }
      if let current = best {
        let betterType = (type == .full && current.type == .partial)
        let sameTypeMoreSpecific =
          (type == current.type && idx.segments.count > current.index.segments.count)
        if betterType || sameTypeMoreSpecific {
          best = BackfilledIndexMatch(index: idx, type: type, offset: state.offset)
        }
      } else {
        best = BackfilledIndexMatch(index: idx, type: type, offset: state.offset)
      }
    }
    return best
  }

  private func containsOrFilter(_ filters: [Filter]) -> Bool {
    for f in filters {
      switch f {
      case .or:
        return true
      case let .and(sub):
        if containsOrFilter(sub) { return true }
      case .field:
        continue
      }
    }
    return false
  }

  private func collectConjunctiveFieldFilters(_ filters: [Filter]) -> [(
    FieldPath,
    FilterOperator,
    FirestoreValue
  )]? {
    var out: [(FieldPath, FilterOperator, FirestoreValue)] = []
    for f in filters {
      switch f {
      case let .field(fp, op, rhs):
        out.append((fp, op, rhs))
      case let .and(sub):
        guard let nested = collectConjunctiveFieldFilters(sub) else { return nil }
        out.append(contentsOf: nested)
      case .or:
        return nil
      }
    }
    return out
  }

  private func computeArrayValueBound(target: Target, index: FieldIndex) -> Data {
    guard let containsSeg = index.segments.first(where: { $0.kind == .contains }) else {
      return Data()
    }
    guard let flat = collectConjunctiveFieldFilters(target.filters) else {
      return Data()
    }
    if let ac = flat.first(where: { $0.0 == containsSeg.fieldPath && $0.1 == .arrayContains }) {
      return IndexByteEncoder.encode(ac.2, descending: false)
    }
    return Data()
  }

  /// Half-open `[lower, upper)` bounds over `index_entries.directional_value`, clamped to the
  /// Firestore type category of any inequality operand so one-sided bounds do not scan unrelated
  /// types. Returns `nil` when the query bounds are unsatisfiable (for example, `lower >= upper`
  /// or NaN inequality).
  private func computeIndexBounds(target: Target,
                                  index: FieldIndex) -> (lower: Data?, upper: Data?)? {
    guard let flat = collectConjunctiveFieldFilters(target.filters) else {
      return nil
    }
    let dirSegments = index.segments.filter { $0.kind != .contains }
    var prefix = Data()
    var segIdx = 0
    while segIdx < dirSegments.count {
      let seg = dirSegments[segIdx]
      if let eq = flat.first(where: { $0.0 == seg.fieldPath && $0.1 == .equal }) {
        prefix.append(IndexByteEncoder.encode(eq.2, descending: seg.kind == .descending))
        segIdx += 1
      } else {
        break
      }
    }

    var lower: Data? = prefix.isEmpty ? nil : prefix
    var upper: Data? = prefix.isEmpty ? nil : bytePrefixSuccessor(prefix)

    if segIdx < dirSegments.count {
      let seg = dirSegments[segIdx]
      let isDesc = (seg.kind == .descending)
      let ineqs = flat.filter {
        $0.0 == seg.fieldPath
          &&
          ($0.1 == .lessThan || $0.1 == .lessThanOrEqual || $0.1 == .greaterThan || $0
            .1 == .greaterThanOrEqual)
      }
      for (_, op, rhs) in ineqs {
        if case let .double(d) = rhs, d.isNaN {
          return nil
        }
        if let decStr = rhs.decimal128String,
           let decNum = Decimal128Number.parse(decStr),
           decNum.isNaN {
          return nil
        }
        let encodedRHS = IndexByteEncoder.encode(rhs, descending: isDesc)
        if let typeByte = encodedRHS.first {
          // Clamp the inequality scan to the Firestore value-type category of `rhs`. Numeric
          // values include NaN (tag 13) alongside regular numbers (tag 15) in ascending/descending
          // bit-inverted order.
          let typeLowerByte: UInt8
          let typeUpperByte: UInt8
          if !isDesc, typeByte == 15 {
            typeLowerByte = 13
            typeUpperByte = 16
          } else if isDesc, typeByte == ~UInt8(15) {
            typeLowerByte = ~UInt8(15)
            typeUpperByte = ~UInt8(13) &+ 1
          } else {
            typeLowerByte = typeByte
            typeUpperByte = typeByte &+ 1
          }
          var typeLower = prefix
          typeLower.append(typeLowerByte)
          lower = maxLower(lower, typeLower)
          if typeUpperByte > typeLowerByte {
            var typeUpper = prefix
            typeUpper.append(typeUpperByte)
            upper = minUpper(upper, typeUpper)
          }
        }

        var bound = prefix
        bound.append(encodedRHS)
        let succ = bytePrefixSuccessor(bound)

        // Translate operator to half-open [lower, upper) accounting for descending bit-inversion.
        switch (op, isDesc) {
        case (.greaterThanOrEqual, false), (.lessThanOrEqual, true):
          lower = maxLower(lower, bound)
        case (.greaterThan, false), (.lessThan, true):
          if let succ {
            lower = maxLower(lower, succ)
          } else {
            return nil
          }
        case (.lessThan, false), (.greaterThan, true):
          upper = minUpper(upper, bound)
        case (.lessThanOrEqual, false), (.greaterThanOrEqual, true):
          if let succ {
            upper = minUpper(upper, succ)
          }
        default:
          break
        }
      }
    }

    if let l = lower, let u = upper, !lexLess(l, u) {
      return nil
    }
    return (lower, upper)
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

  private func lexLess(_ a: Data, _ b: Data) -> Bool {
    a.lexicographicallyPrecedes(b)
  }

  private func maxLower(_ cur: Data?, _ cand: Data) -> Data {
    guard let cur else { return cand }
    return lexLess(cur, cand) ? cand : cur
  }

  private func minUpper(_ cur: Data?, _ cand: Data) -> Data {
    guard let cur else { return cand }
    return lexLess(cand, cur) ? cand : cur
  }
}
