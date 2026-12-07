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
//   C++:     Firestore/core/src/bundle/bundle_reader.{h,cc}, bundle_loader.{h,cc}
//   Android: firebase-firestore/.../bundle/BundleReader.java, BundleLoader.java
//   Web:     packages/firestore/src/core/bundle_impl.ts
// Swift divergence: single-pass length-prefixed JSON bundle parser slicing `Data` directly
// without duplicating the bundle buffer; REST value/query/timestamp decoders live in
// `Bundle+RESTDecoding.swift`.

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

/// Parses Firestore length-prefixed JSON bundle streams (`<byte_len>{...json...}...`),
/// mirroring `bundle_reader.cc`, `bundle_loader.cc`, and `bundle_serializer.cc`.
public struct BundleReader: Sendable {
  /// Maximum number of ASCII digits permitted in a bundle element length prefix
  /// (matching `kBufferCapacity` / 16-char length prefix cap in `bundle_reader.cc:100-116`).
  private static let maxLengthPrefixDigits = 16

  let serializer: FirestoreSerializer

  public init(databaseID: DatabaseID) {
    serializer = FirestoreSerializer(databaseID: databaseID)
  }

  public func parse(_ data: Data) throws -> ParsedBundle {
    guard let parsed = try parseIncremental(data).parsed else {
      throw BundleError.invalidFormat("Bundle missing required metadata element")
    }
    return parsed
  }

  public func parseIncremental(_ data: Data,
                               shouldSkipMetadata: ((BundleMetadata) throws -> Bool)? = nil,
                               onProgress: ((LoadBundleTaskProgress) -> Void)? = nil) throws -> (
    parsed: ParsedBundle?,
    skippedMetadata: BundleMetadata?
  ) {
    var cursor = data.startIndex
    var state = IncrementalParseState()

    while cursor < data.endIndex {
      let elemData = try readNextElementData(from: data, cursor: &cursor)
      let jsonObject: Any
      do {
        jsonObject = try JSONSerialization.jsonObject(with: elemData)
      } catch {
        throw BundleError.invalidFormat(
          "Invalid bundle element JSON: \(error.localizedDescription)"
        )
      }
      guard let obj = jsonObject as? NSDictionary else {
        throw BundleError.invalidFormat("Bundle element is not a JSON object")
      }
      if let skipped = try applyBundleElement(
        obj,
        data: data,
        cursor: cursor,
        state: &state,
        shouldSkipMetadata: shouldSkipMetadata,
        onProgress: onProgress
      ) {
        return (nil, skipped)
      }
    }

    if state.pendingMeta != nil {
      throw BundleError.invalidFormat(
        "Unexpected end of bundle while expecting document for preceding documentMetadata"
      )
    }
    guard let metadata = state.metadata else {
      throw BundleError.invalidFormat("Bundle missing required metadata element")
    }
    guard state.documentsByKey.count == Int(metadata.totalDocuments) else {
      throw BundleError.invalidFormat(
        "Expected \(metadata.totalDocuments) documents in bundle, found \(state.documentsByKey.count)"
      )
    }
    let orderedDocs = state.documentOrder.compactMap { state.documentsByKey[$0] }
    return (
      ParsedBundle(
        metadata: metadata,
        namedQueries: state.namedQueries,
        documents: orderedDocs,
        matchingKeysByQueryName: state.matchingKeysByQueryName
      ),
      nil
    )
  }

  // MARK: - Incremental Framing & Dispatch Helpers

  private struct IncrementalParseState {
    var metadata: BundleMetadata?
    var metaEndIndex: Data.Index?
    var namedQueries: [NamedQuery] = []
    var pendingMeta: BundledDocumentMetadata?
    var documentOrder: [DocumentKey] = []
    var documentsByKey: [DocumentKey: MutableDocument] = [:]
    var matchingKeysByQueryName: [String: Set<DocumentKey>] = [:]

    @discardableResult
    mutating func storeDocument(_ doc: MutableDocument) -> Bool {
      let isNew = (documentsByKey[doc.key] == nil)
      if isNew {
        documentOrder.append(doc.key)
      }
      documentsByKey[doc.key] = doc
      return isNew
    }
  }

  private func readNextElementData(from data: Data, cursor: inout Data.Index) throws -> Data {
    var digits = 0
    var elemLen = 0
    while cursor < data.endIndex {
      let byte = data[cursor]
      if byte == 0x7B { // '{'
        break
      }
      guard byte >= 0x30 && byte <= 0x39 else {
        throw BundleError.invalidFormat("Malformed bundle element length prefix")
      }
      digits += 1
      guard digits <= Self.maxLengthPrefixDigits else {
        throw BundleError.invalidFormat("Bundle element length prefix exceeds 16 digits")
      }
      let digit = Int(byte - 0x30)
      guard elemLen <= (Int.max - digit) / 10 else {
        throw BundleError.invalidFormat("Bundle element length prefix overflow")
      }
      elemLen = elemLen * 10 + digit
      cursor = data.index(after: cursor)
    }

    guard digits > 0, cursor < data.endIndex, elemLen > 0 else {
      throw BundleError.invalidFormat("Missing or invalid bundle element length prefix")
    }
    let remaining = data.distance(from: cursor, to: data.endIndex)
    guard elemLen <= remaining else {
      throw BundleError.invalidFormat("Bundle element length exceeds remaining bytes")
    }
    let elemEnd = data.index(cursor, offsetBy: elemLen)
    let slice = data[cursor ..< elemEnd]
    cursor = elemEnd
    return slice
  }

  private func applyBundleElement(_ obj: NSDictionary,
                                  data: Data,
                                  cursor: Data.Index,
                                  state: inout IncrementalParseState,
                                  shouldSkipMetadata: ((BundleMetadata) throws -> Bool)?,
                                  onProgress: ((LoadBundleTaskProgress) -> Void)?) throws
    -> BundleMetadata? {
    if let rawMeta = obj["metadata"] {
      guard state.metadata == nil else {
        throw BundleError.invalidFormat("Bundle contains duplicate metadata element")
      }
      guard let metaObj = rawMeta as? NSDictionary else {
        throw BundleError.invalidFormat("Bundle metadata must be a JSON object")
      }
      let meta = try decodeBundleMetadata(metaObj)
      state.metadata = meta
      state.metaEndIndex = cursor
      if try shouldSkipMetadata?(meta) == true {
        return meta
      }
      onProgress?(
        LoadBundleTaskProgress(
          documentsLoaded: 0,
          totalDocuments: meta.totalDocuments,
          bytesLoaded: 0,
          totalBytes: meta.totalBytes,
          state: .inProgress
        )
      )
      return nil
    }

    guard let meta = state.metadata, let metaEnd = state.metaEndIndex else {
      throw BundleError.invalidFormat("First element of bundle must be metadata")
    }

    if let rawNQ = obj["namedQuery"] {
      guard state.pendingMeta == nil else {
        throw BundleError
          .invalidFormat("Expected document element after documentMetadata(exists: true)")
      }
      guard let nqObj = rawNQ as? NSDictionary else {
        throw BundleError.invalidFormat("namedQuery must be a JSON object")
      }
      try state.namedQueries.append(decodeNamedQuery(nqObj))
      return nil
    }

    if let rawDM = obj["documentMetadata"] {
      guard state.pendingMeta == nil else {
        throw BundleError
          .invalidFormat("Expected document element after documentMetadata(exists: true)")
      }
      guard let dmObj = rawDM as? NSDictionary else {
        throw BundleError.invalidFormat("documentMetadata must be a JSON object")
      }
      let dm = try decodeDocumentMetadata(dmObj)
      for qName in dm.queries {
        state.matchingKeysByQueryName[qName, default: []].insert(dm.key)
      }
      if dm.exists {
        state.pendingMeta = dm
      } else {
        let addedNew = state.storeDocument(
          MutableDocument(
            key: dm.key,
            state: .noDocument,
            version: dm.readTime,
            readTime: dm.readTime
          )
        )
        if addedNew {
          emitDocProgress(
            meta: meta,
            metaEnd: metaEnd,
            data: data,
            cursor: cursor,
            state: state,
            onProgress: onProgress
          )
        }
      }
      return nil
    }

    if let rawDoc = obj["document"] {
      guard let pending = state.pendingMeta else {
        throw BundleError
          .invalidFormat("Unexpected bundle document without preceding documentMetadata")
      }
      guard let docObj = rawDoc as? NSDictionary else {
        throw BundleError.invalidFormat("document must be a JSON object")
      }
      state.pendingMeta = nil
      var doc = try decodeRESTDocument(docObj)
      guard doc.key == pending.key else {
        throw BundleError.invalidFormat(
          "Bundle document key \(doc.key) did not match metadata key \(pending.key)"
        )
      }
      doc.readTime = pending.readTime
      if state.storeDocument(doc) {
        emitDocProgress(
          meta: meta,
          metaEnd: metaEnd,
          data: data,
          cursor: cursor,
          state: state,
          onProgress: onProgress
        )
      }
      return nil
    }

    throw BundleError.invalidFormat("Unknown bundle element key")
  }

  private func emitDocProgress(meta: BundleMetadata,
                               metaEnd: Data.Index,
                               data: Data,
                               cursor: Data.Index,
                               state: IncrementalParseState,
                               onProgress: ((LoadBundleTaskProgress) -> Void)?) {
    let loadedBytes = Int64(data.distance(from: metaEnd, to: cursor))
    onProgress?(
      LoadBundleTaskProgress(
        documentsLoaded: Int32(state.documentsByKey.count),
        totalDocuments: meta.totalDocuments,
        bytesLoaded: loadedBytes,
        totalBytes: meta.totalBytes,
        state: .inProgress
      )
    )
  }

  // MARK: - Element Decoders

  private func decodeBundleMetadata(_ dict: NSDictionary) throws -> BundleMetadata {
    guard let id = dict["id"] as? String, !id.isEmpty else {
      throw BundleError.invalidFormat("metadata.id missing")
    }
    guard let rawVer = dict["version"],
          let version = parseStrictInt32(rawVer),
          version >= 0
    else {
      throw BundleError.invalidFormat("metadata.version must be a non-negative integer")
    }
    let createTime = try parseTimestamp(dict["createTime"])
    let totalDocs: Int32
    if let rawTotalDocs = dict["totalDocuments"] {
      guard let td = parseStrictInt32(rawTotalDocs), td >= 0 else {
        throw BundleError.invalidFormat("metadata.totalDocuments must be a non-negative integer")
      }
      totalDocs = td
    } else {
      totalDocs = 0
    }
    let totalBytes: Int64
    if let rawTotalBytes = dict["totalBytes"] {
      guard let tb = parseStrictInt64(rawTotalBytes), tb >= 0 else {
        throw BundleError.invalidFormat("metadata.totalBytes must be a non-negative integer")
      }
      totalBytes = tb
    } else {
      totalBytes = 0
    }
    return BundleMetadata(
      bundleID: id,
      schemaVersion: version,
      createTime: createTime,
      totalDocuments: totalDocs,
      totalBytes: totalBytes
    )
  }

  private func decodeNamedQuery(_ dict: NSDictionary) throws -> NamedQuery {
    guard let name = dict["name"] as? String,
          let bqDict = dict["bundledQuery"] as? NSDictionary
    else {
      throw BundleError.invalidFormat("namedQuery missing name or bundledQuery")
    }
    let readTime = try parseTimestamp(dict["readTime"])
    let bq = try decodeBundledQuery(bqDict)
    return NamedQuery(name: name, bundledQuery: bq, readTime: readTime)
  }

  private func decodeDocumentKey(_ name: String) throws -> DocumentKey {
    do {
      return try serializer.decodeKey(name)
    } catch {
      throw BundleError.invalidFormat("Invalid bundled document name '\(name)': \(error)")
    }
  }

  private func decodeDocumentMetadata(_ dict: NSDictionary) throws -> BundledDocumentMetadata {
    guard let name = dict["name"] as? String else {
      throw BundleError.invalidFormat("documentMetadata.name missing")
    }
    let key = try decodeDocumentKey(name)
    let readTime = try parseTimestamp(dict["readTime"])
    let exists: Bool
    if let rawExists = dict["exists"] {
      guard let b = parseStrictBool(rawExists) else {
        throw BundleError.invalidFormat("documentMetadata.exists must be a boolean")
      }
      exists = b
    } else {
      exists = false
    }
    var queries: [String] = []
    if let rawQueries = dict["queries"] {
      guard let arr = rawQueries as? [Any] else {
        throw BundleError.invalidFormat("documentMetadata.queries must be an array of strings")
      }
      queries.reserveCapacity(arr.count)
      for item in arr {
        guard let qName = item as? String else {
          throw BundleError.invalidFormat("documentMetadata.queries entry must be a string")
        }
        queries.append(qName)
      }
    }
    return BundledDocumentMetadata(key: key, readTime: readTime, exists: exists, queries: queries)
  }

  private func decodeRESTDocument(_ dict: NSDictionary) throws -> MutableDocument {
    guard let name = dict["name"] as? String else {
      throw BundleError.invalidFormat("document.name missing")
    }
    let key = try decodeDocumentKey(name)
    let updateTime = try parseTimestamp(dict["updateTime"])
    var fields: [RawUTF8Key: FirestoreValue] = [:]
    if let rawFieldsObj = dict["fields"] {
      guard let rawFields = rawFieldsObj as? NSDictionary else {
        throw BundleError.invalidFormat("document.fields must be a JSON object")
      }
      for (rawK, rawV) in rawFields {
        guard let ks = rawK as? String, let vd = rawV as? NSDictionary else {
          throw BundleError
            .invalidFormat("document.fields entry must map string key to Value object")
        }
        fields[RawUTF8Key(ks)] = try decodeRESTValue(vd)
      }
    }
    return MutableDocument(
      key: key,
      state: .found,
      version: updateTime,
      readTime: updateTime,
      data: ObjectValue(fields),
      syncState: .synced
    )
  }
}
