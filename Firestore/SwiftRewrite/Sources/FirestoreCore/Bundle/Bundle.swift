// Cross-SDK provenance:
//   C++:     Firestore/core/src/bundle/bundle_reader.{h,cc}, bundle_serializer.{h,cc}
//   Android: firebase-firestore/.../bundle/BundleReader.java, BundleSerializer.java
//   Web:     packages/firestore/src/core/bundle_impl.ts
// Swift divergence: single-pass length-prefixed JSON bundle parser using `JSONSerialization`
// with exact nanosecond RFC 3339 timestamp parsing (avoiding `Date` double precision loss).

import Foundation

public enum BundleError: Error, Sendable, Equatable {
  case invalidFormat(String)
}

public struct BundleMetadata: Sendable, Equatable {
  public let bundleID: String
  public let schemaVersion: Int32
  public let createTime: SnapshotVersion
  public let totalDocuments: Int32
  public let totalBytes: Int64

  public init(
    bundleID: String,
    schemaVersion: Int32,
    createTime: SnapshotVersion,
    totalDocuments: Int32,
    totalBytes: Int64
  ) {
    self.bundleID = bundleID
    self.schemaVersion = schemaVersion
    self.createTime = createTime
    self.totalDocuments = totalDocuments
    self.totalBytes = totalBytes
  }
}

public struct BundledQuery: Sendable, Equatable {
  public let target: Target
  public let limitType: Query.LimitType

  public init(target: Target, limitType: Query.LimitType = .first) {
    self.target = target
    self.limitType = limitType
  }

  public func toQuery() -> Query {
    Query(
      path: target.path,
      collectionGroup: target.collectionGroup,
      filters: target.filters,
      orderBy: target.orderBy,
      limit: target.limit,
      limitType: limitType,
      startAt: target.startAt,
      endAt: target.endAt
    )
  }
}

public struct NamedQuery: Sendable, Equatable {
  public let name: String
  public let bundledQuery: BundledQuery
  public let readTime: SnapshotVersion

  public init(name: String, bundledQuery: BundledQuery, readTime: SnapshotVersion) {
    self.name = name
    self.bundledQuery = bundledQuery
    self.readTime = readTime
  }
}

public struct BundledDocumentMetadata: Sendable, Equatable {
  public let key: DocumentKey
  public let readTime: SnapshotVersion
  public let exists: Bool
  public let queries: [String]

  public init(key: DocumentKey, readTime: SnapshotVersion, exists: Bool, queries: [String] = []) {
    self.key = key
    self.readTime = readTime
    self.exists = exists
    self.queries = queries
  }
}

public struct LoadBundleTaskProgress: Sendable, Equatable {
  public enum State: Sendable, Equatable {
    case inProgress
    case success
    case error
  }
  public let documentsLoaded: Int32
  public let totalDocuments: Int32
  public let bytesLoaded: Int64
  public let totalBytes: Int64
  public let state: State

  public init(
    documentsLoaded: Int32,
    totalDocuments: Int32,
    bytesLoaded: Int64,
    totalBytes: Int64,
    state: State
  ) {
    self.documentsLoaded = documentsLoaded
    self.totalDocuments = totalDocuments
    self.bytesLoaded = bytesLoaded
    self.totalBytes = totalBytes
    self.state = state
  }
}

public struct ParsedBundle: Sendable, Equatable {
  public let metadata: BundleMetadata
  public let namedQueries: [NamedQuery]
  public let documents: [MutableDocument]
  public let matchingKeysByQueryName: [String: Set<DocumentKey>]
}

/// Parses Firestore length-prefixed JSON bundle streams (`<byte_len>{...json...}...`),
/// mirroring `firebase-ios-sdk/Firestore/core/src/bundle/bundle_reader.cc` and `bundle_serializer.cc`.
public struct BundleReader: Sendable {
  private let serializer: FirestoreSerializer

  public init(databaseID: DatabaseID) {
    self.serializer = FirestoreSerializer(databaseID: databaseID)
  }

  public func parse(_ data: Data) throws -> ParsedBundle {
    guard let parsed = try parseIncremental(data).parsed else {
      throw BundleError.invalidFormat("Bundle missing required metadata element")
    }
    return parsed
  }

  public func parseIncremental(
    _ data: Data,
    shouldSkipMetadata: ((BundleMetadata) throws -> Bool)? = nil,
    onProgress: ((LoadBundleTaskProgress) -> Void)? = nil
  ) throws -> (parsed: ParsedBundle?, skippedMetadata: BundleMetadata?) {
    let bytes = Array(data)
    var cursor = 0
    var metadata: BundleMetadata? = nil
    var metaEndCursor = 0
    var namedQueries: [NamedQuery] = []
    var pendingMeta: BundledDocumentMetadata? = nil
    var documents: [MutableDocument] = []
    var matchingKeysByQueryName: [String: Set<DocumentKey>] = [:]

    func emitDocProgress() {
      guard let meta = metadata else { return }
      onProgress?(
        LoadBundleTaskProgress(
          documentsLoaded: Int32(documents.count),
          totalDocuments: meta.totalDocuments,
          bytesLoaded: Int64(cursor - metaEndCursor),
          totalBytes: meta.totalBytes,
          state: .inProgress
        )
      )
    }

    func finalizeMissingPendingMeta() {
      guard let meta = pendingMeta else { return }
      pendingMeta = nil
      if !meta.exists {
        documents.append(
          MutableDocument(
            key: meta.key,
            state: .noDocument,
            version: meta.readTime,
            readTime: meta.readTime
          )
        )
        emitDocProgress()
      }
    }

    while cursor < bytes.count {
      // Read ASCII decimal byte-length prefix until '{'
      let lenStart = cursor
      while cursor < bytes.count && bytes[cursor] != 0x7B {  // '{'
        cursor += 1
      }
      guard cursor > lenStart, cursor < bytes.count else {
        throw BundleError.invalidFormat("Missing or malformed bundle element length prefix")
      }
      guard let lenStr = String(bytes: bytes[lenStart..<cursor], encoding: .utf8),
        let elemLen = Int(lenStr.trimmingCharacters(in: .whitespacesAndNewlines)),
        elemLen > 0,
        cursor + elemLen <= bytes.count
      else {
        throw BundleError.invalidFormat("Invalid bundle element byte length")
      }
      let elemData = Data(bytes[cursor..<(cursor + elemLen)])
      cursor += elemLen

      guard let obj = try JSONSerialization.jsonObject(with: elemData) as? NSDictionary else {
        throw BundleError.invalidFormat("Bundle element is not a JSON object")
      }

      if let metaObj = obj["metadata"] as? NSDictionary {
        let meta = try decodeBundleMetadata(metaObj)
        metadata = meta
        metaEndCursor = cursor
        if try shouldSkipMetadata?(meta) == true {
          return (nil, meta)
        }
        onProgress?(
          LoadBundleTaskProgress(
            documentsLoaded: 0,
            totalDocuments: meta.totalDocuments,
            bytesLoaded: 0,
            totalBytes: meta.totalBytes,
            state: .inProgress
          )
        )
      } else if let nqObj = obj["namedQuery"] as? NSDictionary {
        finalizeMissingPendingMeta()
        namedQueries.append(try decodeNamedQuery(nqObj))
      } else if let dmObj = obj["documentMetadata"] as? NSDictionary {
        finalizeMissingPendingMeta()
        let dm = try decodeDocumentMetadata(dmObj)
        for qName in dm.queries {
          matchingKeysByQueryName[qName, default: []].insert(dm.key)
        }
        if dm.exists {
          pendingMeta = dm
        } else {
          documents.append(
            MutableDocument(
              key: dm.key,
              state: .noDocument,
              version: dm.readTime,
              readTime: dm.readTime
            )
          )
          emitDocProgress()
        }
      } else if let docObj = obj["document"] as? NSDictionary {
        guard let meta = pendingMeta else {
          throw BundleError.invalidFormat("Unexpected bundle document without preceding documentMetadata")
        }
        pendingMeta = nil
        var doc = try decodeRESTDocument(docObj)
        guard doc.key == meta.key else {
          throw BundleError.invalidFormat("Bundle document key \(doc.key) did not match metadata key \(meta.key)")
        }
        doc.readTime = meta.readTime
        documents.append(doc)
        emitDocProgress()
      } else {
        throw BundleError.invalidFormat("Unknown bundle element key")
      }
    }

    finalizeMissingPendingMeta()

    guard let metadata else {
      throw BundleError.invalidFormat("Bundle missing required metadata element")
    }
    return (
      ParsedBundle(
        metadata: metadata,
        namedQueries: namedQueries,
        documents: documents,
        matchingKeysByQueryName: matchingKeysByQueryName
      ),
      nil
    )
  }

  // MARK: - Element Decoders

  private func decodeBundleMetadata(_ dict: NSDictionary) throws -> BundleMetadata {
    guard let id = dict["id"] as? String else {
      throw BundleError.invalidFormat("metadata.id missing")
    }
    let version = (dict["version"] as? NSNumber)?.int32Value ?? 1
    let createTime = try parseTimestamp(dict["createTime"])
    let totalDocs = (dict["totalDocuments"] as? NSNumber)?.int32Value ?? 0
    let totalBytes = parseInt64(dict["totalBytes"]) ?? 0
    return BundleMetadata(
      bundleID: id,
      schemaVersion: version,
      createTime: createTime,
      totalDocuments: totalDocs,
      totalBytes: totalBytes
    )
  }

  private func decodeNamedQuery(_ dict: NSDictionary) throws -> NamedQuery {
    guard let name = dict["name"] as? String,
      let bqDict = dict["bundledQuery"] as? NSDictionary
    else {
      throw BundleError.invalidFormat("namedQuery missing name or bundledQuery")
    }
    let readTime = try parseTimestamp(dict["readTime"])
    let bq = try decodeBundledQuery(bqDict)
    return NamedQuery(name: name, bundledQuery: bq, readTime: readTime)
  }

  private func decodeBundledQuery(_ dict: NSDictionary) throws -> BundledQuery {
    let parentStr = (dict["parent"] as? String) ?? serializer.documentsRootName
    let limitTypeStr = (dict["limitType"] as? String) ?? "FIRST"
    let limitType: Query.LimitType = (limitTypeStr == "LAST") ? .last : .first
    let sq = (dict["structuredQuery"] as? NSDictionary) ?? [:]

    // Resolve parent ResourcePath relative to documentsRootName
    let parentPath: ResourcePath
    if parentStr == serializer.documentsRootName {
      parentPath = ResourcePath([])
    } else if parentStr.hasPrefix(serializer.documentsRootName + "/") {
      parentPath = ResourcePath(canonical: String(parentStr.dropFirst(serializer.documentsRootName.count + 1)))
    } else {
      parentPath = ResourcePath([])
    }

    var path = parentPath
    var collectionGroup: String? = nil
    if let fromArr = sq["from"] as? [NSDictionary], let first = fromArr.first {
      let colID = (first["collectionId"] as? String) ?? ""
      let allDesc = (first["allDescendants"] as? Bool) ?? false
      if allDesc {
        collectionGroup = colID
      } else if !colID.isEmpty {
        path = ResourcePath(parentPath.segments + [colID])
      }
    }

    var filters: [Filter] = []
    if let whereDict = sq["where"] as? NSDictionary {
      let decoded = try decodeRESTFilter(whereDict)
      if case .and(let sub) = decoded {
        filters = sub
      } else {
        filters = [decoded]
      }
    }

    var orderBy: [OrderBy] = []
    if let orderArr = sq["orderBy"] as? [NSDictionary] {
      for o in orderArr {
        if let fDict = o["field"] as? NSDictionary, let fpStr = fDict["fieldPath"] as? String {
          let fp = try FieldPath.parseServerFormat(fpStr)
          let dir: OrderBy.Direction = ((o["direction"] as? String) == "DESCENDING") ? .descending : .ascending
          orderBy.append(OrderBy(field: fp, direction: dir))
        }
      }
    }

    let limit: Int? = {
      if let n = sq["limit"] as? NSNumber { return n.intValue }
      if let d = sq["limit"] as? NSDictionary, let v = d["value"] as? NSNumber { return v.intValue }
      return nil
    }()

    var startAt: Bound? = nil
    if let sa = sq["startAt"] as? NSDictionary {
      let vals = try ((sa["values"] as? [NSDictionary]) ?? []).map { try decodeRESTValue($0) }
      let before = (sa["before"] as? Bool) ?? false
      startAt = Bound(position: vals, inclusive: before)
    }

    var endAt: Bound? = nil
    if let ea = sq["endAt"] as? NSDictionary {
      let vals = try ((ea["values"] as? [NSDictionary]) ?? []).map { try decodeRESTValue($0) }
      let before = (ea["before"] as? Bool) ?? false
      endAt = Bound(position: vals, inclusive: !before)
    }

    // Mirrors `bundle_serializer.cc:390-396`: construct Target with `.first` so `orderBy` is not
    // flipped twice when `limitType == .last`.
    let query = Query(
      path: path,
      collectionGroup: collectionGroup,
      filters: filters,
      orderBy: orderBy,
      limit: limit,
      limitType: .first,
      startAt: startAt,
      endAt: endAt
    )
    return BundledQuery(target: query.toTarget(), limitType: limitType)
  }

  private func decodeRESTFilter(_ dict: NSDictionary) throws -> Filter {
    if let cf = dict["compositeFilter"] as? NSDictionary {
      let op = (cf["op"] as? String) ?? "AND"
      let sub = try ((cf["filters"] as? [NSDictionary]) ?? []).map { try decodeRESTFilter($0) }
      return op == "OR" ? .or(sub) : .and(sub)
    }
    if let uf = dict["unaryFilter"] as? NSDictionary,
      let fDict = uf["field"] as? NSDictionary,
      let fpStr = fDict["fieldPath"] as? String
    {
      let fp = try FieldPath.parseServerFormat(fpStr)
      switch (uf["op"] as? String) ?? "" {
      case "IS_NULL": return .field(fp, .equal, .null)
      case "IS_NOT_NULL": return .field(fp, .notEqual, .null)
      case "IS_NAN": return .field(fp, .equal, .double(.nan))
      case "IS_NOT_NAN": return .field(fp, .notEqual, .double(.nan))
      default: throw BundleError.invalidFormat("Unknown unaryFilter op")
      }
    }
    if let ff = dict["fieldFilter"] as? NSDictionary,
      let fDict = ff["field"] as? NSDictionary,
      let fpStr = fDict["fieldPath"] as? String,
      let valDict = ff["value"] as? NSDictionary
    {
      let fp = try FieldPath.parseServerFormat(fpStr)
      let op = try parseRESTOp((ff["op"] as? String) ?? "")
      let val = try decodeRESTValue(valDict)
      return .field(fp, op, val)
    }
    throw BundleError.invalidFormat("Unsupported REST StructuredQuery.Filter")
  }

  private func parseRESTOp(_ op: String) throws -> FilterOperator {
    switch op {
    case "LESS_THAN": return .lessThan
    case "LESS_THAN_OR_EQUAL": return .lessThanOrEqual
    case "EQUAL": return .equal
    case "NOT_EQUAL": return .notEqual
    case "GREATER_THAN": return .greaterThan
    case "GREATER_THAN_OR_EQUAL": return .greaterThanOrEqual
    case "ARRAY_CONTAINS": return .arrayContains
    case "IN": return .in
    case "ARRAY_CONTAINS_ANY": return .arrayContainsAny
    case "NOT_IN": return .notIn
    default: throw BundleError.invalidFormat("Unknown REST FieldFilter op: \(op)")
    }
  }

  private func decodeDocumentMetadata(_ dict: NSDictionary) throws -> BundledDocumentMetadata {
    guard let name = dict["name"] as? String else {
      throw BundleError.invalidFormat("documentMetadata.name missing")
    }
    let key = try serializer.decodeKey(name)
    let readTime = try parseTimestamp(dict["readTime"])
    let exists = (dict["exists"] as? Bool) ?? false
    let queries = (dict["queries"] as? [String]) ?? []
    return BundledDocumentMetadata(key: key, readTime: readTime, exists: exists, queries: queries)
  }

  private func decodeRESTDocument(_ dict: NSDictionary) throws -> MutableDocument {
    guard let name = dict["name"] as? String else {
      throw BundleError.invalidFormat("document.name missing")
    }
    let key = try serializer.decodeKey(name)
    let updateTime = try parseTimestamp(dict["updateTime"])
    var fields: [RawUTF8Key: FirestoreValue] = [:]
    if let rawFields = dict["fields"] as? NSDictionary {
      for (rawK, rawV) in rawFields {
        if let ks = rawK as? String, let vd = rawV as? NSDictionary {
          fields[RawUTF8Key(ks)] = try decodeRESTValue(vd)
        }
      }
    }
    return MutableDocument(
      key: key,
      state: .found,
      version: updateTime,
      readTime: updateTime,
      data: ObjectValue(fields),
      syncState: .synced
    )
  }

  /// Decodes Firestore REST JSON `Value` (`{"stringValue": ...}`, `{"integerValue": "42"}`, etc.).
  public func decodeRESTValue(_ dict: NSDictionary) throws -> FirestoreValue {
    if dict["nullValue"] != nil { return .null }
    if let b = dict["booleanValue"] as? Bool { return .boolean(b) }
    if let i = parseInt64(dict["integerValue"]) { return .integer(i) }
    if let d = parseDouble(dict["doubleValue"]) { return .double(d) }
    if let tsRaw = dict["timestampValue"] { return .timestamp(try parseTimestamp(tsRaw)) }
    if let s = dict["stringValue"] as? String { return .string(s) }
    if let b64 = dict["bytesValue"] as? String {
      return .bytes(Data(base64Encoded: b64) ?? Data())
    }
    if let ref = dict["referenceValue"] as? String {
      let parts = ref.split(separator: "/").map(String.init)
      guard parts.count >= 6, parts[0] == "projects", parts[2] == "databases", parts[4] == "documents" else {
        throw BundleError.invalidFormat("Invalid REST referenceValue: \(ref)")
      }
      return .reference(
        DocumentReferenceValue(
          databaseID: DatabaseID(projectID: parts[1], databaseID: parts[3]),
          key: DocumentKey(path: ResourcePath(Array(parts[5...])))
        )
      )
    }
    if let gp = dict["geoPointValue"] as? NSDictionary {
      let lat = parseDouble(gp["latitude"]) ?? 0.0
      let lng = parseDouble(gp["longitude"]) ?? 0.0
      return .geoPoint(GeoPoint(latitude: lat, longitude: lng))
    }
    if let arr = dict["arrayValue"] as? NSDictionary {
      let elems = try ((arr["values"] as? [NSDictionary]) ?? []).map { try decodeRESTValue($0) }
      return .array(elems)
    }
    if let mv = dict["mapValue"] as? NSDictionary {
      var fields: [RawUTF8Key: FirestoreValue] = [:]
      if let rawFields = mv["fields"] as? NSDictionary {
        for (rawK, rawV) in rawFields {
          if let ks = rawK as? String, let vd = rawV as? NSDictionary {
            fields[RawUTF8Key(ks)] = try decodeRESTValue(vd)
          }
        }
      }
      if case .string(let typeStr) = fields[RawUTF8Key("__type__")],
        typeStr == "__vector__",
        case .array(let vecElems) = fields[RawUTF8Key("value")]
      {
        let doubles: [Double] = vecElems.compactMap {
          switch $0 {
          case .double(let d): return d
          case .integer(let i): return Double(i)
          default: return nil
          }
        }
        return .vector(VectorValue(doubles))
      }
      return .map(fields)
    }
    throw BundleError.invalidFormat("Unsupported REST Value JSON: \(dict)")
  }

  private func parseInt64(_ raw: Any?) -> Int64? {
    if let s = raw as? String { return Int64(s) }
    if let n = raw as? NSNumber { return n.int64Value }
    return nil
  }

  private func parseDouble(_ raw: Any?) -> Double? {
    if let n = raw as? NSNumber { return n.doubleValue }
    if let s = raw as? String {
      if s == "NaN" { return .nan }
      if s == "Infinity" { return .infinity }
      if s == "-Infinity" { return -.infinity }
      return Double(s)
    }
    return nil
  }

  /// Parses either RFC 3339 string (`1970-01-01T00:00:00.000500000Z`) or `{seconds, nanos}` object
  /// with exact nanosecond precision (avoiding `Date`'s Double rounding loss!).
  public func parseTimestamp(_ raw: Any?) throws -> SnapshotVersion {
    guard let raw else { return .zero }
    if let dict = raw as? NSDictionary {
      let sec = parseInt64(dict["seconds"]) ?? 0
      let nanos = (dict["nanos"] as? NSNumber)?.int32Value ?? 0
      return Timestamp(seconds: sec, nanoseconds: nanos)
    }
    guard let str = raw as? String, !str.isEmpty else { return .zero }
    // Expected RFC 3339: YYYY-MM-DDTHH:MM:SS(.fffffffff)?(Z|+HH:MM|-HH:MM)
    let trimmed = str.trimmingCharacters(in: .whitespaces)
    guard let tIdx = trimmed.firstIndex(where: { $0 == "T" || $0 == "t" }) else {
      throw BundleError.invalidFormat("Invalid RFC3339 timestamp: \(str)")
    }
    let datePart = trimmed[..<tIdx]
    let timeAndZone = trimmed[trimmed.index(after: tIdx)...]
    let dParts = datePart.split(separator: "-")
    guard dParts.count == 3,
      let year = Int(dParts[0]),
      let month = Int(dParts[1]),
      let day = Int(dParts[2])
    else {
      throw BundleError.invalidFormat("Invalid date in timestamp: \(str)")
    }

    var zoneOffsetSec: Int64 = 0
    let timePart: Substring
    if timeAndZone.hasSuffix("Z") || timeAndZone.hasSuffix("z") {
      timePart = timeAndZone.dropLast()
    } else if let plusIdx = timeAndZone.lastIndex(of: "+") {
      timePart = timeAndZone[..<plusIdx]
      let zParts = timeAndZone[timeAndZone.index(after: plusIdx)...].split(separator: ":")
      if zParts.count == 2, let zh = Int64(zParts[0]), let zm = Int64(zParts[1]) {
        zoneOffsetSec = (zh * 3600) + (zm * 60)
      }
    } else if let minusIdx = timeAndZone.lastIndex(of: "-") {
      timePart = timeAndZone[..<minusIdx]
      let zParts = timeAndZone[timeAndZone.index(after: minusIdx)...].split(separator: ":")
      if zParts.count == 2, let zh = Int64(zParts[0]), let zm = Int64(zParts[1]) {
        zoneOffsetSec = -((zh * 3600) + (zm * 60))
      }
    } else {
      timePart = timeAndZone
    }

    var nanos: Int32 = 0
    let hmsPart: Substring
    if let dotIdx = timePart.firstIndex(of: ".") {
      hmsPart = timePart[..<dotIdx]
      var frac = String(timePart[timePart.index(after: dotIdx)...])
      if frac.count > 9 { frac = String(frac.prefix(9)) }
      while frac.count < 9 { frac.append("0") }
      nanos = Int32(frac) ?? 0
    } else {
      hmsPart = timePart
    }

    let tParts = hmsPart.split(separator: ":")
    guard tParts.count == 3,
      let hour = Int(tParts[0]),
      let minute = Int(tParts[1]),
      let second = Int(tParts[2])
    else {
      throw BundleError.invalidFormat("Invalid time in timestamp: \(str)")
    }

    // Civil-from-days / days-from-civil (Howard Hinnant algorithm, exact for all Gregorian dates)
    let y = year - (month <= 2 ? 1 : 0)
    let era = (y >= 0 ? y : y - 399) / 400
    let yoe = y - era * 400
    let mAdj = month + (month > 2 ? -3 : 9)
    let doy = (153 * mAdj + 2) / 5 + day - 1
    let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy
    let daysSinceEpoch = Int64(era * 146097 + doe - 719468)
    let totalSeconds = daysSinceEpoch * 86_400 + Int64(hour * 3600 + minute * 60 + second) - zoneOffsetSec
    return Timestamp(seconds: totalSeconds, nanoseconds: nanos)
  }
}
