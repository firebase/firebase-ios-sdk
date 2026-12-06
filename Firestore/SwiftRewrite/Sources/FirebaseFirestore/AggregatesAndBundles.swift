internal import FirestoreCore
import Foundation

// MARK: - AggregateField / AggregateQuery / AggregateQuerySnapshot

/// Represents an aggregation that can be performed by Firestore (`count`, `sum`, or `average`).
// SAFETY: All stored properties are immutable `let` constants; `NSObject` inheritance prevents compiler-synthesized `Sendable`.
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

/// A query that calculates aggregations over an underlying Firestore `Query`.
// SAFETY: Immutable `query` and `aggregates` fields; network execution delegates to the actor-isolated `FirestoreEngine`.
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
    let fs = query.firestore
    let completionBox = UncheckedSendableBox(value: completion)
    // Serialize initiation on `operationQueue` (so disableNetwork -> aggregation -> enableNetwork
    // observes the offline state in FIFO order), then run the network RPC off-queue so a stalled
    // server never blocks subsequent local reads/writes.
    fs.enqueueOperation {
      do {
        let engine = try fs.ensureEngine()
        if await !engine.isNetworkEnabled {
          let err = FirestoreErrorCode.unavailable.makeNSError(
            description: "Failed to get aggregate query result because the client is offline."
          )
          fs.dispatchUserCallback {
            completionBox.value(nil, err)
          }
          return
        }
        Task {
          do {
            let snap = try await selfRef.aggregation(source: source)
            fs.dispatchUserCallback {
              completionBox.value(snap, nil)
            }
          } catch {
            if fs.isTerminated { return }
            let mapped = error
            fs.dispatchUserCallback {
              completionBox.value(nil, mapped)
            }
          }
        }
      } catch {
        let mapped = FirestoreErrorMapper.map(error)
        fs.dispatchUserCallback {
          completionBox.value(nil, mapped)
        }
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

/// The results of executing an `AggregateQuery`.
// SAFETY: Immutable `query` and `results` map populated at initialization.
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

// MARK: - LoadBundleTaskProgress & LoadBundleTask

public typealias LoadBundleObserverHandle = Int

/// Represents the progress of a `LoadBundleTask`.
// SAFETY: All stored properties are immutable `let` value types.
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

  init(documentsLoaded: Int, totalDocuments: Int, bytesLoaded: Int, totalBytes: Int, state: LoadBundleTaskState) {
    self.documentsLoaded = documentsLoaded
    self.totalDocuments = totalDocuments
    self.bytesLoaded = bytesLoaded
    self.totalBytes = totalBytes
    self.state = state
    super.init()
  }

  public override func isEqual(_ object: Any?) -> Bool {
    guard let other = object as? LoadBundleTaskProgress else { return false }
    return documentsLoaded == other.documentsLoaded
      && totalDocuments == other.totalDocuments
      && bytesLoaded == other.bytesLoaded
      && totalBytes == other.totalBytes
      && state == other.state
  }

  public override var hash: Int {
    var hasher = Hasher()
    hasher.combine(documentsLoaded)
    hasher.combine(totalDocuments)
    hasher.combine(bytesLoaded)
    hasher.combine(totalBytes)
    hasher.combine(state.rawValue)
    return hasher.finalize()
  }
}

/// Represents the task of loading a Firestore bundle and observing its progress.
// SAFETY: All mutable observer and progress state is synchronized by an internal `NSLock`.
@objc(FIRLoadBundleTask)
public final class LoadBundleTask: NSObject, @unchecked Sendable {
  // SAFETY: `observers`, `nextHandle`, and `finalProgress` are synchronized by `lock`.
  private weak var firestore: Firestore?
  private let lock = NSLock()
  private var nextHandle: LoadBundleObserverHandle = 1
  private var observers: [LoadBundleObserverHandle: UncheckedSendableBox<(LoadBundleTaskProgress) -> Void>] = [:]
  private var finalProgress: LoadBundleTaskProgress?

  init(firestore: Firestore) {
    self.firestore = firestore
    super.init()
  }

  @discardableResult
  @objc(addObserver:)
  public func addObserver(_ observer: @escaping (LoadBundleTaskProgress) -> Void) -> LoadBundleObserverHandle {
    let box = UncheckedSendableBox(value: observer)
    let (handle, finished): (LoadBundleObserverHandle, LoadBundleTaskProgress?) = {
      lock.lock()
      defer { lock.unlock() }
      let h = nextHandle
      nextHandle += 1
      if let finalProgress {
        return (h, finalProgress)
      }
      observers[h] = box
      return (h, nil)
    }()
    if let finished {
      dispatchObserver(box, progress: finished)
    }
    return handle
  }

  @objc(removeObserverWithHandle:)
  public func removeObserverWith(handle: LoadBundleObserverHandle) {
    lock.lock()
    observers.removeValue(forKey: handle)
    lock.unlock()
  }

  @objc(removeAllObservers)
  public func removeAllObservers() {
    lock.lock()
    observers.removeAll()
    lock.unlock()
  }

  func updateProgress(_ progress: LoadBundleTaskProgress) {
    let toNotify: [UncheckedSendableBox<(LoadBundleTaskProgress) -> Void>] = {
      lock.lock()
      defer { lock.unlock() }
      guard finalProgress == nil else { return [] }
      return Array(observers.values)
    }()
    for box in toNotify {
      dispatchObserver(box, progress: progress)
    }
  }

  func complete(progress: LoadBundleTaskProgress) {
    let toNotify: [UncheckedSendableBox<(LoadBundleTaskProgress) -> Void>] = {
      lock.lock()
      defer { lock.unlock() }
      finalProgress = progress
      let list = Array(observers.values)
      observers.removeAll()
      return list
    }()
    for box in toNotify {
      dispatchObserver(box, progress: progress)
    }
  }

  @discardableResult
  func fail() -> LoadBundleTaskProgress {
    let progress = LoadBundleTaskProgress(
      documentsLoaded: 0,
      totalDocuments: 0,
      bytesLoaded: 0,
      totalBytes: 0,
      state: .error
    )
    complete(progress: progress)
    return progress
  }

  private func dispatchObserver(
    _ box: UncheckedSendableBox<(LoadBundleTaskProgress) -> Void>,
    progress: LoadBundleTaskProgress
  ) {
    let invoke: @Sendable () -> Void = {
      box.value(progress)
    }
    if let fs = firestore {
      fs.dispatchUserCallback(invoke)
    } else {
      DispatchQueue.main.async(execute: invoke)
    }
  }
}
