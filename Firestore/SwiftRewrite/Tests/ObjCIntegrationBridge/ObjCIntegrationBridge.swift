@testable import FirebaseFirestore
import FirestoreCore
import Foundation

@_cdecl("FSTCreateSwiftTestFirestore")
public func _fstCreateSwiftTestFirestore(
  _ projectID: UnsafePointer<CChar>,
  _ databaseID: UnsafePointer<CChar>,
  _ host: UnsafePointer<CChar>,
  _ sslEnabled: Bool,
  _ persistenceDir: UnsafePointer<CChar>
) -> Firestore {
  let settings = FirestoreSettings()
  settings.host = String(cString: host)
  settings.isSSLEnabled = sslEnabled
  settings.persistenceDirectoryURL = URL(fileURLWithPath: String(cString: persistenceDir), isDirectory: true)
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
public func _fstBloomFilterMightContain(
  _ bitmap: NSData,
  _ padding: Int32,
  _ hashCount: Int32,
  _ fullDocumentName: UnsafePointer<CChar>
) -> Bool {
  guard let bf = try? BloomFilter(bitmap: bitmap as Data, padding: padding, hashCount: hashCount) else {
    return false
  }
  return bf.mightContain(String(cString: fullDocumentName))
}
