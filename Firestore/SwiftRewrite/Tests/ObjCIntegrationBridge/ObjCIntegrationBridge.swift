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

@testable import FirebaseFirestore
import FirestoreCore
import Foundation

@_cdecl("FSTCreateSwiftTestFirestore")
public func _fstCreateSwiftTestFirestore(_ projectID: UnsafePointer<CChar>,
                                         _ databaseID: UnsafePointer<CChar>,
                                         _ host: UnsafePointer<CChar>,
                                         _ sslEnabled: Bool,
                                         _ persistenceDir: UnsafePointer<CChar>) -> Firestore {
  let settings = FirestoreSettings()
  settings.host = String(cString: host)
  settings.isSSLEnabled = sslEnabled
  let dirPath = String(cString: persistenceDir)
  if !dirPath.isEmpty {
    settings.persistenceDirectoryURL = URL(fileURLWithPath: dirPath, isDirectory: true)
  }
  return Firestore(
    projectID: String(cString: projectID),
    databaseID: String(cString: databaseID),
    settings: settings
  )
}

@_cdecl("FSTTriggerSwiftUserChange")
public func _fstTriggerSwiftUserChange(_ firestore: Firestore, _ uid: UnsafePointer<CChar>?) {
  let u = uid.map { String(cString: $0) }
  firestore.handleAuthUserChange(User(uid: u))
}

@_cdecl("FSTIsSwiftFirestoreTerminated")
public func _fstIsSwiftFirestoreTerminated(_ firestore: Firestore) -> Bool {
  firestore.isTerminated
}

@_cdecl("FSTSetSwiftSettingsPersistenceDir")
public func _fstSetSwiftSettingsPersistenceDir(_ settings: FirestoreSettings,
                                               _ persistenceDir: UnsafePointer<CChar>) {
  let dirPath = String(cString: persistenceDir)
  if !dirPath.isEmpty {
    settings.persistenceDirectoryURL = URL(fileURLWithPath: dirPath, isDirectory: true)
  }
}

private func runTimerOperation(_ firestore: Firestore, timerID: Int32) {
  let semaphore = DispatchSemaphore(value: 0)
  Task.detached {
    defer { semaphore.signal() }
    await firestore.drainPendingOperations()
    guard !firestore.isTerminated, let engine = try? firestore.ensureEngine() else {
      return
    }
    switch timerID {
    case 0: // TimerId::All
      try? await engine.runTimer("all")
      _ = try? await engine.backfillIndexes()
    case 1: // TimerId::ListenStreamConnectionBackoff
      try? await engine.runTimer("listen_stream_connection_backoff")
    case 2: // TimerId::ListenStreamIdle
      try? await engine.runTimer("listen_stream_idle")
    case 3: // TimerId::WriteStreamConnectionBackoff
      try? await engine.runTimer("write_stream_connection_backoff")
    case 4: // TimerId::WriteStreamIdle
      try? await engine.runTimer("write_stream_idle")
    case 5: // TimerId::HealthCheckTimeout
      try? await engine.runTimer("health_check_timeout")
    case 6: // TimerId::OnlineStateTimeout
      try? await engine.runTimer("online_state_timeout")
    case 7: // TimerId::GarbageCollection
      _ = try? await engine.triggerLruGC(targetByteSize: engine.cacheSizeBytes)
    case 8: // TimerId::RetryTransaction
      await engine.setSkipTransactionRetryDelays(true)
      try? await engine.runTimer("retry_transaction")
    case 9: // TimerId::IndexBackfill
      _ = try? await engine.backfillIndexes()
    default:
      preconditionFailure("Unhandled Firestore TimerId: \(timerID)")
    }
  }
  _ = semaphore.wait(timeout: .now() + 10.0)
}

@_cdecl("FSTRunScheduledOperationsUntil")
public func _fstRunScheduledOperationsUntil(_ firestore: Firestore, _ timerID: Int32) {
  runTimerOperation(firestore, timerID: timerID)
}

@_cdecl("FSTSkipDelaysForTimerId")
public func _fstSkipDelaysForTimerId(_ firestore: Firestore, _ timerID: Int32) {
  if timerID == 8 || timerID == 0 {
    let semaphore = DispatchSemaphore(value: 0)
    Task.detached {
      defer { semaphore.signal() }
      if !firestore.isTerminated, let engine = try? firestore.ensureEngine() {
        await engine.setSkipTransactionRetryDelays(true)
      }
    }
    _ = semaphore.wait(timeout: .now() + 10.0)
    if timerID == 8 { return }
  }
  runTimerOperation(firestore, timerID: timerID)
}

private final class MismatchCaptureBox: @unchecked Sendable {
  let lock = NSLock()
  var events: [ExistenceFilterMismatchInfo] = []
  var token: UInt64 = 0
}

private final class MismatchCaptureRegistry: @unchecked Sendable {
  static let shared = MismatchCaptureRegistry()
  let lock = NSLock()
  var nextID: UInt64 = 1
  var boxes: [UInt64: MismatchCaptureBox] = [:]
}

@_cdecl("FSTStartCapturingExistenceFilterMismatches")
public func _fstStartCapturingExistenceFilterMismatches() -> UInt64 {
  let box = MismatchCaptureBox()
  box.token = ExistenceFilterTestingHooks.shared.addObserver { info in
    box.lock.lock()
    box.events.append(info)
    box.lock.unlock()
  }
  let reg = MismatchCaptureRegistry.shared
  reg.lock.lock()
  let captureID = reg.nextID
  reg.nextID &+= 1
  reg.boxes[captureID] = box
  reg.lock.unlock()
  return captureID
}

@_cdecl("FSTStopCapturingExistenceFilterMismatches")
public func _fstStopCapturingExistenceFilterMismatches(_ captureID: UInt64) -> NSArray {
  let reg = MismatchCaptureRegistry.shared
  reg.lock.lock()
  let box = reg.boxes.removeValue(forKey: captureID)
  reg.lock.unlock()
  guard let box else { return [] }
  ExistenceFilterTestingHooks.shared.removeObserver(box.token)
  box.lock.lock()
  let events = box.events
  box.lock.unlock()
  let dicts: [NSDictionary] = events.map { ev in
    var d: [String: Any] = [
      "localCacheCount": Int(ev.localCacheCount),
      "existenceFilterCount": Int(ev.existenceFilterCount),
      "projectID": ev.projectID,
      "databaseID": ev.databaseID,
    ]
    if let bf = ev.bloomFilter {
      d["applied"] = ev.bloomFilterApplied
      d["hashCount"] = Int(bf.hashCount)
      d["bitmapLength"] = bf.bitmap.count
      d["padding"] = Int(bf.padding)
      d["bitmap"] = bf.bitmap
    }
    return d as NSDictionary
  }
  return dicts as NSArray
}

@_cdecl("FSTBloomFilterMightContain")
public func _fstBloomFilterMightContain(_ bitmap: NSData,
                                        _ padding: Int32,
                                        _ hashCount: Int32,
                                        _ fullDocumentName: UnsafePointer<CChar>) -> Bool {
  guard let bf = try? BloomFilter(bitmap: bitmap as Data, padding: padding, hashCount: hashCount)
  else {
    return false
  }
  return bf.mightContain(String(cString: fullDocumentName))
}
