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

/// A single document or projected row returned from executing a `Pipeline`.
public struct PipelineResult: @unchecked Sendable {
  private let coreObject: ObjectValue
  private let firestore: Firestore?
  private let serverTimestampBehavior: ServerTimestampBehavior

  /// The reference of the document, if the query returns the `__name__` field.
  public let ref: DocumentReference?

  /// The ID of the document for which this `PipelineResult` contains data, if available.
  public let id: String?

  /// The time the document was created, if available.
  public let createTime: Timestamp?

  /// The time the document was last updated when the snapshot was generated, if available.
  public let updateTime: Timestamp?

  /// Retrieves all fields in the result as a dictionary.
  public let data: [String: Sendable?]

  init(coreResult: PipelineDocumentResult,
       firestore: Firestore?,
       serverTimestampBehavior: ServerTimestampBehavior = .none) {
    coreObject = coreResult.data
    self.firestore = firestore
    self.serverTimestampBehavior = serverTimestampBehavior

    if let key = coreResult.key {
      ref = firestore.map { DocumentReference(firestore: $0, key: key) }
      id = key.documentID
    } else {
      ref = nil
      id = nil
    }
    createTime = coreResult.createTime.map(toPublicTimestamp)
    updateTime = coreResult.updateTime.map(toPublicTimestamp)

    var convertedData: [String: Sendable?] = [:]
    convertedData.reserveCapacity(coreResult.data.fields.count)
    for (k, v) in coreResult.data.fields {
      let converted = PipelineHelper.convertToSendable(
        v,
        firestore: firestore,
        serverTimestampBehavior: serverTimestampBehavior
      )
      if converted is NSNull {
        convertedData.updateValue(nil, forKey: k.rawValue)
      } else {
        convertedData[k.rawValue] = converted
      }
    }
    data = convertedData
  }

  /// Retrieves the field specified by a dot-separated field path.
  ///
  /// - Parameter fieldName: The field path (e.g., `"foo"` or `"foo.bar"`).
  /// - Returns: The data at the specified field location, or `nil` if absent or null.
  public func get(_ fieldName: String) -> Sendable? {
    let corePath: FirestoreCore.FieldPath
    do {
      corePath = try UserDataConverter.parseDottedFieldPath(fieldName)
    } catch {
      throwInvalidArgument(error.localizedDescription)
    }
    return value(for: corePath)
  }

  /// Retrieves the field specified by `fieldPath`.
  ///
  /// - Parameter fieldPath: The `FieldPath` of the field.
  /// - Returns: The data at the specified field location, or `nil` if absent or null.
  public func get(_ fieldPath: FieldPath) -> Sendable? {
    value(for: fieldPath.corePath)
  }

  /// Retrieves the field specified by `field`.
  ///
  /// - Parameter field: The `Field` reference (preserving any escaped path segments).
  /// - Returns: The data at the specified field location, or `nil` if absent or null.
  public func get(_ field: Field) -> Sendable? {
    value(for: field.corePath)
  }

  private func value(for corePath: FirestoreCore.FieldPath) -> Sendable? {
    guard let raw = coreObject.value(for: corePath) else {
      return nil
    }
    let converted = PipelineHelper.convertToSendable(
      raw,
      firestore: firestore,
      serverTimestampBehavior: serverTimestampBehavior
    )
    return PipelineHelper.convertNullToNil(converted)
  }
}
