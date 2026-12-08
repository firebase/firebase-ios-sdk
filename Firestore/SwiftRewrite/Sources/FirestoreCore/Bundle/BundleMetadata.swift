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

import Foundation

/// Errors thrown while parsing or validating a Firestore bundle payload.
public enum BundleError: Error, Sendable, Equatable {
  case invalidFormat(String)
}

/// Metadata header from the first element of a Firestore bundle.
public struct BundleMetadata: Sendable, Equatable {
  public let bundleID: String
  public let schemaVersion: Int32
  public let createTime: SnapshotVersion
  public let totalDocuments: Int32
  public let totalBytes: Int64

  public init(bundleID: String,
              schemaVersion: Int32,
              createTime: SnapshotVersion,
              totalDocuments: Int32,
              totalBytes: Int64) {
    self.bundleID = bundleID
    self.schemaVersion = schemaVersion
    self.createTime = createTime
    self.totalDocuments = totalDocuments
    self.totalBytes = totalBytes
  }
}

/// Serialized query stored inside a bundle's `NamedQuery`.
public struct BundledQuery: Sendable, Equatable {
  public let target: Target
  public let limitType: Query.LimitType

  public init(target: Target, limitType: Query.LimitType = .first) {
    self.target = target
    self.limitType = limitType
  }

  public func toQuery() -> Query {
    Query(
      path: target.path,
      collectionGroup: target.collectionGroup,
      filters: target.filters,
      orderBy: target.orderBy,
      limit: target.limit,
      limitType: limitType,
      startAt: target.startAt,
      endAt: target.endAt
    )
  }
}

/// Named query definition persisted from a Firestore bundle.
public struct NamedQuery: Sendable, Equatable {
  public let name: String
  public let bundledQuery: BundledQuery
  public let readTime: SnapshotVersion

  public init(name: String, bundledQuery: BundledQuery, readTime: SnapshotVersion) {
    self.name = name
    self.bundledQuery = bundledQuery
    self.readTime = readTime
  }
}

/// Per-document metadata header preceding a bundled document payload.
public struct BundledDocumentMetadata: Sendable, Equatable {
  public let key: DocumentKey
  public let readTime: SnapshotVersion
  public let exists: Bool
  public let queries: [String]

  public init(key: DocumentKey, readTime: SnapshotVersion, exists: Bool, queries: [String] = []) {
    self.key = key
    self.readTime = readTime
    self.exists = exists
    self.queries = queries
  }
}

/// Progress snapshot emitted while loading a Firestore bundle.
public struct LoadBundleTaskProgress: Sendable, Equatable {
  public enum State: Sendable, Equatable {
    case inProgress
    case success
    case error
  }

  public let documentsLoaded: Int32
  public let totalDocuments: Int32
  public let bytesLoaded: Int64
  public let totalBytes: Int64
  public let state: State

  public init(documentsLoaded: Int32,
              totalDocuments: Int32,
              bytesLoaded: Int64,
              totalBytes: Int64,
              state: State) {
    self.documentsLoaded = documentsLoaded
    self.totalDocuments = totalDocuments
    self.bytesLoaded = bytesLoaded
    self.totalBytes = totalBytes
    self.state = state
  }
}

/// Fully parsed and validated Firestore bundle contents.
public struct ParsedBundle: Sendable, Equatable {
  public let metadata: BundleMetadata
  public let namedQueries: [NamedQuery]
  public let documents: [MutableDocument]
  public let matchingKeysByQueryName: [String: Set<DocumentKey>]
}
