import FirebaseFirestore
import Foundation

@_cdecl("FSTCreateSwiftTestFirestore")
public func _fstCreateSwiftTestFirestore(
  _ projectID: UnsafePointer<CChar>,
  _ databaseID: UnsafePointer<CChar>,
  _ host: UnsafePointer<CChar>,
  _ persistenceDir: UnsafePointer<CChar>
) -> Firestore {
  let settings = FirestoreSettings()
  settings.host = String(cString: host)
  settings.isSSLEnabled = false
  settings.persistenceDirectoryURL = URL(fileURLWithPath: String(cString: persistenceDir), isDirectory: true)
  return Firestore(
    projectID: String(cString: projectID),
    databaseID: String(cString: databaseID),
    settings: settings
  )
}
