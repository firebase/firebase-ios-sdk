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
    path = ResourcePath(canonical: canonical)
  }

  /// Returns `true` when `path` has a non-empty even number of segments (`collection/doc/...`).
  public static func isDocumentKey(_ path: ResourcePath) -> Bool {
    !path.segments.isEmpty && path.segments.count % 2 == 0
  }

  /// Validating parser matching `DocumentKey::FromPathString`, rejecting empty paths,
  /// `"//"` empty segments, and odd-length collection paths.
  public static func parse(_ canonical: String) throws -> DocumentKey {
    let path = try ResourcePath.parse(canonical)
    guard isDocumentKey(path) else {
      throw PathError.invalidResourcePath(
        "Invalid document key (\(canonical)). Path must have a non-empty even number of segments."
      )
    }
    return DocumentKey(path: path)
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
