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
//   Swift-native optimization: conservative wire-level pre-filter for cold SQLite collection scans.
//   Evaluates top-level conjunctive field filters directly against raw `MaybeDocument` protobuf
//   bytes using `UnsafeProtobufReader` so non-matching rows are rejected with zero full-document
//   allocation while matching rows still pass through full decode and `Query.matches`.

import Foundation

/// Conservative wire-level pre-filter extracted from top-level conjunctive query filters.
///
/// Safety invariant (one-sided soundness):
/// - Returning `false` guarantees `Query.matches(doc)` is `false` (for live documents with no
///   active local overlay).
/// - Returning `true` allows the row to proceed to full decode and exact `Query.matches(doc)`.
public struct WireFieldPredicate: Sendable {
  /// Single top-level field filter predicate compiled for raw UTF-8 wire matching.
  public struct Condition: Sendable {
    /// UTF-8 bytes of the target top-level field name.
    public let keyUTF8: [UInt8]
    /// Filter operator evaluated against the decoded field value.
    public let op: FilterOperator
    /// Right-hand comparison value for `op`.
    public let rhs: FirestoreValue

    /// Creates a wire predicate condition for `fieldName`, `op`, and `rhs`.
    public init(fieldName: String, op: FilterOperator, rhs: FirestoreValue) {
      keyUTF8 = Array(fieldName.utf8)
      self.op = op
      self.rhs = rhs
    }
  }

  /// Conjunctive list of field conditions that must all match a candidate document.
  public let conditions: [Condition]

  /// Creates a wire predicate evaluating all `conditions` conjunctively.
  public init(conditions: [Condition]) {
    self.conditions = conditions
  }

  /// Extracts all top-level conjunctive single-segment field filters from `query`.
  /// Returns `nil` when no top-level filter can be safely pre-filtered (for example, queries
  /// with no filters, only `__name__` filters, nested field paths, or top-level `OR` filters).
  public static func extract(from query: Query) -> WireFieldPredicate? {
    guard !query.filters.isEmpty else { return nil }
    var extracted: [Condition] = []
    func collect(_ filter: Filter) {
      switch filter {
      case let .field(fieldPath, op, rhs):
        if fieldPath.segments.count == 1 && !fieldPath.isKeyFieldPath {
          extracted.append(Condition(fieldName: fieldPath.segments[0], op: op, rhs: rhs))
        }
      case let .and(sub):
        for child in sub {
          collect(child)
        }
      case .or:
        // Conservative: skip OR branches so we never reject a row matching another branch.
        break
      }
    }
    for f in query.filters {
      collect(f)
    }
    return extracted.isEmpty ? nil : WireFieldPredicate(conditions: extracted)
  }

  /// Evaluates the predicate directly on a raw `remote_documents.contents` `MaybeDocument` BLOB.
  /// Returns `false` only when guaranteed to fail `query.matches`; returns `true` on match or
  /// on any malformed/unexpected wire state so the full decoder handles errors identically.
  // SAFETY: `maybeDocumentBytes` is a caller-borrowed byte buffer valid for this synchronous call.
  public func mightMatch(maybeDocumentBytes: UnsafeBufferPointer<UInt8>,
                         serializer: FirestoreSerializer) -> Bool {
    var scratch: [UInt8] = []
    return mightMatch(
      maybeDocumentBytes: maybeDocumentBytes,
      serializer: serializer,
      scratch: &scratch
    )
  }

  /// Evaluates the predicate on raw `MaybeDocument` bytes while reusing caller-provided `scratch`
  /// storage for any LZ4 decompression.
  // SAFETY: `maybeDocumentBytes` is a caller-borrowed byte buffer valid for this synchronous call.
  public func mightMatch(maybeDocumentBytes: UnsafeBufferPointer<UInt8>,
                         serializer: FirestoreSerializer,
                         scratch: inout [UInt8]) -> Bool {
    evaluateWithScratch(
      maybeDocumentBytes: maybeDocumentBytes,
      serializer: serializer,
      scratch: &scratch
    ).matches
  }

  /// Evaluates the predicate and also reports whether `scratch` now holds the validly
  /// decompressed uncompressed bytes so callers can avoid decompressing matched rows twice.
  // SAFETY: `maybeDocumentBytes` is a caller-borrowed byte buffer valid for this synchronous call.
  func evaluateWithScratch(maybeDocumentBytes: UnsafeBufferPointer<UInt8>,
                           serializer: FirestoreSerializer,
                           scratch: inout [UInt8]) -> (matches: Bool, usedScratch: Bool) {
    guard !conditions.isEmpty else { return (true, false) }
    do {
      if try LocalBlobCompression.decompressIfNeeded(maybeDocumentBytes, into: &scratch) {
        let matched = scratch.withUnsafeBufferPointer { buf in
          mightMatchUncompressed(buf, serializer: serializer)
        }
        return (matched, true)
      }
      return (mightMatchUncompressed(maybeDocumentBytes, serializer: serializer), false)
    } catch {
      return (true, false)
    }
  }

  // SAFETY: `maybeDocumentBytes` is a caller-borrowed byte buffer valid for this synchronous call.
  private func mightMatchUncompressed(_ maybeDocumentBytes: UnsafeBufferPointer<UInt8>,
                                      serializer: FirestoreSerializer) -> Bool {
    do {
      var outer = UnsafeProtobufReader(maybeDocumentBytes)
      var docReader: UnsafeProtobufReader? = nil
      while let (fn, wt) = try outer.nextTag() {
        if fn == LocalSerializer.maybeDocumentDocumentFieldNumber {
          try outer.expectWireType(wt, .lengthDelimited)
          docReader = try outer.readSubmessage()
        } else {
          try outer.skip(wireType: wt)
        }
      }
      guard var doc = docReader else {
        // Document payload has no embedded Document message -> all top-level fields are missing.
        return false
      }

      // Single-condition fast path avoids allocating a `[FirestoreValue?]` array.
      if conditions.count == 1 {
        let cond = conditions[0]
        var matchedValue: FirestoreValue? = nil
        try scanDocumentFields(&doc, serializer: serializer) { keySlice, entryReader in
          if bytesEqual(keySlice, cond.keyUTF8) {
            matchedValue = try readEntryValue(from: &entryReader, serializer: serializer)
          }
        }
        guard let val = matchedValue else { return false }
        return Filter.matchesFieldValue(val, op: cond.op, rhs: cond.rhs)
      }

      var matchedValues = [FirestoreValue?](repeating: nil, count: conditions.count)
      try scanDocumentFields(&doc, serializer: serializer) { keySlice, entryReader in
        var decodedForThisKey: FirestoreValue? = nil
        var didDecode = false
        for idx in 0 ..< conditions.count {
          if bytesEqual(keySlice, conditions[idx].keyUTF8) {
            if !didDecode {
              decodedForThisKey = try readEntryValue(from: &entryReader, serializer: serializer)
              didDecode = true
            }
            matchedValues[idx] = decodedForThisKey
          }
        }
      }
      for idx in 0 ..< conditions.count {
        guard let val = matchedValues[idx] else { return false }
        if !Filter.matchesFieldValue(val, op: conditions[idx].op, rhs: conditions[idx].rhs) {
          return false
        }
      }
      return true
    } catch {
      // Conservative fallback: let the full decoder handle malformed bytes identically.
      return true
    }
  }

  // SAFETY: `onEntry` receives a slice pointing into `doc`'s backing buffer valid during the
  // callback.
  private func scanDocumentFields(_ doc: inout UnsafeProtobufReader,
                                  serializer: FirestoreSerializer,
                                  onEntry: (UnsafeBufferPointer<UInt8>,
                                            inout UnsafeProtobufReader) throws -> Void) throws {
    while let (fn, wt) = try doc.nextTag() {
      if fn == 2 {
        try doc.expectWireType(wt, .lengthDelimited)
        var entry = try doc.readSubmessage()
        // SAFETY: Empty buffer pointer (count 0) represents proto3's default empty-string key `""`
        // when field 1 is omitted on the wire.
        var keySlice = UnsafeBufferPointer<UInt8>(start: nil, count: 0)
        // Map entry layout: field 1 = key (string), field 2 = value (Value).
        // Save a copy of the entry reader from its start in case field 2 precedes field 1,
        // and scan all tags so proto3 last-occurrence-wins semantics apply to repeated field 1.
        let entryStart = entry
        while let (efn, ewt) = try entry.nextTag() {
          if efn == 1 {
            try entry.expectWireType(ewt, .lengthDelimited)
            keySlice = try entry.readLengthDelimitedSlice()
          } else {
            try entry.skip(wireType: ewt)
          }
        }
        var valueReader = entryStart
        try onEntry(keySlice, &valueReader)
      } else {
        try doc.skip(wireType: wt)
      }
    }
  }

  private func readEntryValue(from entry: inout UnsafeProtobufReader,
                              serializer: FirestoreSerializer) throws -> FirestoreValue {
    var value: FirestoreValue? = nil
    while let (fn, wt) = try entry.nextTag() {
      if fn == 2 {
        try entry.expectWireType(wt, .lengthDelimited)
        var valSub = try entry.readSubmessage()
        value = try serializer.readValue(from: &valSub)
      } else {
        try entry.skip(wireType: wt)
      }
    }
    guard let value else {
      throw SerializerError.invalidProto("Map entry missing required value")
    }
    return value
  }

  // SAFETY: `slice` is a valid byte span for this comparison and `memcmp` bounds length to
  // `slice.count`.
  @inline(__always)
  private func bytesEqual(_ slice: UnsafeBufferPointer<UInt8>, _ target: [UInt8]) -> Bool {
    guard slice.count == target.count else { return false }
    if slice.isEmpty { return true }
    guard let sPtr = slice.baseAddress else { return false }
    return target.withUnsafeBufferPointer { tBuf in
      guard let tPtr = tBuf.baseAddress else { return false }
      return memcmp(sPtr, tPtr, slice.count) == 0
    }
  }
}
