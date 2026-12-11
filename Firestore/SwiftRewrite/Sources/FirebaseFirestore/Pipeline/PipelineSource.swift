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

/// A `PipelineSource` is the entry point for building a Firestore pipeline. It allows you to
/// specify the source of the data for the pipeline, which can be a collection, a collection group,
/// a list of documents, literal documents, a `Query`, or the entire database.
public struct PipelineSource: @unchecked Sendable {
  let db: Firestore
  let factory: ([any PipelineStageNode], Firestore) -> Pipeline

  init(db: Firestore, factory: @escaping ([any PipelineStageNode], Firestore) -> Pipeline) {
    self.db = db
    self.factory = factory
  }

  /// Specifies a collection as the data source for the pipeline.
  ///
  /// - Parameters:
  ///   - path: The path to the collection.
  ///   - forceIndex: Optional index hint (currently stubbed pending Firestore Emulator support).
  /// - Returns: A `Pipeline` with the specified collection as its source.
  public func collection(_ path: String, forceIndex: String? = nil) -> Pipeline {
    let collRef = db.collection(path)
    if forceIndex != nil {
      // TODO: Implement forceIndex stage hint once Firestore Emulator supports force_index.
      return factory(
        [
          StubbedStage(
            message: "TODO: PipelineSource.collection(_:forceIndex:) is not yet implemented pending Firestore Emulator support."
          ),
        ],
        db
      )
    }
    return factory([CollectionSource(collection: collRef, db: db)], db)
  }

  /// Specifies a collection as the data source for the pipeline.
  ///
  /// - Parameters:
  ///   - coll: The `CollectionReference` of the collection.
  ///   - forceIndex: Optional index hint (currently stubbed pending Firestore Emulator support).
  /// - Returns: A `Pipeline` with the specified collection as its source.
  public func collection(_ coll: CollectionReference, forceIndex: String? = nil) -> Pipeline {
    if coll.firestore.databaseID != db.databaseID {
      let refDB = coll.firestore.databaseID
      let targetDB = db.databaseID
      throwInvalidArgument(
        "Invalid CollectionReference. The project ID (\"\(refDB.projectID)\") or the database "
          + "(\"\(refDB.databaseID)\") does not match the project ID (\"\(targetDB.projectID)\") "
          + "and database (\"\(targetDB.databaseID)\") of the target database of this Pipeline."
      )
    }
    if forceIndex != nil {
      // TODO: Implement forceIndex stage hint once Firestore Emulator supports force_index.
      return factory(
        [
          StubbedStage(
            message: "TODO: PipelineSource.collection(_:forceIndex:) is not yet implemented pending Firestore Emulator support."
          ),
        ],
        db
      )
    }
    return factory([CollectionSource(collection: coll, db: db)], db)
  }

  /// Specifies a collection group as the data source for the pipeline.
  ///
  /// - Parameters:
  ///   - collectionId: The ID of the collection group.
  ///   - forceIndex: Optional index hint (currently stubbed pending Firestore Emulator support).
  /// - Returns: A `Pipeline` with the specified collection group as its source.
  public func collectionGroup(_ collectionId: String, forceIndex: String? = nil) -> Pipeline {
    if forceIndex != nil {
      // TODO: Implement forceIndex stage hint once Firestore Emulator supports force_index.
      return factory(
        [
          StubbedStage(
            message: "TODO: PipelineSource.collectionGroup(_:forceIndex:) is not yet implemented pending Firestore Emulator support."
          ),
        ],
        db
      )
    }
    return factory([CollectionGroupSource(collectionId: collectionId)], db)
  }

  /// Specifies the entire database as the data source for the pipeline.
  ///
  /// - Returns: A `Pipeline` with the entire database as its source.
  public func database() -> Pipeline {
    factory([DatabaseSource()], db)
  }

  /// Specifies a list of documents as the data source for the pipeline.
  ///
  /// - Parameter docs: An array of `DocumentReference` objects.
  /// - Returns: A `Pipeline` with the specified documents as its source.
  public func documents(_ docs: [DocumentReference]) -> Pipeline {
    factory([DocumentsSource(docs: docs, db: db)], db)
  }

  /// Specifies a list of documents as the data source for the pipeline.
  ///
  /// - Parameter paths: An array of document paths.
  /// - Returns: A `Pipeline` with the specified documents as its source.
  public func documents(_ paths: [String]) -> Pipeline {
    let docs = paths.map { db.document($0) }
    return factory([DocumentsSource(docs: docs, db: db)], db)
  }

  /// Creates a `Pipeline` from an existing `Query`.
  ///
  /// - Parameter query: The `Query` to convert into a pipeline.
  /// - Returns: A `Pipeline` that is equivalent to the given query.
  public func create(from query: Query) -> Pipeline {
    if query.firestore.databaseID != db.databaseID {
      let queryDB = query.firestore.databaseID
      let targetDB = db.databaseID
      throwInvalidArgument(
        "Invalid Query. The project ID (\"\(queryDB.projectID)\") or the database "
          + "(\"\(queryDB.databaseID)\") does not match the project ID "
          + "(\"\(targetDB.projectID)\") and database (\"\(targetDB.databaseID)\") of the "
          + "target database of this Pipeline."
      )
    }
    do {
      let stages = try QueryToPipelineConverter.convert(query.coreQuery, databaseID: db.databaseID)
      return factory([QueryConvertedStages(stages: stages)], db)
    } catch {
      let mapped = FirestoreErrorMapper.map(error)
      let stage = DeferredErrorStage(
        name: "query",
        error: .invalidArgument(mapped.localizedDescription)
      )
      return factory([stage], db)
    }
  }

  /// Specifies an array of in-memory document dictionaries as the data source for the pipeline.
  ///
  /// - Parameter data: An array of dictionaries representing document literals.
  /// - Returns: A `Pipeline` with the specified literal documents as its source.
  public func literals(_ data: [[String: Sendable]]) -> Pipeline {
    factory([LiteralsSource(data: data)], db)
  }

  /// Specifies in-memory document dictionaries as variadic arguments for the pipeline data source.
  ///
  /// - Parameters:
  ///   - document: The first dictionary representing a document literal.
  ///   - additionalDocuments: Optional additional dictionary arguments representing document
  ///     literals.
  /// - Returns: A `Pipeline` with the specified literal documents as its source.
  public func literals(_ document: [String: Sendable],
                       _ additionalDocuments: [String: Sendable]...) -> Pipeline {
    literals([document] + additionalDocuments)
  }
}
