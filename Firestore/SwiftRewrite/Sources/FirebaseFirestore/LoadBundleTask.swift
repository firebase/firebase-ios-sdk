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
