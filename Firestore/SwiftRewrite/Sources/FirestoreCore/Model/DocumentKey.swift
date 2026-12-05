// Cross-SDK provenance:
//   C++:     Firestore/core/src/model/document_key.{h,cc}, database_id.{h,cc}
//   Android: firebase-firestore/.../model/DocumentKey.java, DatabaseId.java
//   Web:     packages/firestore/src/model/document_key.ts, database_info.ts
// Swift divergence: value types with raw UTF-8 hashing and ordering via `ResourcePath`.

import Foundation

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
