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

public enum Precondition: Sendable, Equatable {
  case none
  case exists(Bool)
  case updateTime(SnapshotVersion)
}

public enum FieldTransformOperation: Sendable, Equatable {
  case serverTimestamp
  case increment(FirestoreValue)
  case minimum(FirestoreValue)
  case maximum(FirestoreValue)
  case arrayUnion([FirestoreValue])
  case arrayRemove([FirestoreValue])
}

public struct FieldTransform: Sendable, Equatable {
  public let fieldPath: FieldPath
  public let operation: FieldTransformOperation

  public init(fieldPath: FieldPath, operation: FieldTransformOperation) {
    self.fieldPath = fieldPath
    self.operation = operation
  }
}

public enum Mutation: Sendable, Equatable {
  case set(
    key: DocumentKey,
    data: ObjectValue,
    precondition: Precondition,
    transforms: [FieldTransform]
  )
  case patch(
    key: DocumentKey,
    data: ObjectValue,
    mask: Set<FieldPath>,
    precondition: Precondition,
    transforms: [FieldTransform]
  )
  case delete(key: DocumentKey, precondition: Precondition)
  case verify(key: DocumentKey, precondition: Precondition)

  public var key: DocumentKey {
    switch self {
    case let .set(key, _, _, _),
         let .patch(key, _, _, _, _),
         let .delete(key, _),
         let .verify(key, _):
      return key
    }
  }

  public var precondition: Precondition {
    switch self {
    case let .set(_, _, p, _),
         let .patch(_, _, _, p, _),
         let .delete(_, p),
         let .verify(_, p):
      return p
    }
  }
}

public struct MutationResult: Sendable, Equatable {
  public let version: SnapshotVersion
  public let transformResults: [FirestoreValue?]

  public init(version: SnapshotVersion, transformResults: [FirestoreValue?] = []) {
    self.version = version
    self.transformResults = transformResults
  }
}

public extension Precondition {
  func isValid(for doc: MutableDocument) -> Bool {
    switch self {
    case .none:
      return true
    case let .exists(expected):
      return expected == doc.isFoundDocument
    case let .updateTime(expectedVer):
      return doc.isFoundDocument && doc.version == expectedVer
    }
  }
}

// MARK: - Mutation Application & Overlay Calculation

public extension Mutation {
  var fieldTransforms: [FieldTransform] {
    switch self {
    case let .set(_, _, _, t), let .patch(_, _, _, _, t):
      return t
    case .delete, .verify:
      return []
    }
  }

  /// Applies this mutation to a local view document, returning the updated set of mutated
  /// field paths (`nil` means the entire document was replaced or deleted).
  @discardableResult
  func applyToLocalView(_ doc: inout MutableDocument,
                        previousMask: Set<FieldPath>?,
                        localWriteTime: Timestamp) -> Set<FieldPath>? {
    Swift.precondition(doc.key == key, "Mutation key mismatch")
    guard precondition.isValid(for: doc) else {
      return previousMask
    }
    switch self {
    case let .set(_, data, _, transforms):
      var nextData = data
      for ft in transforms {
        let prev = doc.isFoundDocument ? doc.data.value(for: ft.fieldPath) : nil
        nextData.set(
          ft.applyToLocalView(previousValue: prev, localWriteTime: localWriteTime),
          at: ft.fieldPath
        )
      }
      doc.state = .found
      doc.data = nextData
      doc.setHasLocalMutations()
      return nil

    case let .patch(_, patchData, mask, _, transforms):
      // Compute transform results against the base document
      // BEFORE applying the patch mask so nested maps overwritten by patchData preserve
      // previousValue.
      let baseData = doc.isFoundDocument ? doc.data : ObjectValue()
      let transformResults: [(FieldPath, FirestoreValue)] = transforms.map { ft in
        let prev = baseData.value(for: ft.fieldPath)
        return (
          ft.fieldPath,
          ft.applyToLocalView(previousValue: prev, localWriteTime: localWriteTime)
        )
      }
      if !doc.isFoundDocument {
        // Patch on a non-existent doc with Precondition.none creates a new found doc if it has
        // transforms/mask.
        doc.state = .found
        doc.data = ObjectValue()
      }
      for fp in mask.sorted() {
        if let val = patchData.value(for: fp) {
          doc.data.set(val, at: fp)
        } else {
          doc.data.delete(at: fp)
        }
      }
      for (fp, val) in transformResults {
        doc.data.set(val, at: fp)
      }
      doc.setHasLocalMutations()
      if let previousMask {
        var merged = previousMask.union(mask)
        for ft in transforms {
          merged.insert(ft.fieldPath)
        }
        return merged
      }
      return nil

    case .delete:
      doc.state = .noDocument
      doc.data = ObjectValue()
      doc.setHasLocalMutations()
      return nil

    case .verify:
      preconditionFailure("VerifyMutation should only be used in transactions.")
    }
  }

  /// Applies this mutation after server acknowledgment (`AcknowledgeBatch`).
  func applyToRemoteDocument(_ doc: inout MutableDocument, result: MutationResult) {
    Swift.precondition(doc.key == key, "Mutation key mismatch")
    switch self {
    case let .set(_, data, _, transforms):
      var nextData = data
      for (idx, ft) in transforms.enumerated() {
        let prev = doc.isFoundDocument ? doc.data.value(for: ft.fieldPath) : nil
        let tr = idx < result.transformResults.count ? result.transformResults[idx] : nil
        nextData.set(
          ft.applyToRemoteDocument(previousValue: prev, transformResult: tr),
          at: ft.fieldPath
        )
      }
      doc.state = .found
      doc.version = result.version
      doc.data = nextData
      doc.syncState = .hasCommittedMutations

    case let .patch(_, patchData, mask, _, transforms):
      if !precondition.isValid(for: doc) {
        doc.state = .unknownDocument
        doc.version = result.version
        doc.data = ObjectValue()
        doc.syncState = .hasCommittedMutations
        return
      }
      // Compute server transform results against the base document
      // BEFORE applying patchData.
      let baseData = doc.isFoundDocument ? doc.data : ObjectValue()
      let transformResults: [(FieldPath, FirestoreValue)] = transforms.enumerated().map { idx, ft in
        let prev = baseData.value(for: ft.fieldPath)
        let tr = idx < result.transformResults.count ? result.transformResults[idx] : nil
        return (ft.fieldPath, ft.applyToRemoteDocument(previousValue: prev, transformResult: tr))
      }
      if !doc.isFoundDocument {
        doc.state = .found
        doc.data = ObjectValue()
      }
      for fp in mask.sorted() {
        if let val = patchData.value(for: fp) {
          doc.data.set(val, at: fp)
        } else {
          doc.data.delete(at: fp)
        }
      }
      for (fp, val) in transformResults {
        doc.data.set(val, at: fp)
      }
      doc.version = result.version
      doc.syncState = .hasCommittedMutations

    case .delete:
      doc.state = .noDocument
      doc.version = result.version
      doc.data = ObjectValue()
      doc.syncState = .hasCommittedMutations

    case .verify:
      preconditionFailure("VerifyMutation should only be used in transactions.")
    }
  }

  /// Calculates the single collapsed overlay mutation for a locally mutated document,
  /// for persisting a local document overlay.
  static func calculateOverlay(document: MutableDocument,
                               mutatedMask: Set<FieldPath>?) -> Mutation? {
    guard document.hasLocalMutations else { return nil }
    if let mutatedMask {
      var patchObj = ObjectValue()
      var maskPaths: Set<FieldPath> = []
      for fp in mutatedMask.sorted() {
        guard !maskPaths.contains(fp) else { continue }
        var path = fp
        var val = document.data.value(for: path)
        // Promote nested field deletion to its immediate parent so empty parent maps created
        // implicitly by earlier mutations survive overlay replay.
        if val == nil, path.segments.count > 1 {
          path = FieldPath(Array(path.segments.dropLast()))
          val = document.data.value(for: path)
        }
        if let val {
          patchObj.set(val, at: path)
        } else {
          patchObj.delete(at: path)
        }
        maskPaths.insert(path)
      }
      return .patch(
        key: document.key,
        data: patchObj,
        mask: maskPaths,
        precondition: .none,
        transforms: []
      )
    } else if document.state == .noDocument {
      return .delete(key: document.key, precondition: .none)
    } else if document.state == .found {
      return .set(key: document.key, data: document.data, precondition: .none, transforms: [])
    }
    return nil
  }
}

// MARK: - FieldTransform Application

public extension FieldTransform {
  func applyToLocalView(previousValue: FirestoreValue?,
                        localWriteTime: Timestamp) -> FirestoreValue {
    switch operation {
    case .serverTimestamp:
      // Recursively unwrap nested server-timestamp sentinel values
      // nested server timestamps so `previousValue` holds the underlying non-sentinel value.
      var unwrappedPrev = previousValue
      while case let .serverTimestamp(_, innerPrev) = unwrappedPrev {
        unwrappedPrev = innerPrev
      }
      return .serverTimestamp(localWriteTime: localWriteTime, previousValue: unwrappedPrev)
    case let .increment(operand):
      return Self.applyIncrement(previous: previousValue, operand: operand)
    case let .minimum(operand):
      return Self.applyMinimum(previous: previousValue, operand: operand)
    case let .maximum(operand):
      return Self.applyMaximum(previous: previousValue, operand: operand)
    case let .arrayUnion(elements):
      var result: [FirestoreValue]
      if case let .array(existing) = previousValue {
        result = existing
      } else {
        result = []
      }
      for elem in elements {
        if !result.contains(where: { $0 == elem }) {
          result.append(elem)
        }
      }
      return .array(result)
    case let .arrayRemove(elements):
      guard case let .array(existing) = previousValue else {
        return .array([])
      }
      return .array(
        existing.filter { item in
          !elements.contains(where: { $0 == item })
        }
      )
    }
  }

  func applyToRemoteDocument(previousValue: FirestoreValue?,
                             transformResult: FirestoreValue?) -> FirestoreValue {
    switch operation {
    case .arrayUnion, .arrayRemove:
      // The server sends null as the transform
      // result for array operations, so we always compute the result locally from previousValue.
      return applyToLocalView(previousValue: previousValue, localWriteTime: .zero)
    case .serverTimestamp:
      return transformResult ?? .null
    case let .increment(operand):
      return transformResult ?? Self.applyIncrement(previous: previousValue, operand: operand)
    case let .minimum(operand):
      return transformResult ?? Self.applyMinimum(previous: previousValue, operand: operand)
    case let .maximum(operand):
      return transformResult ?? Self.applyMaximum(previous: previousValue, operand: operand)
    }
  }
}

private extension FirestoreValue {
  /// Numeric double approximation for local Decimal128 / int32 / int64 / double arithmetic,
  /// matching Firestore C++ `ValueAsDouble`.
  var numericDoubleValue: Double? {
    switch self {
    case let .integer(i): return Double(i)
    case let .double(d): return d
    case .map:
      switch mapType {
      case .int32:
        return int32RawInt64Value.map(Double.init)
      case .decimal128:
        return decimal128Quadruple?.doubleValue
      default:
        return nil
      }
    default:
      return nil
    }
  }
}

extension FieldTransform {
  private static func safeIncrementInt64(_ a: Int64, _ b: Int64) -> Int64 {
    let (sum, overflow) = a.addingReportingOverflow(b)
    return overflow ? (b >= 0 ? Int64.max : Int64.min) : sum
  }

  private static func safeIncrementInt32(_ a: Int32, _ b: Int32) -> Int32 {
    let (sum, overflow) = a.addingReportingOverflow(b)
    return overflow ? (b >= 0 ? Int32.max : Int32.min) : sum
  }

  /// Applies a BSON-aware numeric increment transform to the local document view, matching
  /// Firestore C++ `NumericIncrementTransform::Rep::ApplyToLocalView`.
  private static func applyIncrement(previous: FirestoreValue?,
                                     operand: FirestoreValue) -> FirestoreValue {
    let base: FirestoreValue = if let previous, previous.isNumericValue {
      previous
    } else {
      .integer(0)
    }

    // If either base or operand is Decimal128, compute an IEEE 754 64-bit double
    // approximation locally until server ack restores full 128-bit precision.
    if base.mapType == .decimal128 || operand.mapType == .decimal128 {
      let sum = (base.numericDoubleValue ?? 0.0) + (operand.numericDoubleValue ?? 0.0)
      let sumStr: String
      if sum.isNaN {
        sumStr = "NaN"
      } else if sum.isInfinite {
        sumStr = sum < 0 ? "-Infinity" : "Infinity"
      } else if sum == sum.rounded() && abs(sum) < 9_007_199_254_740_992.0 {
        sumStr = String(Int64(sum))
      } else {
        sumStr = String(sum)
      }
      return .decimal128(sumStr)
    }

    // If either is Double, promote both to Double.
    if case .double = base {
      return .double((base.numericDoubleValue ?? 0.0) + (operand.numericDoubleValue ?? 0.0))
    }
    if case .double = operand {
      return .double((base.numericDoubleValue ?? 0.0) + (operand.numericDoubleValue ?? 0.0))
    }

    // Both are Int32 -> saturating 32-bit signed integer addition.
    if let baseI32 = base.int32Value, let opI32 = operand.int32Value {
      return .int32(safeIncrementInt32(baseI32, opI32))
    }

    // Int64 + Int64, Int32 + Int64, or Int64 + Int32 -> saturating 64-bit signed integer addition.
    let baseI64: Int64 = if case let .integer(v) = base {
      v
    } else {
      base.int32RawInt64Value ?? 0
    }
    let opI64: Int64 = if case let .integer(v) = operand {
      v
    } else {
      operand.int32RawInt64Value ?? 0
    }
    return .integer(safeIncrementInt64(baseI64, opI64))
  }

  /// Applies a BSON-aware numeric minimum transform to the local document view.
  private static func applyMinimum(previous: FirestoreValue?,
                                   operand: FirestoreValue) -> FirestoreValue {
    guard let previous, previous.isNumericValue else {
      return operand
    }
    if previous.isNaNValue { return previous }
    if operand.isNaNValue { return operand }
    if FirestoreValue.compare(operand, previous) == .ascending {
      return operand
    }
    return previous
  }

  /// Applies a BSON-aware numeric maximum transform to the local document view.
  private static func applyMaximum(previous: FirestoreValue?,
                                   operand: FirestoreValue) -> FirestoreValue {
    guard let previous, previous.isNumericValue else {
      return operand
    }
    if previous.isNaNValue { return previous }
    if operand.isNaNValue { return operand }
    if FirestoreValue.compare(operand, previous) == .descending {
      return operand
    }
    return previous
  }
}
