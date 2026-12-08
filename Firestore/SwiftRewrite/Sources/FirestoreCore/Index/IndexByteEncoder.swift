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
//   C++:     Firestore/core/src/index/index_byte_encoder.{h,cc}, directional_index_byte_encoder.h
//   Android: firebase-firestore/.../index/IndexByteEncoder.java, DirectionalIndexByteEncoder.java
//   Web:     packages/firestore/src/index/index_byte_encoder.ts

import Foundation

/// Direction-specific interface for encoding Firestore index values into `OrderedCodeWriter`.
protocol DirectionalIndexByteEncoder: AnyObject {
  func writeBytes(_ val: Data)
  func writeString(_ val: String)
  func writeLong(_ val: Int64)
  func writeDouble(_ val: Double)
  func writeInfinity()
}

/// Implements ascending and descending `DirectionalIndexByteEncoder` views over
/// `OrderedCodeWriter`.
final class IndexByteEncoder {
  private final class AscendingEncoder: DirectionalIndexByteEncoder {
    private let orderedCode: OrderedCodeWriter
    init(_ orderedCode: OrderedCodeWriter) { self.orderedCode = orderedCode }

    func writeBytes(_ val: Data) { orderedCode.writeBytesAscending(val) }
    func writeString(_ val: String) { orderedCode.writeUTF8Ascending(val) }
    func writeLong(_ val: Int64) { orderedCode.writeSignedLongAscending(val) }
    func writeDouble(_ val: Double) { orderedCode.writeDoubleAscending(val) }
    func writeInfinity() { orderedCode.writeInfinityAscending() }
  }

  private final class DescendingEncoder: DirectionalIndexByteEncoder {
    private let orderedCode: OrderedCodeWriter
    init(_ orderedCode: OrderedCodeWriter) { self.orderedCode = orderedCode }

    func writeBytes(_ val: Data) { orderedCode.writeBytesDescending(val) }
    func writeString(_ val: String) { orderedCode.writeUTF8Descending(val) }
    func writeLong(_ val: Int64) { orderedCode.writeSignedLongDescending(val) }
    func writeDouble(_ val: Double) { orderedCode.writeDoubleDescending(val) }
    func writeInfinity() { orderedCode.writeInfinityDescending() }
  }

  private let orderedCode: OrderedCodeWriter
  private let ascending: AscendingEncoder
  private let descending: DescendingEncoder

  init() {
    let writer = OrderedCodeWriter()
    orderedCode = writer
    ascending = AscendingEncoder(writer)
    descending = DescendingEncoder(writer)
  }

  func seed(_ encodedBytes: [UInt8]) {
    orderedCode.seed(encodedBytes)
  }

  func forKind(_ kind: FieldIndexSegment.Kind) -> any DirectionalIndexByteEncoder {
    (kind == .descending) ? descending : ascending
  }

  func forDirection(descending isDescending: Bool) -> any DirectionalIndexByteEncoder {
    isDescending ? descending : ascending
  }

  func encodedBytes() -> [UInt8] {
    orderedCode.encodedBytes()
  }

  func encodedData() -> Data {
    orderedCode.encodedData()
  }

  func reset() {
    orderedCode.reset()
  }

  /// Convenience single-value encoder matching legacy callers.
  static func encode(_ value: FirestoreValue, descending: Bool) -> Data {
    let encoder = IndexByteEncoder()
    FirestoreIndexValueWriter.writeIndexValue(
      value,
      encoder: encoder.forDirection(descending: descending)
    )
    return encoder.encodedData()
  }
}
