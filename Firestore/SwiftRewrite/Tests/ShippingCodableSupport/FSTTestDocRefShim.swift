import FirebaseFirestore

private let sharedCodableTestFirestore = Firestore(projectID: "codable-test-project")

func FSTTestDocRef(_ path: String) -> DocumentReference {
  sharedCodableTestFirestore.document(path)
}
