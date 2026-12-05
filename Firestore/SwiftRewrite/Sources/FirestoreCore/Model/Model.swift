import Foundation

/// Wrapper around `String` whose `Equatable`, `Hashable`, and `Comparable` conformances
/// operate strictly on raw UTF-8 bytes rather than Swift's canonical Unicode equivalence.
/// Prevents NFD (`"cafe\u{0301}"`) and NFC (`"caf\u{00E9}"`) keys from colliding in
/// `Dictionary` or `Set`.
public struct RawUTF8Key: Sendable, Equatable, Hashable, Comparable, ExpressibleByStringLiteral, CustomStringConvertible {
  public let rawValue: String

  public init(_ rawValue: String) {
    self.rawValue = rawValue
  }

  public init(stringLiteral value: String) {
    self.rawValue = value
  }

  public var description: String { rawValue }

  public static func == (lhs: RawUTF8Key, rhs: RawUTF8Key) -> Bool {
    FirestoreCompare.utf8Equal(lhs.rawValue, rhs.rawValue)
  }

  public func hash(into hasher: inout Hasher) {
    FirestoreCompare.hashUTF8(rawValue, into: &hasher)
  }

  public static func < (lhs: RawUTF8Key, rhs: RawUTF8Key) -> Bool {
    FirestoreCompare.utf8Less(lhs.rawValue, rhs.rawValue)
  }
}

public struct Timestamp: Sendable, Equatable, Hashable, Comparable {
  public let seconds: Int64
  public let nanoseconds: Int32

  public static let zero = Timestamp(seconds: 0, nanoseconds: 0)

  public init(seconds: Int64, nanoseconds: Int32) {
    self.seconds = seconds
    self.nanoseconds = nanoseconds
  }

  public static func < (lhs: Timestamp, rhs: Timestamp) -> Bool {
    if lhs.seconds != rhs.seconds { return lhs.seconds < rhs.seconds }
    return lhs.nanoseconds < rhs.nanoseconds
  }
}

public typealias SnapshotVersion = Timestamp

public struct GeoPoint: Sendable, Equatable, Hashable, Comparable {
  public let latitude: Double
  public let longitude: Double

  public init(latitude: Double, longitude: Double) {
    self.latitude = latitude
    self.longitude = longitude
  }

  public static func == (lhs: GeoPoint, rhs: GeoPoint) -> Bool {
    FirestoreCompare.doubleBitwiseEqual(lhs.latitude, rhs.latitude)
      && FirestoreCompare.doubleBitwiseEqual(lhs.longitude, rhs.longitude)
  }

  public func hash(into hasher: inout Hasher) {
    FirestoreCompare.hashDoubleBitwise(latitude, into: &hasher)
    FirestoreCompare.hashDoubleBitwise(longitude, into: &hasher)
  }

  public static func < (lhs: GeoPoint, rhs: GeoPoint) -> Bool {
    let lat = FirestoreCompare.double(lhs.latitude, rhs.latitude)
    if lat != .same { return lat == .ascending }
    return FirestoreCompare.double(lhs.longitude, rhs.longitude) == .ascending
  }
}

public struct VectorValue: Sendable, Equatable, Hashable {
  public let values: [Double]

  public init(_ values: [Double]) {
    self.values = values
  }

  public static func == (lhs: VectorValue, rhs: VectorValue) -> Bool {
    guard lhs.values.count == rhs.values.count else { return false }
    for i in 0..<lhs.values.count {
      if !FirestoreCompare.doubleBitwiseEqual(lhs.values[i], rhs.values[i]) {
        return false
      }
    }
    return true
  }

  public func hash(into hasher: inout Hasher) {
    hasher.combine(values.count)
    for v in values {
      FirestoreCompare.hashDoubleBitwise(v, into: &hasher)
    }
  }
}

public enum PathError: Error, Sendable, Equatable {
  case invalidResourcePath(String)
  case invalidFieldPath(String)
}

public struct ResourcePath: Sendable, Equatable, Hashable, Comparable {
  public let segments: [String]

  public init(_ segments: [String]) {
    self.segments = segments
  }

  public init(canonical: String) {
    if canonical.isEmpty {
      self.segments = []
    } else {
      self.segments = canonical.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
    }
  }

  /// Validating initializer matching `ResourcePath::FromString` (rejects `"//"` empty segments).
  public static func parse(_ path: String) throws -> ResourcePath {
    if path.contains("//") {
      throw PathError.invalidResourcePath("Invalid path (\(path)). Paths must not contain // in them.")
    }
    let trimmed = path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
    if trimmed.isEmpty {
      return ResourcePath([])
    }
    return ResourcePath(trimmed.split(separator: "/", omittingEmptySubsequences: false).map(String.init))
  }

  public var canonicalString: String {
    segments.joined(separator: "/")
  }

  public var parent: ResourcePath {
    guard !segments.isEmpty else { return self }
    return ResourcePath(Array(segments.dropLast()))
  }

  public var lastSegment: String? { segments.last }

  public static func == (lhs: ResourcePath, rhs: ResourcePath) -> Bool {
    guard lhs.segments.count == rhs.segments.count else { return false }
    for i in 0..<lhs.segments.count {
      if !FirestoreCompare.utf8Equal(lhs.segments[i], rhs.segments[i]) {
        return false
      }
    }
    return true
  }

  public func hash(into hasher: inout Hasher) {
    hasher.combine(segments.count)
    for seg in segments {
      FirestoreCompare.hashUTF8(seg, into: &hasher)
    }
  }

  /// Matches `BasePath::CompareTo`: every segment uses `pathSegment` (numeric `__id<int64>__`
  /// ordering before UTF-8 string segments).
  public static func compare(_ lhs: ResourcePath, _ rhs: ResourcePath) -> FirestoreCompare.Result {
    let count = min(lhs.segments.count, rhs.segments.count)
    for i in 0..<count {
      let cmp = FirestoreCompare.pathSegment(lhs.segments[i], rhs.segments[i])
      if cmp != .same { return cmp }
    }
    if lhs.segments.count < rhs.segments.count { return .ascending }
    if lhs.segments.count > rhs.segments.count { return .descending }
    return .same
  }

  public static func < (lhs: ResourcePath, rhs: ResourcePath) -> Bool {
    compare(lhs, rhs) == .ascending
  }
}

public struct FieldPath: Sendable, Equatable, Hashable, Comparable {
  public static let keyFieldPath = FieldPath(["__name__"])

  public let segments: [String]

  public init(_ segments: [String]) {
    self.segments = segments
  }

  public init(dotted: String) {
    if dotted == "__name__" {
      self.segments = ["__name__"]
    } else {
      self.segments = dotted.split(separator: ".", omittingEmptySubsequences: false).map(String.init)
    }
  }

  /// Parses Firestore server-format field paths including backtick-quoted segments and `\` escapes
  /// (matching `firebase-ios-sdk/Firestore/core/src/model/field_path.cc:123-200`).
  public static func parseServerFormat(_ path: String) throws -> FieldPath {
    guard !path.isEmpty else {
      throw PathError.invalidFieldPath("Invalid field path: empty")
    }
    var segments: [String] = []
    var current = ""
    var inBackticks = false
    var i = path.startIndex
    while i < path.endIndex {
      let ch = path[i]
      if ch == "\\" {
        let next = path.index(after: i)
        guard next < path.endIndex else {
          throw PathError.invalidFieldPath("Trailing escape in field path: \(path)")
        }
        current.append(path[next])
        i = path.index(after: next)
        continue
      }
      if ch == "." && !inBackticks {
        guard !current.isEmpty else {
          throw PathError.invalidFieldPath("Empty segment in field path: \(path)")
        }
        segments.append(current)
        current = ""
        i = path.index(after: i)
        continue
      }
      if ch == "`" {
        inBackticks.toggle()
        i = path.index(after: i)
        continue
      }
      current.append(ch)
      i = path.index(after: i)
    }
    if inBackticks || current.isEmpty {
      throw PathError.invalidFieldPath("Unterminated backtick or empty trailing segment: \(path)")
    }
    segments.append(current)
    return FieldPath(segments)
  }

  /// Formats this field path in Firestore server format with backtick escaping where required.
  public var serverFormatString: String {
    segments.map { seg in
      if Self.isValidSimpleIdentifier(seg) {
        return seg
      }
      var escaped = "`"
      for ch in seg {
        if ch == "\\" || ch == "`" {
          escaped.append("\\")
        }
        escaped.append(ch)
      }
      escaped.append("`")
      return escaped
    }.joined(separator: ".")
  }

  private static func isValidSimpleIdentifier(_ s: String) -> Bool {
    guard let first = s.utf8.first else { return false }
    let isStart = (first >= 0x41 && first <= 0x5A) || (first >= 0x61 && first <= 0x7A) || first == 0x5F
    guard isStart else { return false }
    for b in s.utf8 {
      let ok = (b >= 0x41 && b <= 0x5A) || (b >= 0x61 && b <= 0x7A) || (b >= 0x30 && b <= 0x39) || b == 0x5F
      if !ok { return false }
    }
    return true
  }

  public var isKeyFieldPath: Bool { segments.count == 1 && FirestoreCompare.utf8Equal(segments[0], "__name__") }

  public static func == (lhs: FieldPath, rhs: FieldPath) -> Bool {
    guard lhs.segments.count == rhs.segments.count else { return false }
    for i in 0..<lhs.segments.count {
      if !FirestoreCompare.utf8Equal(lhs.segments[i], rhs.segments[i]) {
        return false
      }
    }
    return true
  }

  public func hash(into hasher: inout Hasher) {
    hasher.combine(segments.count)
    for seg in segments {
      FirestoreCompare.hashUTF8(seg, into: &hasher)
    }
  }

  public static func < (lhs: FieldPath, rhs: FieldPath) -> Bool {
    let count = min(lhs.segments.count, rhs.segments.count)
    for i in 0..<count {
      let cmp = FirestoreCompare.utf8(lhs.segments[i], rhs.segments[i])
      if cmp != .same { return cmp == .ascending }
    }
    return lhs.segments.count < rhs.segments.count
  }
}

public struct DocumentKey: Sendable, Equatable, Hashable, Comparable {
  public let path: ResourcePath

  public init(path: ResourcePath) {
    self.path = path
  }

  public init(canonical: String) {
    self.path = ResourcePath(canonical: canonical)
  }

  public var collectionPath: ResourcePath { path.parent }
  public var collectionGroup: String {
    guard path.segments.count >= 2 else { return "" }
    return path.segments[path.segments.count - 2]
  }
  public var documentID: String { path.lastSegment ?? "" }
  public var canonicalString: String { path.canonicalString }

  public static func < (lhs: DocumentKey, rhs: DocumentKey) -> Bool {
    lhs.path < rhs.path
  }
}

public struct DatabaseID: Sendable, Equatable, Hashable {
  public let projectID: String
  public let databaseID: String

  public init(projectID: String, databaseID: String = "(default)") {
    self.projectID = projectID
    self.databaseID = databaseID
  }

  public static func == (lhs: DatabaseID, rhs: DatabaseID) -> Bool {
    FirestoreCompare.utf8Equal(lhs.projectID, rhs.projectID)
      && FirestoreCompare.utf8Equal(lhs.databaseID, rhs.databaseID)
  }

  public func hash(into hasher: inout Hasher) {
    FirestoreCompare.hashUTF8(projectID, into: &hasher)
    FirestoreCompare.hashUTF8(databaseID, into: &hasher)
  }
}

public struct DocumentReferenceValue: Sendable, Equatable, Hashable {
  public let databaseID: DatabaseID
  public let key: DocumentKey

  public init(databaseID: DatabaseID, key: DocumentKey) {
    self.databaseID = databaseID
    self.key = key
  }
}

/// Safe Swift enum representation of a Firestore value.
/// Implements exact C++ `DoubleBitwiseEquals` + raw UTF-8 `Equatable` (distinguishing NFD vs NFC
/// strings/map keys, treating `NaN == NaN`, and treating `-0.0 != +0.0`), while `compare`
/// implements Firestore's canonical total ordering (`NaN` smallest, `-0.0 == +0.0`,
/// `serverTimestamp` between `timestamp` and `string`, and plain UTF-8 segment compare on `.reference`).
public indirect enum FirestoreValue: Sendable, Equatable {
  case null
  case boolean(Bool)
  case integer(Int64)
  case double(Double)
  case timestamp(Timestamp)
  case serverTimestamp(localWriteTime: Timestamp, previousValue: FirestoreValue?)
  case string(String)
  case bytes(Data)
  case reference(DocumentReferenceValue)
  case geoPoint(GeoPoint)
  case array([FirestoreValue])
  case vector(VectorValue)
  case map([RawUTF8Key: FirestoreValue])

  /// Convenience builder accepting `[String: FirestoreValue]`.
  public static func mapFromStrings(_ fields: [String: FirestoreValue]) -> FirestoreValue {
    var out: [RawUTF8Key: FirestoreValue] = [:]
    out.reserveCapacity(fields.count)
    for (k, v) in fields {
      out[RawUTF8Key(k)] = v
    }
    return .map(out)
  }

  /// Firestore canonical type ordering matching `value_util.h:113-135` `TypeOrder`.
  public var typeOrder: Int {
    switch self {
    case .null: return 0
    case .boolean: return 1
    case .integer, .double: return 2
    case .timestamp: return 3
    case .serverTimestamp: return 4
    case .string: return 5
    case .bytes: return 6
    case .reference: return 7
    case .geoPoint: return 8
    case .array: return 9
    case .vector: return 10
    case .map: return 11
    }
  }

  public static func == (lhs: FirestoreValue, rhs: FirestoreValue) -> Bool {
    switch lhs {
    case .null:
      if case .null = rhs { return true }
      return false
    case .boolean(let a):
      if case .boolean(let b) = rhs { return a == b }
      return false
    case .integer(let a):
      if case .integer(let b) = rhs { return a == b }
      return false
    case .double(let a):
      if case .double(let b) = rhs { return FirestoreCompare.doubleBitwiseEqual(a, b) }
      return false
    case .timestamp(let a):
      if case .timestamp(let b) = rhs { return a == b }
      return false
    case .serverTimestamp(let aTime, let aPrev):
      if case .serverTimestamp(let bTime, let bPrev) = rhs {
        return aTime == bTime && aPrev == bPrev
      }
      return false
    case .string(let a):
      if case .string(let b) = rhs { return FirestoreCompare.utf8Equal(a, b) }
      return false
    case .bytes(let a):
      if case .bytes(let b) = rhs { return a == b }
      return false
    case .reference(let a):
      if case .reference(let b) = rhs { return a == b }
      return false
    case .geoPoint(let a):
      if case .geoPoint(let b) = rhs { return a == b }
      return false
    case .array(let a):
      if case .array(let b) = rhs { return a == b }
      return false
    case .vector(let a):
      if case .vector(let b) = rhs { return a == b }
      return false
    case .map(let a):
      if case .map(let b) = rhs { return a == b }
      return false
    }
  }

  public static func compare(_ lhs: FirestoreValue, _ rhs: FirestoreValue) -> FirestoreCompare.Result {
    let lo = lhs.typeOrder
    let ro = rhs.typeOrder
    if lo != ro {
      return lo < ro ? .ascending : .descending
    }
    switch lhs {
    case .null:
      return .same
    case .boolean(let a):
      if case .boolean(let b) = rhs {
        return a == b ? .same : (a ? .descending : .ascending)
      }
    case .integer(let a):
      switch rhs {
      case .integer(let b):
        return a < b ? .ascending : (a > b ? .descending : .same)
      case .double(let b):
        return FirestoreCompare.mixedNumber(int64: a, double: b)
      default: break
      }
    case .double(let a):
      switch rhs {
      case .double(let b):
        return FirestoreCompare.double(a, b)
      case .integer(let b):
        return FirestoreCompare.mixedNumber(double: a, int64: b)
      default: break
      }
    case .timestamp(let a):
      if case .timestamp(let b) = rhs {
        if a < b { return .ascending }
        if b < a { return .descending }
        return .same
      }
    case .serverTimestamp(let aTime, _):
      if case .serverTimestamp(let bTime, _) = rhs {
        if aTime < bTime { return .ascending }
        if bTime < aTime { return .descending }
        return .same
      }
    case .string(let a):
      if case .string(let b) = rhs {
        return FirestoreCompare.utf8(a, b)
      }
    case .bytes(let a):
      if case .bytes(let b) = rhs {
        let count = min(a.count, b.count)
        for i in 0..<count {
          let x = a[a.index(a.startIndex, offsetBy: i)]
          let y = b[b.index(b.startIndex, offsetBy: i)]
          if x != y { return x < y ? .ascending : .descending }
        }
        return a.count < b.count ? .ascending : (a.count > b.count ? .descending : .same)
      }
    case .reference(let a):
      // Matches C++ CompareReferences (value_util.cc:384-399): compares every segment as plain
      // UTF-8 string (NOT numeric __id<int64>__ ordering).
      if case .reference(let b) = rhs {
        let p = FirestoreCompare.utf8(a.databaseID.projectID, b.databaseID.projectID)
        if p != .same { return p }
        let d = FirestoreCompare.utf8(a.databaseID.databaseID, b.databaseID.databaseID)
        if d != .same { return d }
        let ls = a.key.path.segments
        let rs = b.key.path.segments
        let count = min(ls.count, rs.count)
        for i in 0..<count {
          let scmp = FirestoreCompare.utf8(ls[i], rs[i])
          if scmp != .same { return scmp }
        }
        return ls.count < rs.count ? .ascending : (ls.count > rs.count ? .descending : .same)
      }
    case .geoPoint(let a):
      if case .geoPoint(let b) = rhs {
        let lat = FirestoreCompare.double(a.latitude, b.latitude)
        if lat != .same { return lat }
        return FirestoreCompare.double(a.longitude, b.longitude)
      }
    case .array(let a):
      if case .array(let b) = rhs {
        let count = min(a.count, b.count)
        for i in 0..<count {
          let cmp = compare(a[i], b[i])
          if cmp != .same { return cmp }
        }
        return a.count < b.count ? .ascending : (a.count > b.count ? .descending : .same)
      }
    case .vector(let a):
      if case .vector(let b) = rhs {
        if a.values.count != b.values.count {
          return a.values.count < b.values.count ? .ascending : .descending
        }
        for i in 0..<a.values.count {
          let cmp = FirestoreCompare.double(a.values[i], b.values[i])
          if cmp != .same { return cmp }
        }
        return .same
      }
    case .map(let a):
      if case .map(let b) = rhs {
        let aKeys = a.keys.sorted()
        let bKeys = b.keys.sorted()
        let count = min(aKeys.count, bKeys.count)
        for i in 0..<count {
          let kcmp = FirestoreCompare.utf8(aKeys[i].rawValue, bKeys[i].rawValue)
          if kcmp != .same { return kcmp }
          let vcmp = compare(a[aKeys[i]]!, b[bKeys[i]]!)
          if vcmp != .same { return vcmp }
        }
        return aKeys.count < bKeys.count ? .ascending : (aKeys.count > bKeys.count ? .descending : .same)
      }
    }
    return .same
  }
}

public struct ObjectValue: Sendable, Equatable {
  public var fields: [RawUTF8Key: FirestoreValue]

  public init(_ fields: [RawUTF8Key: FirestoreValue] = [:]) {
    self.fields = fields
  }

  public init(stringKeyed: [String: FirestoreValue]) {
    var out: [RawUTF8Key: FirestoreValue] = [:]
    out.reserveCapacity(stringKeyed.count)
    for (k, v) in stringKeyed {
      out[RawUTF8Key(k)] = v
    }
    self.fields = out
  }

  public func value(for fieldPath: FieldPath) -> FirestoreValue? {
    var current: FirestoreValue = .map(fields)
    for segment in fieldPath.segments {
      guard case .map(let dict) = current, let next = dict[RawUTF8Key(segment)] else {
        return nil
      }
      current = next
    }
    return current
  }
}

public struct MutableDocument: Sendable, Equatable {
  public enum State: Int32, Sendable, Equatable {
    case invalid = -1
    case noDocument = 0
    case found = 1
    case unknownDocument = 2
  }

  public enum DocumentSyncState: Sendable, Equatable {
    case synced
    case hasLocalMutations
    case hasCommittedMutations
  }

  public let key: DocumentKey
  public var state: State
  public var version: SnapshotVersion
  public var readTime: SnapshotVersion
  public var data: ObjectValue
  public var syncState: DocumentSyncState

  public init(
    key: DocumentKey,
    state: State,
    version: SnapshotVersion = .zero,
    readTime: SnapshotVersion = .zero,
    data: ObjectValue = ObjectValue(),
    syncState: DocumentSyncState = .synced
  ) {
    self.key = key
    self.state = state
    self.version = version
    self.readTime = readTime
    self.data = data
    self.syncState = syncState
  }

  public var isFoundDocument: Bool { state == .found }
  public var hasLocalMutations: Bool { syncState == .hasLocalMutations }
  public var hasCommittedMutations: Bool { syncState == .hasCommittedMutations }
}

public enum Precondition: Sendable, Equatable {
  case none
  case exists(Bool)
  case updateTime(SnapshotVersion)
}

public enum FieldTransformOperation: Sendable, Equatable {
  case serverTimestamp
  case increment(FirestoreValue)
  case minimum(FirestoreValue)
  case maximum(FirestoreValue)
  case arrayUnion([FirestoreValue])
  case arrayRemove([FirestoreValue])
}

public struct FieldTransform: Sendable, Equatable {
  public let fieldPath: FieldPath
  public let operation: FieldTransformOperation

  public init(fieldPath: FieldPath, operation: FieldTransformOperation) {
    self.fieldPath = fieldPath
    self.operation = operation
  }
}

public enum Mutation: Sendable, Equatable {
  case set(key: DocumentKey, data: ObjectValue, precondition: Precondition, transforms: [FieldTransform])
  case patch(key: DocumentKey, data: ObjectValue, mask: Set<FieldPath>, precondition: Precondition, transforms: [FieldTransform])
  case delete(key: DocumentKey, precondition: Precondition)
  case verify(key: DocumentKey, precondition: Precondition)

  public var key: DocumentKey {
    switch self {
    case .set(let key, _, _, _),
      .patch(let key, _, _, _, _),
      .delete(let key, _),
      .verify(let key, _):
      return key
    }
  }

  public var precondition: Precondition {
    switch self {
    case .set(_, _, let p, _),
      .patch(_, _, _, let p, _),
      .delete(_, let p),
      .verify(_, let p):
      return p
    }
  }
}

public struct MutationResult: Sendable, Equatable {
  public let version: SnapshotVersion
  public let transformResults: [FirestoreValue?]

  public init(version: SnapshotVersion, transformResults: [FirestoreValue?] = []) {
    self.version = version
    self.transformResults = transformResults
  }
}

public enum FilterOperator: String, Sendable, Equatable {
  case lessThan = "<"
  case lessThanOrEqual = "<="
  case equal = "=="
  case notEqual = "!="
  case greaterThan = ">"
  case greaterThanOrEqual = ">="
  case arrayContains = "array-contains"
  case `in` = "in"
  case arrayContainsAny = "array-contains-any"
  case notIn = "not-in"
}

public indirect enum Filter: Sendable, Equatable {
  case field(FieldPath, FilterOperator, FirestoreValue)
  case and([Filter])
  case or([Filter])
}

public struct OrderBy: Sendable, Equatable {
  public enum Direction: String, Sendable, Equatable {
    case ascending = "asc"
    case descending = "desc"
  }

  public let field: FieldPath
  public let direction: Direction

  public init(field: FieldPath, direction: Direction = .ascending) {
    self.field = field
    self.direction = direction
  }
}

public struct Bound: Sendable, Equatable {
  public let position: [FirestoreValue]
  public let inclusive: Bool

  public init(position: [FirestoreValue], inclusive: Bool) {
    self.position = position
    self.inclusive = inclusive
  }
}

public struct Query: Sendable, Equatable {
  public enum LimitType: String, Sendable, Equatable {
    case first
    case last
  }

  public let path: ResourcePath
  public let collectionGroup: String?
  public let filters: [Filter]
  public let orderBy: [OrderBy]
  public let limit: Int?
  public let limitType: LimitType
  public let startAt: Bound?
  public let endAt: Bound?

  public init(
    path: ResourcePath = ResourcePath([]),
    collectionGroup: String? = nil,
    filters: [Filter] = [],
    orderBy: [OrderBy] = [],
    limit: Int? = nil,
    limitType: LimitType = .first,
    startAt: Bound? = nil,
    endAt: Bound? = nil
  ) {
    self.path = path
    self.collectionGroup = collectionGroup
    self.filters = filters
    self.orderBy = orderBy
    self.limit = limit
    self.limitType = limitType
    self.startAt = startAt
    self.endAt = endAt
  }
}

public struct DocumentChange: Sendable, Equatable {
  public enum ChangeType: String, Sendable, Equatable {
    case added
    case removed
    case modified
    case metadata
  }

  public let type: ChangeType
  public let document: MutableDocument
  public let oldIndex: Int?
  public let newIndex: Int?

  public init(type: ChangeType, document: MutableDocument, oldIndex: Int?, newIndex: Int?) {
    self.type = type
    self.document = document
    self.oldIndex = oldIndex
    self.newIndex = newIndex
  }
}
