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
//   C++:     Firestore/core/src/bundle/bundle_serializer.{h,cc}, timestamp_internal.{h,cc}
//   Android: firebase-firestore/.../bundle/BundleSerializer.java
//   Web:     packages/firestore/src/core/bundle_impl.ts
// Swift divergence: REST JSON `BundledQuery`, `Value`, and exact nanosecond RFC 3339 timestamp
// decoders split out of `Bundle.swift` to stay within file and function line ceilings.

import Foundation

extension BundleReader {
  private static let minProtobufTimestampSeconds: Int64 = -62_135_596_800
  private static let maxProtobufTimestampSeconds: Int64 = 253_402_300_799

  // MARK: - BundledQuery & Filter Decoding

  func decodeBundledQuery(_ dict: NSDictionary) throws -> BundledQuery {
    guard let parentStr = dict["parent"] as? String else {
      throw BundleError.invalidFormat("bundledQuery.parent missing")
    }
    let limitType = try decodeLimitType(dict["limitType"])
    guard let sq = dict["structuredQuery"] as? NSDictionary else {
      throw BundleError.invalidFormat("bundledQuery.structuredQuery missing")
    }
    if sq["select"] != nil {
      throw BundleError.invalidFormat("Bundle query select projection is not supported")
    }
    if sq["offset"] != nil {
      throw BundleError.invalidFormat("Bundle query offset is not supported")
    }

    let parentPath = try decodeParentPath(parentStr)
    let (path, collectionGroup) = try decodeFromClause(sq["from"], parentPath: parentPath)
    let filters = try decodeWhereClause(sq["where"])
    let orderBy = try decodeOrderByClause(sq["orderBy"])
    let limit = try decodeLimitClause(sq["limit"])
    let startAt = try decodeBoundClause(sq["startAt"], isStartAt: true)
    let endAt = try decodeBoundClause(sq["endAt"], isStartAt: false)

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

  private func decodeLimitType(_ raw: Any?) throws -> Query.LimitType {
    guard let raw else { return .first }
    guard let str = raw as? String else {
      throw BundleError.invalidFormat("bundledQuery.limitType must be a string")
    }
    switch str {
    case "FIRST": return .first
    case "LAST": return .last
    default:
      throw BundleError.invalidFormat("Unknown bundledQuery.limitType: \(str)")
    }
  }

  private func parseResourcePath(_ raw: String) throws -> ResourcePath {
    do {
      return try ResourcePath.parse(raw)
    } catch {
      throw BundleError.invalidFormat("Invalid resource path '\(raw)': \(error)")
    }
  }

  private func parseServerFieldPath(_ raw: String) throws -> FieldPath {
    do {
      return try FieldPath.parseServerFormat(raw)
    } catch {
      throw BundleError.invalidFormat("Invalid field path '\(raw)': \(error)")
    }
  }

  private func decodeParentPath(_ parentStr: String) throws -> ResourcePath {
    let root = serializer.documentsRootName
    if FirestoreCompare.utf8Equal(parentStr, root) {
      return ResourcePath([])
    }
    let prefix = root + "/"
    let parentBytes = parentStr.utf8
    let prefixBytes = prefix.utf8
    guard parentBytes.count >= prefixBytes.count,
          parentBytes.prefix(prefixBytes.count).elementsEqual(prefixBytes)
    else {
      throw BundleError
        .invalidFormat("bundledQuery.parent belongs to a different database: \(parentStr)")
    }
    let relSlice = parentBytes.dropFirst(prefixBytes.count)
    let relStr = String(decoding: relSlice, as: UTF8.self)
    return try parseResourcePath(relStr)
  }

  private func decodeFromClause(_ rawFrom: Any?,
                                parentPath: ResourcePath) throws -> (ResourcePath, String?) {
    guard let fromArr = rawFrom as? [Any], fromArr.count == 1,
          let first = fromArr[0] as? NSDictionary,
          let colID = first["collectionId"] as? String,
          !colID.isEmpty
    else {
      throw BundleError
        .invalidFormat("structuredQuery.from must have exactly one collection selector")
    }
    let allDesc: Bool
    if let rawAllDesc = first["allDescendants"] {
      guard let b = parseStrictBool(rawAllDesc) else {
        throw BundleError.invalidFormat("structuredQuery.from.allDescendants must be a boolean")
      }
      allDesc = b
    } else {
      allDesc = false
    }
    if allDesc {
      return (parentPath, colID)
    }
    return (ResourcePath(parentPath.segments + [colID]), nil)
  }

  private func decodeWhereClause(_ rawWhere: Any?) throws -> [Filter] {
    guard let rawWhere else { return [] }
    guard let whereDict = rawWhere as? NSDictionary else {
      throw BundleError.invalidFormat("structuredQuery.where must be a JSON object")
    }
    let decoded = try decodeRESTFilter(whereDict)
    if case let .and(sub) = decoded {
      return sub
    }
    return [decoded]
  }

  private func decodeOrderByClause(_ rawOrderBy: Any?) throws -> [OrderBy] {
    guard let rawOrderBy else { return [] }
    guard let orderArr = rawOrderBy as? [Any] else {
      throw BundleError.invalidFormat("structuredQuery.orderBy must be an array")
    }
    var result: [OrderBy] = []
    result.reserveCapacity(orderArr.count)
    for item in orderArr {
      guard let o = item as? NSDictionary,
            let fDict = o["field"] as? NSDictionary,
            let fpStr = fDict["fieldPath"] as? String
      else {
        throw BundleError.invalidFormat("structuredQuery.orderBy entry missing field.fieldPath")
      }
      let fp = try parseServerFieldPath(fpStr)
      let dir: OrderBy.Direction
      if let rawDir = o["direction"] {
        guard let dirStr = rawDir as? String else {
          throw BundleError.invalidFormat("structuredQuery.orderBy.direction must be a string")
        }
        switch dirStr {
        case "ASCENDING": dir = .ascending
        case "DESCENDING": dir = .descending
        default:
          throw BundleError.invalidFormat("Unknown structuredQuery.orderBy direction: \(dirStr)")
        }
      } else {
        dir = .ascending
      }
      result.append(OrderBy(field: fp, direction: dir))
    }
    return result
  }

  private func decodeLimitClause(_ rawLimit: Any?) throws -> Int? {
    guard let rawLimit else { return nil }
    let intVal: Int32?
    if let dict = rawLimit as? NSDictionary {
      intVal = parseStrictInt32(dict["value"])
    } else {
      intVal = parseStrictInt32(rawLimit)
    }
    guard let parsed = intVal, parsed >= 0 else {
      throw BundleError.invalidFormat("structuredQuery.limit must be a non-negative 32-bit integer")
    }
    return Int(parsed)
  }

  private func decodeBoundClause(_ rawBound: Any?, isStartAt: Bool) throws -> Bound? {
    guard let rawBound else { return nil }
    guard let dict = rawBound as? NSDictionary else {
      throw BundleError.invalidFormat("structuredQuery cursor bound must be a JSON object")
    }
    guard let rawValues = dict["values"] else { return nil }
    guard let arr = rawValues as? [Any] else {
      throw BundleError.invalidFormat("structuredQuery cursor values must be an array")
    }
    if arr.isEmpty {
      return nil
    }
    var vals: [FirestoreValue] = []
    vals.reserveCapacity(arr.count)
    for item in arr {
      guard let vd = item as? NSDictionary else {
        throw BundleError.invalidFormat("structuredQuery cursor value must be a Value object")
      }
      try vals.append(decodeRESTValue(vd))
    }
    let before: Bool
    if let rawBefore = dict["before"] {
      guard let b = parseStrictBool(rawBefore) else {
        throw BundleError.invalidFormat("structuredQuery cursor before must be a boolean")
      }
      before = b
    } else {
      before = false
    }
    return Bound(position: vals, inclusive: isStartAt ? before : !before)
  }

  func decodeRESTFilter(_ dict: NSDictionary) throws -> Filter {
    if let rawCF = dict["compositeFilter"] {
      guard let cf = rawCF as? NSDictionary,
            let op = cf["op"] as? String,
            op == "AND" || op == "OR"
      else {
        throw BundleError.invalidFormat("Invalid compositeFilter op")
      }
      let rawFilters: [Any]
      if let presentFilters = cf["filters"] {
        guard let arr = presentFilters as? [Any] else {
          throw BundleError.invalidFormat("compositeFilter.filters must be an array")
        }
        rawFilters = arr
      } else {
        rawFilters = []
      }
      var sub: [Filter] = []
      sub.reserveCapacity(rawFilters.count)
      for item in rawFilters {
        guard let fd = item as? NSDictionary else {
          throw BundleError.invalidFormat("compositeFilter element must be a JSON object")
        }
        try sub.append(decodeRESTFilter(fd))
      }
      return op == "OR" ? .or(sub) : .and(sub)
    }
    if let rawUF = dict["unaryFilter"] {
      guard let uf = rawUF as? NSDictionary,
            let fDict = uf["field"] as? NSDictionary,
            let fpStr = fDict["fieldPath"] as? String,
            let opStr = uf["op"] as? String
      else {
        throw BundleError.invalidFormat("Invalid unaryFilter")
      }
      let fp = try parseServerFieldPath(fpStr)
      switch opStr {
      case "IS_NULL": return .field(fp, .equal, .null)
      case "IS_NOT_NULL": return .field(fp, .notEqual, .null)
      case "IS_NAN": return .field(fp, .equal, .double(.nan))
      case "IS_NOT_NAN": return .field(fp, .notEqual, .double(.nan))
      default: throw BundleError.invalidFormat("Unknown unaryFilter op: \(opStr)")
      }
    }
    if let rawFF = dict["fieldFilter"] {
      guard let ff = rawFF as? NSDictionary,
            let fDict = ff["field"] as? NSDictionary,
            let fpStr = fDict["fieldPath"] as? String,
            let opStr = ff["op"] as? String,
            let valDict = ff["value"] as? NSDictionary
      else {
        throw BundleError.invalidFormat("Invalid fieldFilter")
      }
      let fp = try parseServerFieldPath(fpStr)
      let op = try parseRESTOp(opStr)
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

  // MARK: - REST Value Decoding

  /// Decodes Firestore REST JSON `Value` (`{"stringValue": ...}`, `{"integerValue": "42"}`, etc.).
  func decodeRESTValue(_ dict: NSDictionary) throws -> FirestoreValue {
    if dict["nullValue"] != nil { return .null }
    if let rawBool = dict["booleanValue"] {
      guard let b = parseStrictBool(rawBool) else {
        throw BundleError.invalidFormat("booleanValue must be a JSON boolean")
      }
      return .boolean(b)
    }
    if let rawInt = dict["integerValue"] {
      guard let i = parseStrictInt64(rawInt) else {
        throw BundleError.invalidFormat("integerValue must be an integer or decimal integer string")
      }
      return .integer(i)
    }
    if let rawDouble = dict["doubleValue"] {
      guard let d = parseStrictDouble(rawDouble) else {
        throw BundleError.invalidFormat("doubleValue must be a JSON number or float string")
      }
      return .double(d)
    }
    if let tsRaw = dict["timestampValue"] {
      return try .timestamp(parseTimestamp(tsRaw))
    }
    if let rawStr = dict["stringValue"] {
      guard let s = rawStr as? String else {
        throw BundleError.invalidFormat("stringValue must be a string")
      }
      return .string(s)
    }
    if let rawBytes = dict["bytesValue"] {
      guard let b64 = rawBytes as? String else {
        throw BundleError.invalidFormat("bytesValue must be a base64 string")
      }
      return try .bytes(decodeBase64Bytes(b64))
    }
    if let rawRef = dict["referenceValue"] {
      guard let ref = rawRef as? String else {
        throw BundleError.invalidFormat("referenceValue must be a string")
      }
      return try decodeRESTReference(ref)
    }
    if let rawGP = dict["geoPointValue"] {
      return try decodeRESTGeoPoint(rawGP)
    }
    if let rawArr = dict["arrayValue"] {
      return try decodeRESTArray(rawArr)
    }
    if let rawMap = dict["mapValue"] {
      return try decodeRESTMap(rawMap)
    }
    throw BundleError.invalidFormat("Unsupported REST Value JSON: \(dict)")
  }

  private func decodeBase64Bytes(_ b64: String) throws -> Data {
    if b64.isEmpty { return Data() }
    var normalized = String()
    normalized.reserveCapacity(b64.utf8.count)
    for byte in b64.utf8 {
      switch byte {
      case 0x20, 0x09, 0x0A, 0x0D:
        continue
      case 0x2D:
        normalized.append("+")
      case 0x5F:
        normalized.append("/")
      default:
        guard byte < 0x80 else {
          throw BundleError.invalidFormat("Invalid base64 data in bytesValue")
        }
        normalized.append(Character(UnicodeScalar(byte)))
      }
    }
    if normalized.isEmpty { return Data() }
    let rem = normalized.utf8.count % 4
    if rem == 1 {
      throw BundleError.invalidFormat("Invalid base64 length in bytesValue")
    }
    if rem == 2 {
      normalized += "=="
    } else if rem == 3 {
      normalized += "="
    }
    guard let decoded = Data(base64Encoded: normalized) else {
      throw BundleError.invalidFormat("Invalid base64 data in bytesValue")
    }
    return decoded
  }

  private func decodeRESTReference(_ ref: String) throws -> FirestoreValue {
    let path = try parseResourcePath(ref)
    let parts = path.segments
    guard parts.count >= 7,
          (parts.count - 5) % 2 == 0,
          parts[0] == "projects",
          !parts[1].isEmpty,
          parts[2] == "databases",
          !parts[3].isEmpty,
          parts[4] == "documents"
    else {
      throw BundleError.invalidFormat("Invalid REST referenceValue: \(ref)")
    }
    return .reference(
      DocumentReferenceValue(
        databaseID: DatabaseID(projectID: parts[1], databaseID: parts[3]),
        key: DocumentKey(path: ResourcePath(Array(parts[5...])))
      )
    )
  }

  private func decodeRESTGeoPoint(_ raw: Any) throws -> FirestoreValue {
    guard let gp = raw as? NSDictionary else {
      throw BundleError.invalidFormat("geoPointValue must be a JSON object")
    }
    let lat: Double
    if let rawLat = gp["latitude"] {
      guard let parsed = parseStrictDouble(rawLat) else {
        throw BundleError.invalidFormat("geoPointValue.latitude must be numeric")
      }
      lat = parsed
    } else {
      lat = 0.0
    }
    let lng: Double
    if let rawLng = gp["longitude"] {
      guard let parsed = parseStrictDouble(rawLng) else {
        throw BundleError.invalidFormat("geoPointValue.longitude must be numeric")
      }
      lng = parsed
    } else {
      lng = 0.0
    }
    guard lat.isFinite, (-90.0 ... 90.0).contains(lat) else {
      throw BundleError.invalidFormat("geoPointValue.latitude out of range [-90, 90]: \(lat)")
    }
    guard lng.isFinite, (-180.0 ... 180.0).contains(lng) else {
      throw BundleError.invalidFormat("geoPointValue.longitude out of range [-180, 180]: \(lng)")
    }
    return .geoPoint(GeoPoint(latitude: lat, longitude: lng))
  }

  private func decodeRESTArray(_ raw: Any) throws -> FirestoreValue {
    guard let arr = raw as? NSDictionary else {
      throw BundleError.invalidFormat("arrayValue must be a JSON object")
    }
    guard let rawValues = arr["values"] else { return .array([]) }
    guard let items = rawValues as? [Any] else {
      throw BundleError.invalidFormat("arrayValue.values must be an array")
    }
    var elems: [FirestoreValue] = []
    elems.reserveCapacity(items.count)
    for item in items {
      guard let vd = item as? NSDictionary else {
        throw BundleError.invalidFormat("arrayValue element must be a Value object")
      }
      try elems.append(decodeRESTValue(vd))
    }
    return .array(elems)
  }

  private func decodeRESTMap(_ raw: Any) throws -> FirestoreValue {
    guard let mv = raw as? NSDictionary else {
      throw BundleError.invalidFormat("mapValue must be a JSON object")
    }
    var fields: [RawUTF8Key: FirestoreValue] = [:]
    if let rawFieldsObj = mv["fields"] {
      guard let rawFields = rawFieldsObj as? NSDictionary else {
        throw BundleError.invalidFormat("mapValue.fields must be a JSON object")
      }
      for (rawK, rawV) in rawFields {
        guard let ks = rawK as? String, let vd = rawV as? NSDictionary else {
          throw BundleError
            .invalidFormat("mapValue.fields entry must map string key to Value object")
        }
        fields[RawUTF8Key(ks)] = try decodeRESTValue(vd)
      }
    }
    if fields.count == 2,
       case let .string(typeStr) = fields[RawUTF8Key("__type__")],
       FirestoreCompare.utf8Equal(typeStr, "__vector__"),
       case let .array(vecElems) = fields[RawUTF8Key("value")] {
      var doubles: [Double] = []
      doubles.reserveCapacity(vecElems.count)
      var allNumeric = true
      for elem in vecElems {
        switch elem {
        case let .double(d): doubles.append(d)
        case let .integer(i): doubles.append(Double(i))
        default: allNumeric = false
        }
        if !allNumeric { break }
      }
      if allNumeric {
        return .vector(VectorValue(doubles))
      }
    }
    return .map(fields)
  }

  // MARK: - Strict Numeric / Boolean Helpers

  func parseStrictBool(_ raw: Any?) -> Bool? {
    guard let num = raw as? NSNumber, CFGetTypeID(num) == CFBooleanGetTypeID() else {
      return nil
    }
    return num.boolValue
  }

  func parseStrictInt64(_ raw: Any?) -> Int64? {
    if let s = raw as? String {
      return Int64(s)
    }
    guard let num = raw as? NSNumber, CFGetTypeID(num) != CFBooleanGetTypeID() else {
      return nil
    }
    if let dec = num as? NSDecimalNumber {
      var d = dec.decimalValue
      guard !d.isNaN else { return nil }
      var rounded = Decimal()
      NSDecimalRound(&rounded, &d, 0, .plain)
      guard rounded == d else { return nil }
      return Int64(dec.stringValue)
    }
    if CFNumberIsFloatType(num) {
      let d = num.doubleValue
      guard d.isFinite, d.rounded(.towardZero) == d,
            abs(d) < 9_007_199_254_740_992.0
      else {
        return nil
      }
      return Int64(d)
    }
    return Int64(num.stringValue)
  }

  func parseStrictInt32(_ raw: Any?) -> Int32? {
    guard let val = parseStrictInt64(raw),
          val >= Int64(Int32.min), val <= Int64(Int32.max)
    else {
      return nil
    }
    return Int32(val)
  }

  func parseStrictDouble(_ raw: Any?) -> Double? {
    if let num = raw as? NSNumber {
      guard CFGetTypeID(num) != CFBooleanGetTypeID() else { return nil }
      return num.doubleValue
    }
    if let s = raw as? String {
      if s == "NaN" { return .nan }
      if s == "Infinity" { return .infinity }
      if s == "-Infinity" { return -.infinity }
      return Double(s)
    }
    return nil
  }

  // MARK: - Strict RFC 3339 & Object Timestamp Parsing

  /// Parses either an RFC 3339 string (`1970-01-01T00:00:00.000500000Z`) or `{seconds, nanos}`
  /// dictionary with exact nanosecond precision and strict calendar/range validation.
  func parseTimestamp(_ raw: Any?) throws -> SnapshotVersion {
    guard let raw else {
      throw BundleError.invalidFormat("Required timestamp is missing")
    }
    if let dict = raw as? NSDictionary {
      return try parseTimestampObject(dict)
    }
    guard let str = raw as? String, !str.isEmpty else {
      throw BundleError
        .invalidFormat("Timestamp must be an RFC3339 string or {seconds, nanos} object")
    }
    return try parseRFC3339Timestamp(str)
  }

  private func parseTimestampObject(_ dict: NSDictionary) throws -> SnapshotVersion {
    let sec: Int64
    if let rawSec = dict["seconds"] {
      guard let parsed = parseStrictInt64(rawSec) else {
        throw BundleError.invalidFormat("Timestamp.seconds must be an integer")
      }
      sec = parsed
    } else {
      sec = 0
    }
    let nanos: Int32
    if let rawNanos = dict["nanos"] {
      guard let parsed = parseStrictInt32(rawNanos) else {
        throw BundleError.invalidFormat("Timestamp.nanos must be an integer")
      }
      nanos = parsed
    } else {
      nanos = 0
    }
    guard sec >= Self.minProtobufTimestampSeconds,
          sec <= Self.maxProtobufTimestampSeconds,
          nanos >= 0,
          nanos <= 999_999_999
    else {
      throw BundleError.invalidFormat("Timestamp out of valid protobuf range")
    }
    return Timestamp(seconds: sec, nanoseconds: nanos)
  }

  private func parseRFC3339Timestamp(_ str: String) throws -> SnapshotVersion {
    let bytes = Array(str.utf8)
    // Minimum RFC3339 length: "YYYY-MM-DDTHH:MM:SSZ" (20 ASCII bytes).
    guard bytes.count >= 20 else {
      throw BundleError.invalidFormat("Invalid RFC3339 timestamp: \(str)")
    }
    guard bytes[4] == 0x2D, bytes[7] == 0x2D,
          bytes[10] == 0x54 || bytes[10] == 0x74 || bytes[10] == 0x20, // 'T', 't', or ' '
          bytes[13] == 0x3A, bytes[16] == 0x3A
    else {
      throw BundleError.invalidFormat("Invalid RFC3339 timestamp separators: \(str)")
    }

    guard let year = Self.parseFixedASCIIUInt(bytes[0 ..< 4]),
          let month = Self.parseFixedASCIIUInt(bytes[5 ..< 7]),
          let day = Self.parseFixedASCIIUInt(bytes[8 ..< 10]),
          let hour = Self.parseFixedASCIIUInt(bytes[11 ..< 13]),
          let minute = Self.parseFixedASCIIUInt(bytes[14 ..< 16]),
          let second = Self.parseFixedASCIIUInt(bytes[17 ..< 19])
    else {
      throw BundleError.invalidFormat("Non-digit component in RFC3339 timestamp: \(str)")
    }

    guard (1 ... 9999).contains(year),
          (1 ... 12).contains(month),
          (1 ... Self.daysInMonth(year: year, month: month)).contains(day),
          (0 ... 23).contains(hour),
          (0 ... 59).contains(minute),
          (0 ... 59).contains(second)
    else {
      throw BundleError
        .invalidFormat("Out-of-range date/time component in RFC3339 timestamp: \(str)")
    }

    var idx = 19
    var nanos: Int32 = 0
    if idx < bytes.count && bytes[idx] == 0x2E { // '.'
      idx += 1
      let fracStart = idx
      while idx < bytes.count && bytes[idx] >= 0x30 && bytes[idx] <= 0x39 {
        idx += 1
      }
      let fracLen = idx - fracStart
      guard fracLen >= 1 && fracLen <= 9 else {
        throw BundleError.invalidFormat("Invalid fractional seconds in RFC3339 timestamp: \(str)")
      }
      var scaled: Int32 = 0
      for i in fracStart ..< idx {
        scaled = scaled * 10 + Int32(bytes[i] - 0x30)
      }
      for _ in fracLen ..< 9 {
        scaled *= 10
      }
      nanos = scaled
    }

    let zoneOffsetSec = try Self.parseRFC3339Timezone(bytes[idx...], original: str)

    // Howard Hinnant civil-date formula; all components are validated above so arithmetic cannot
    // overflow.
    let y = year - (month <= 2 ? 1 : 0)
    let era = (y >= 0 ? y : y - 399) / 400
    let yoe = y - era * 400
    let mAdj = month + (month > 2 ? -3 : 9)
    let doy = (153 * mAdj + 2) / 5 + day - 1
    let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy
    let daysSinceEpoch = Int64(era * 146_097 + doe - 719_468)
    let totalSeconds =
      daysSinceEpoch * 86400 + Int64(hour * 3600 + minute * 60 + second) - zoneOffsetSec

    guard totalSeconds >= Self.minProtobufTimestampSeconds,
          totalSeconds <= Self.maxProtobufTimestampSeconds
    else {
      throw BundleError.invalidFormat("Timestamp out of valid protobuf range: \(str)")
    }
    return Timestamp(seconds: totalSeconds, nanoseconds: nanos)
  }

  private static func parseRFC3339Timezone(_ slice: ArraySlice<UInt8>,
                                           original: String) throws -> Int64 {
    guard let first = slice.first else {
      throw BundleError.invalidFormat("Missing timezone in RFC3339 timestamp: \(original)")
    }
    if first == 0x5A || first == 0x7A { // 'Z' / 'z'
      guard slice.count == 1 else {
        throw BundleError
          .invalidFormat("Trailing characters after Z in RFC3339 timestamp: \(original)")
      }
      return 0
    }
    guard first == 0x2B || first == 0x2D, // '+' / '-'
          slice.count == 6
    else {
      throw BundleError.invalidFormat("Invalid timezone in RFC3339 timestamp: \(original)")
    }
    let start = slice.startIndex
    guard slice[start + 3] == 0x3A,
          let zh = parseFixedASCIIUInt(slice[(start + 1) ..< (start + 3)]),
          let zm = parseFixedASCIIUInt(slice[(start + 4) ..< (start + 6)]),
          (0 ... 23).contains(zh),
          (0 ... 59).contains(zm)
    else {
      throw BundleError
        .invalidFormat("Out-of-range timezone offset in RFC3339 timestamp: \(original)")
    }
    let offset = Int64(zh * 3600 + zm * 60)
    return first == 0x2D ? -offset : offset
  }

  private static func parseFixedASCIIUInt(_ slice: ArraySlice<UInt8>) -> Int? {
    guard !slice.isEmpty else { return nil }
    var value = 0
    for byte in slice {
      guard byte >= 0x30, byte <= 0x39 else { return nil }
      value = value * 10 + Int(byte - 0x30)
    }
    return value
  }

  private static func daysInMonth(year: Int, month: Int) -> Int {
    switch month {
    case 1, 3, 5, 7, 8, 10, 12: return 31
    case 4, 6, 9, 11: return 30
    case 2:
      let isLeap = (year % 4 == 0 && year % 100 != 0) || (year % 400 == 0)
      return isLeap ? 29 : 28
    default: return 0
    }
  }
}
