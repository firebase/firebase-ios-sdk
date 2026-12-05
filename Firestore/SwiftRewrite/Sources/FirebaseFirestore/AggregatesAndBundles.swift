import FirestoreCore
import Foundation

// MARK: - AggregateField / AggregateQuery / AggregateQuerySnapshot

@objc(FIRAggregateField)
public final class AggregateField: NSObject, @unchecked Sendable {
  enum Kind: Hashable, Sendable {
    case count
    case sum(FirestoreCore.FieldPath)
    case average(FirestoreCore.FieldPath)
  }

  let kind: Kind

  init(_ kind: Kind) {
    self.kind = kind
    super.init()
  }

  @objc(aggregateFieldForCount)
  public class func count() -> AggregateField {
    AggregateField(.count)
  }

  @objc(aggregateFieldForSumOfField:)
  public class func sum(_ field: String) -> AggregateField {
    let fp = (try? UserDataConverter.parseDottedFieldPath(field)) ?? FirestoreCore.FieldPath(dotted: field)
    return AggregateField(.sum(fp))
  }

  @objc(aggregateFieldForSumOfFieldPath:)
  public class func sum(_ fieldPath: FieldPath) -> AggregateField {
    AggregateField(.sum(fieldPath.corePath))
  }

  @objc(aggregateFieldForAverageOfField:)
  public class func average(_ field: String) -> AggregateField {
    let fp = (try? UserDataConverter.parseDottedFieldPath(field)) ?? FirestoreCore.FieldPath(dotted: field)
    return AggregateField(.average(fp))
  }

  @objc(aggregateFieldForAverageOfFieldPath:)
  public class func average(_ fieldPath: FieldPath) -> AggregateField {
    AggregateField(.average(fieldPath.corePath))
  }

  var displayLabel: String {
    switch kind {
    case .count:
      return "count()"
    case .sum(let fp):
      return "sum(\(fp.serverFormatString))"
    case .average(let fp):
      return "avg(\(fp.serverFormatString))"
    }
  }

  func toCoreField(alias: String) -> FirestoreCore.AggregateField {
    switch kind {
    case .count:
      return .count(alias: alias)
    case .sum(let fp):
      return .sum(field: fp, alias: alias)
    case .average(let fp):
      return .average(field: fp, alias: alias)
    }
  }

  public override func isEqual(_ object: Any?) -> Bool {
    guard let other = object as? AggregateField else { return false }
    return kind == other.kind
  }

  public override var hash: Int {
    kind.hashValue
  }
}

@objc(FIRAggregateQuery)
public final class AggregateQuery: NSObject, @unchecked Sendable {
  @objc public let query: Query
  let aggregateFields: [AggregateField]

  init(query: Query, aggregateFields: [AggregateField]) {
    self.query = query
    self.aggregateFields = aggregateFields
    super.init()
  }

  public func getAggregation(source: AggregateSource) async throws -> AggregateQuerySnapshot {
    try await aggregation(source: source)
  }

  public func aggregation(source: AggregateSource = .server) async throws -> AggregateQuerySnapshot {
    let engine = try query.firestore.ensureEngine()
    var coreFields: [FirestoreCore.AggregateField] = []
    var aliasByKind: [AggregateField.Kind: String] = [:]
    for (idx, field) in aggregateFields.enumerated() {
      let alias = "field_\(idx)"
      aliasByKind[field.kind] = alias
      coreFields.append(field.toCoreField(alias: alias))
    }
    do {
      let coreSnap = try await engine.runAggregationQuery(
        query.coreQuery,
        aggregates: coreFields
      )
      return AggregateQuerySnapshot(
        query: self,
        coreSnapshot: coreSnap,
        aliasByKind: aliasByKind
      )
    } catch {
      throw FirestoreErrorMapper.map(error)
    }
  }

  @objc(aggregationWithSource:completion:)
  public func aggregation(
    source: AggregateSource,
    completion: @escaping (AggregateQuerySnapshot?, Error?) -> Void
  ) {
    let selfRef = self
    let completionBox = AnySendableBox(value: completion)
    query.firestore.enqueueOperation {
      let done = completionBox.value as! (AggregateQuerySnapshot?, Error?) -> Void
      do {
        let snap = try await selfRef.aggregation(source: source)
        done(snap, nil)
      } catch {
        done(nil, error)
      }
    }
  }

  public override func isEqual(_ object: Any?) -> Bool {
    guard let other = object as? AggregateQuery else { return false }
    return query.isEqual(other.query) && aggregateFields == other.aggregateFields
  }

  public override var hash: Int {
    var hasher = Hasher()
    hasher.combine(query.hash)
    for field in aggregateFields {
      hasher.combine(field.kind)
    }
    return hasher.finalize()
  }
}

@objc(FIRAggregateQuerySnapshot)
public final class AggregateQuerySnapshot: NSObject, @unchecked Sendable {
  @objc public let query: AggregateQuery
  private let coreSnapshot: FirestoreCore.AggregateQuerySnapshot
  private let aliasByKind: [AggregateField.Kind: String]

  init(
    query: AggregateQuery,
    coreSnapshot: FirestoreCore.AggregateQuerySnapshot,
    aliasByKind: [AggregateField.Kind: String]
  ) {
    self.query = query
    self.coreSnapshot = coreSnapshot
    self.aliasByKind = aliasByKind
    super.init()
  }

  @objc public var count: NSNumber {
    guard let alias = aliasByKind[.count] else {
      NSException(
        name: NSExceptionName(rawValue: "FIRInvalidArgumentException"),
        reason: "'count()' was not requested in the aggregation query.",
        userInfo: nil
      ).raise()
      return NSNumber(value: 0)
    }
    if case .integer(let n) = coreSnapshot.results[alias] {
      return NSNumber(value: n)
    }
    return NSNumber(value: 0)
  }

  @objc(valueForAggregateField:)
  public func get(_ aggregateField: AggregateField) -> Any {
    guard let alias = aliasByKind[aggregateField.kind] else {
      NSException(
        name: NSExceptionName(rawValue: "FIRInvalidArgumentException"),
        reason: "'\(aggregateField.displayLabel)' was not requested in the aggregation query.",
        userInfo: nil
      ).raise()
      return NSNull()
    }
    guard let raw = coreSnapshot.results[alias] else {
      return NSNull()
    }
    return UserDataConverter.toSwiftValue(raw, firestore: query.query.firestore)
  }

  public func value(forField aggregateField: AggregateField) -> Any {
    get(aggregateField)
  }

  public override func isEqual(_ object: Any?) -> Bool {
    guard let other = object as? AggregateQuerySnapshot else { return false }
    return query.isEqual(other.query) && coreSnapshot == other.coreSnapshot
  }

  public override var hash: Int {
    var hasher = Hasher()
    hasher.combine(query.hash)
    for key in coreSnapshot.results.keys.sorted() {
      hasher.combine(key)
      hasher.combine(String(describing: coreSnapshot.results[key]))
    }
    return hasher.finalize()
  }
}

// MARK: - LoadBundleTaskProgress

@objc(FIRLoadBundleTaskProgress)
public final class LoadBundleTaskProgress: NSObject, @unchecked Sendable {
  @objc public let documentsLoaded: Int
  @objc public let totalDocuments: Int
  @objc public let bytesLoaded: Int
  @objc public let totalBytes: Int
  @objc public let state: LoadBundleTaskState

  init(_ core: FirestoreCore.LoadBundleTaskProgress) {
    self.documentsLoaded = Int(core.documentsLoaded)
    self.totalDocuments = Int(core.totalDocuments)
    self.bytesLoaded = Int(core.bytesLoaded)
    self.totalBytes = Int(core.totalBytes)
    switch core.state {
    case .error: self.state = .error
    case .inProgress: self.state = .inProgress
    case .success: self.state = .success
    }
    super.init()
  }
}
