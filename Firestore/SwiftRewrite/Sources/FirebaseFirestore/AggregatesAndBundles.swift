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

internal import FirestoreCore
import Foundation

// MARK: - AggregateField / AggregateQuery / AggregateQuerySnapshot

// SAFETY: All stored properties are immutable `let` constants; `NSObject` inheritance prevents
// compiler-synthesized `Sendable`.
/// Represents an aggregation that can be performed by Firestore (`count`, `sum`, or `average`).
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

  /// Creates an `AggregateField` that counts the number of documents in the query result set.
  @objc(aggregateFieldForCount)
  public class func count() -> AggregateField {
    AggregateField(.count)
  }

  /// Creates an `AggregateField` that calculates the sum of the given dot-separated field path.
  @objc(aggregateFieldForSumOfField:)
  public class func sum(_ field: String) -> AggregateField {
    let fp: FirestoreCore.FieldPath
    do {
      fp = try UserDataConverter.parseDottedFieldPath(field)
    } catch {
      throwInvalidArgument(error.localizedDescription)
    }
    return AggregateField(.sum(fp))
  }

  /// Creates an `AggregateField` that calculates the sum of the given `FieldPath`.
  @objc(aggregateFieldForSumOfFieldPath:)
  public class func sum(_ fieldPath: FieldPath) -> AggregateField {
    AggregateField(.sum(fieldPath.corePath))
  }

  /// Creates an `AggregateField` that calculates the average of the given dot-separated field path.
  @objc(aggregateFieldForAverageOfField:)
  public class func average(_ field: String) -> AggregateField {
    let fp: FirestoreCore.FieldPath
    do {
      fp = try UserDataConverter.parseDottedFieldPath(field)
    } catch {
      throwInvalidArgument(error.localizedDescription)
    }
    return AggregateField(.average(fp))
  }

  /// Creates an `AggregateField` that calculates the average of the given `FieldPath`.
  @objc(aggregateFieldForAverageOfFieldPath:)
  public class func average(_ fieldPath: FieldPath) -> AggregateField {
    AggregateField(.average(fieldPath.corePath))
  }

  var displayLabel: String {
    switch kind {
    case .count:
      return "count()"
    case let .sum(fp):
      return "sum(\(fp.serverFormatString))"
    case let .average(fp):
      return "avg(\(fp.serverFormatString))"
    }
  }

  func toCoreField(alias: String) -> FirestoreCore.AggregateField {
    switch kind {
    case .count:
      return .count(alias: alias)
    case let .sum(fp):
      return .sum(field: fp, alias: alias)
    case let .average(fp):
      return .average(field: fp, alias: alias)
    }
  }

  /// Returns whether `object` is an `AggregateField` specifying the same aggregation.
  override public func isEqual(_ object: Any?) -> Bool {
    guard let other = object as? AggregateField else { return false }
    return kind == other.kind
  }

  /// A hash value representing this aggregation kind and field path.
  override public var hash: Int {
    kind.hashValue
  }
}

// SAFETY: Immutable `query` and `aggregateFields`; network execution delegates to the
// actor-isolated `FirestoreEngine`.
/// A query that calculates aggregations over an underlying Firestore `Query`.
@objc(FIRAggregateQuery)
public final class AggregateQuery: NSObject, @unchecked Sendable {
  /// The underlying `Query` whose aggregations are calculated by this object.
  @objc public let query: Query
  let aggregateFields: [AggregateField]

  init(query: Query, aggregateFields: [AggregateField]) {
    self.query = query
    self.aggregateFields = aggregateFields
    super.init()
  }

  /// Executes this aggregate query asynchronously against `source`.
  public func getAggregation(source: AggregateSource) async throws -> AggregateQuerySnapshot {
    await query.firestore.drainPendingOperations()
    return try await runAggregationDirect(source: source)
  }

  func aggregation(source: AggregateSource = .server) async throws
    -> AggregateQuerySnapshot {
    try await getAggregation(source: source)
  }

  private func runAggregationDirect(source: AggregateSource) async throws
    -> AggregateQuerySnapshot {
    _ = source
    do {
      let engine = try query.firestore.ensureEngine()
      var coreFields: [FirestoreCore.AggregateField] = []
      var aliasByKind: [AggregateField.Kind: String] = [:]
      for field in aggregateFields {
        if aliasByKind[field.kind] != nil { continue }
        let alias = "field_\(coreFields.count)"
        aliasByKind[field.kind] = alias
        coreFields.append(field.toCoreField(alias: alias))
      }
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

  /// Executes this aggregate query and passes the result or error to `completion`.
  @objc(aggregationWithSource:completion:)
  public func getAggregation(source: AggregateSource,
                             completion: @escaping (AggregateQuerySnapshot?, Error?) -> Void) {
    query.firestore.verifyNotTerminated()
    let selfRef = self
    let fs = query.firestore
    let completionBox = UncheckedSendableBox(value: completion)
    // Serialize initiation on `operationQueue` so disableNetwork -> getAggregation -> enableNetwork
    // observes the offline state in FIFO order, then run the network RPC off-queue so a stalled
    // server never blocks subsequent local reads or writes.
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
            let snap = try await selfRef.runAggregationDirect(source: source)
            fs.dispatchUserCallback {
              completionBox.value(snap, nil)
            }
          } catch {
            if fs.isTerminated { return }
            let mapped = FirestoreErrorMapper.map(error)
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

  /// Returns whether `object` is an `AggregateQuery` with equal underlying query and fields.
  override public func isEqual(_ object: Any?) -> Bool {
    guard let other = object as? AggregateQuery else { return false }
    return query.isEqual(other.query) && aggregateFields == other.aggregateFields
  }

  /// A hash value derived from the underlying query and requested aggregate fields.
  override public var hash: Int {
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
  /// The `AggregateQuery` that produced this snapshot.
  @objc public let query: AggregateQuery
  private let coreSnapshot: FirestoreCore.AggregateQuerySnapshot
  private let aliasByKind: [AggregateField.Kind: String]

  init(query: AggregateQuery,
       coreSnapshot: FirestoreCore.AggregateQuerySnapshot,
       aliasByKind: [AggregateField.Kind: String]) {
    self.query = query
    self.coreSnapshot = coreSnapshot
    self.aliasByKind = aliasByKind
    super.init()
  }

  /// The number of documents in the result set of the underlying query.
  @objc public var count: NSNumber {
    guard let alias = aliasByKind[.count] else {
      throwInvalidArgument("'count()' was not requested in the aggregation query.")
    }
    if case let .integer(n) = coreSnapshot.results[alias] {
      return NSNumber(value: n)
    }
    return NSNumber(value: 0)
  }

  /// Returns the aggregated value for `aggregateField`.
  @objc(valueForAggregateField:)
  public func get(_ aggregateField: AggregateField) -> Any {
    guard let alias = aliasByKind[aggregateField.kind] else {
      throwInvalidArgument(
        "'\(aggregateField.displayLabel)' was not requested in the aggregation query."
      )
    }
    guard let raw = coreSnapshot.results[alias] else {
      return NSNull()
    }
    return UserDataConverter.toSwiftValue(raw, firestore: query.query.firestore)
  }

  /// Returns the aggregated value for `aggregateField`.
  public func value(forField aggregateField: AggregateField) -> Any {
    get(aggregateField)
  }

  /// Returns whether `object` is an `AggregateQuerySnapshot` with equal query and results.
  override public func isEqual(_ object: Any?) -> Bool {
    guard let other = object as? AggregateQuerySnapshot else { return false }
    return query.isEqual(other.query) && coreSnapshot == other.coreSnapshot
  }

  /// A hash value derived from the query and aggregated values.
  override public var hash: Int {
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

/// Represents the progress of a `LoadBundleTask`.
// SAFETY: All stored properties are immutable `let` value types.
@objc(FIRLoadBundleTaskProgress)
public final class LoadBundleTaskProgress: NSObject, @unchecked Sendable {
  /// Number of documents loaded so far.
  @objc public let documentsLoaded: Int
  /// Total number of documents in the bundle, or 0 if the bundle failed to parse.
  @objc public let totalDocuments: Int
  /// Number of bytes loaded so far.
  @objc public let bytesLoaded: Int
  /// Total number of bytes in the bundle, or 0 if the bundle failed to parse.
  @objc public let totalBytes: Int
  /// Current execution state of the bundle load task.
  @objc public let state: LoadBundleTaskState

  init(_ core: FirestoreCore.LoadBundleTaskProgress) {
    documentsLoaded = Int(core.documentsLoaded)
    totalDocuments = Int(core.totalDocuments)
    bytesLoaded = Int(core.bytesLoaded)
    totalBytes = Int(core.totalBytes)
    switch core.state {
    case .error: state = .error
    case .inProgress: state = .inProgress
    case .success: state = .success
    }
    super.init()
  }

  init(documentsLoaded: Int,
       totalDocuments: Int,
       bytesLoaded: Int,
       totalBytes: Int,
       state: LoadBundleTaskState) {
    self.documentsLoaded = documentsLoaded
    self.totalDocuments = totalDocuments
    self.bytesLoaded = bytesLoaded
    self.totalBytes = totalBytes
    self.state = state
    super.init()
  }

  /// Returns whether `object` is a `LoadBundleTaskProgress` with identical counts and state.
  override public func isEqual(_ object: Any?) -> Bool {
    guard let other = object as? LoadBundleTaskProgress else { return false }
    return documentsLoaded == other.documentsLoaded
      && totalDocuments == other.totalDocuments
      && bytesLoaded == other.bytesLoaded
      && totalBytes == other.totalBytes
      && state == other.state
  }

  /// A hash value combining all progress counters and state.
  override public var hash: Int {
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
  // SAFETY: `cancelled` is mutated and read exclusively under the owning `LoadBundleTask.lock`.
  private final class ObserverRecord: @unchecked Sendable {
    let handle: LoadBundleObserverHandle
    let box: UncheckedSendableBox<(LoadBundleTaskProgress) -> Void>
    var cancelled = false

    init(handle: LoadBundleObserverHandle,
         box: UncheckedSendableBox<(LoadBundleTaskProgress) -> Void>) {
      self.handle = handle
      self.box = box
    }
  }

  // SAFETY: `cancelled` is mutated and read exclusively under the owning `LoadBundleTask.lock`.
  private final class CompletionRecord: @unchecked Sendable {
    let box: UncheckedSendableBox<(LoadBundleTaskProgress?, Error?) -> Void>
    var cancelled = false

    init(box: UncheckedSendableBox<(LoadBundleTaskProgress?, Error?) -> Void>) {
      self.box = box
    }
  }

  private let callbackQueue: DispatchQueue
  private let lock = NSLock()
  private var nextHandle: LoadBundleObserverHandle = 1
  private var observers: [ObserverRecord] = []
  private var completionRecord: CompletionRecord?
  private var removedHandles: Set<LoadBundleObserverHandle> = []
  private var removedAllThroughHandle: LoadBundleObserverHandle = 0
  private var completionCancelled = false
  private var lastProgress: LoadBundleTaskProgress?
  private var finalProgress: LoadBundleTaskProgress?

  init(firestore: Firestore,
       completion: ((LoadBundleTaskProgress?, Error?) -> Void)? = nil) {
    callbackQueue = firestore.userCallbackQueue
    if let completion {
      completionRecord = CompletionRecord(box: UncheckedSendableBox(value: completion))
    }
    super.init()
  }

  /// Registers an observer to receive progress updates, completion, or error events.
  @discardableResult
  public func addObserver(_ observer: @escaping (LoadBundleTaskProgress) -> Void)
    -> LoadBundleObserverHandle {
    let box = UncheckedSendableBox(value: observer)
    let (handle, record, finished): (
      LoadBundleObserverHandle, ObserverRecord, LoadBundleTaskProgress?
    ) = {
      lock.lock()
      defer { lock.unlock() }
      let h = nextHandle
      nextHandle += 1
      let rec = ObserverRecord(handle: h, box: box)
      if let finalProgress {
        return (h, rec, finalProgress)
      }
      observers.append(rec)
      return (h, rec, nil)
    }()
    if let finished {
      callbackQueue.async {
        guard self.isObserverActive(record) else { return }
        record.box.value(finished)
      }
    }
    return handle
  }

  /// Objective-C bridge for `addObserver(_:)` validating a non-nil observer block.
  @available(swift, obsoleted: 1.0)
  @discardableResult
  @objc(addObserver:)
  public func _objcAddObserver(_ observer: ((LoadBundleTaskProgress) -> Void)?)
    -> LoadBundleObserverHandle {
    guard let observer else {
      throwInvalidArgument("LoadBundleTask observer cannot be nil.")
    }
    return addObserver(observer)
  }

  /// Removes a previously registered observer by its `handle`.
  @objc(removeObserverWithHandle:)
  public func removeObserverWith(handle: LoadBundleObserverHandle) {
    lock.lock()
    removedHandles.insert(handle)
    for idx in observers.indices where observers[idx].handle == handle {
      observers[idx].cancelled = true
      observers.remove(at: idx)
      break
    }
    lock.unlock()
  }

  /// Removes all registered observers, including any completion handler supplied to `loadBundle`.
  @objc(removeAllObservers)
  public func removeAllObservers() {
    lock.lock()
    removedAllThroughHandle = max(removedAllThroughHandle, nextHandle - 1)
    completionCancelled = true
    for rec in observers {
      rec.cancelled = true
    }
    observers.removeAll()
    completionRecord?.cancelled = true
    completionRecord = nil
    lock.unlock()
  }

  func updateProgress(_ progress: LoadBundleTaskProgress) {
    let snapshot: [ObserverRecord] = {
      lock.lock()
      defer { lock.unlock() }
      guard finalProgress == nil else { return [] }
      lastProgress = progress
      return observers
    }()
    guard !snapshot.isEmpty else { return }
    callbackQueue.async {
      for rec in snapshot where self.isObserverActive(rec) {
        rec.box.value(progress)
      }
    }
  }

  func complete(progress: LoadBundleTaskProgress) {
    finish(progress: progress, error: nil)
  }

  @discardableResult
  func fail(error: Error) -> LoadBundleTaskProgress {
    let partial: LoadBundleTaskProgress? = {
      lock.lock()
      defer { lock.unlock() }
      return lastProgress
    }()
    let progress = LoadBundleTaskProgress(
      documentsLoaded: partial?.documentsLoaded ?? 0,
      totalDocuments: partial?.totalDocuments ?? 0,
      bytesLoaded: partial?.bytesLoaded ?? 0,
      totalBytes: partial?.totalBytes ?? 0,
      state: .error
    )
    finish(progress: progress, error: error)
    return progress
  }

  private func finish(progress: LoadBundleTaskProgress, error: Error?) {
    let (snapshot, completion): ([ObserverRecord], CompletionRecord?) = {
      lock.lock()
      defer { lock.unlock() }
      guard finalProgress == nil else { return ([], nil) }
      finalProgress = progress
      lastProgress = progress
      let list = observers
      observers.removeAll()
      let comp = completionRecord
      completionRecord = nil
      return (list, comp)
    }()
    guard !snapshot.isEmpty || completion != nil else { return }
    let errorBox = error.map(UncheckedSendableBox<Error>.init)
    callbackQueue.async {
      for rec in snapshot where self.isObserverActive(rec) {
        rec.box.value(progress)
      }
      if let completion, self.isCompletionActive(completion) {
        completion.box.value(progress, errorBox?.value)
      }
    }
  }

  private func isObserverActive(_ record: ObserverRecord) -> Bool {
    lock.lock()
    defer { lock.unlock() }
    if record.cancelled
      || record.handle <= removedAllThroughHandle
      || removedHandles.contains(record.handle) {
      return false
    }
    return true
  }

  private func isCompletionActive(_ record: CompletionRecord) -> Bool {
    lock.lock()
    defer { lock.unlock() }
    return !record.cancelled && !completionCancelled
  }
}
