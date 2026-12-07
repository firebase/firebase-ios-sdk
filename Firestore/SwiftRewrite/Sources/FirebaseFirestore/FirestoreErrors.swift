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

@_exported import FirebaseFirestoreObjCShim
internal import FirestoreCore
internal import FirestoreTransport
import Foundation

@inline(__always)
func throwInvalidArgument(_ reason: String) -> Never {
  NSException(
    name: NSExceptionName(rawValue: "FIRInvalidArgumentException"),
    reason: reason,
    userInfo: nil
  ).raise()
  fatalError(reason)
}

@inline(__always)
func throwIllegalState(_ reason: String) -> Never {
  NSException(
    name: NSExceptionName(rawValue: "FIRIllegalStateException"),
    reason: reason,
    userInfo: nil
  ).raise()
  fatalError(reason)
}

func parseValidatedResourcePath(_ raw: String, kind: String) -> ResourcePath {
  if raw.isEmpty {
    throwInvalidArgument("\(kind) path cannot be empty.")
  }
  if raw.contains("//") {
    throwInvalidArgument("Invalid path (\(raw)). Paths must not contain // in them.")
  }
  do {
    let rp = try ResourcePath.parse(raw)
    if rp.segments.isEmpty {
      throwInvalidArgument("\(kind) path cannot be empty.")
    }
    return rp
  } catch {
    throwInvalidArgument("Invalid path (\(raw)). \(error.localizedDescription)")
  }
}

extension FirestoreErrorCode.Code {
  func makeNSError(description: String) -> NSError {
    NSError(
      domain: FirestoreErrorDomain,
      code: rawValue,
      userInfo: [NSLocalizedDescriptionKey: description]
    )
  }

  static func from(_ statusCode: GRPCStatusCode) -> FirestoreErrorCode.Code {
    FirestoreErrorCode.Code(rawValue: Int(statusCode.rawValue)) ?? .unknown
  }
}

/// Ensures `FirebaseFirestore-Swift.h` emits `@import FirebaseFirestoreObjCShim;` so Objective-C
/// consumers writing `@import FirebaseFirestore;` automatically receive `FIRFirestoreErrorDomain`,
/// `FIRFirestoreErrorCode`, `kFIRFirestoreCacheSizeUnlimited`, and snapshot block typedefs.
@available(swift, obsoleted: 1.0)
@objc(FSTFirestoreErrorCodeBridge)
public final class _FirestoreErrorCodeBridge: NSObject {
  /// Returns `.OK` to anchor `FIRFirestoreErrorCode` in the generated Objective-C header.
  @objc public class func okErrorCode() -> FirestoreErrorCode.Code { .OK }
}

enum FirestoreErrorMapper {
  static func map(_ error: any Error) -> NSError {
    let bridged = error as NSError
    if bridged.domain == FirestoreErrorDomain {
      return bridged
    }
    if let status = error as? GRPCStatus {
      return FirestoreErrorCode.Code.from(status.code).makeNSError(description: status.message)
    }
    if let engineErr = error as? EngineError {
      return mapEngineError(engineErr)
    }
    if let pathErr = error as? PathError {
      switch pathErr {
      case let .invalidResourcePath(msg), let .invalidFieldPath(msg):
        return FirestoreErrorCode.invalidArgument.makeNSError(description: msg)
      }
    }
    if let bundleErr = error as? BundleError {
      switch bundleErr {
      case let .invalidFormat(msg):
        return FirestoreErrorCode.invalidArgument.makeNSError(description: msg)
      }
    }
    if let transportErr = error as? TransportError {
      return mapTransportError(transportErr)
    }
    if let sqliteErr = error as? SQLiteError {
      return mapSQLiteError(sqliteErr)
    }
    if let wireErr = error as? ProtobufWireError {
      return mapProtobufWireError(wireErr)
    }
    if let serializerErr = error as? SerializerError {
      switch serializerErr {
      case let .invalidProto(msg):
        return FirestoreErrorCode.internal.makeNSError(
          description: "Invalid Firestore protocol payload: \(msg)"
        )
      case let .unimplemented(msg):
        return FirestoreErrorCode.unimplemented.makeNSError(description: msg)
      }
    }
    if let bloomErr = error as? BloomFilterError {
      return mapBloomFilterError(bloomErr)
    }
    return bridged
  }

  static func mapFilesystemError(_ error: any Error) -> NSError {
    let bridged = error as NSError
    if bridged.domain == FirestoreErrorDomain {
      return bridged
    }
    if bridged.domain == NSCocoaErrorDomain && bridged.code == NSFileWriteNoPermissionError {
      return FirestoreErrorCode.permissionDenied.makeNSError(
        description: "Failed to modify local persistence files: \(bridged.localizedDescription)"
      )
    }
    if bridged.domain == NSPOSIXErrorDomain && bridged.code == Int(EACCES) {
      return FirestoreErrorCode.permissionDenied.makeNSError(
        description: "Failed to modify local persistence files: \(bridged.localizedDescription)"
      )
    }
    return FirestoreErrorCode.unknown.makeNSError(
      description: "Failed to modify local persistence files: \(bridged.localizedDescription)"
    )
  }

  private static func mapEngineError(_ error: EngineError) -> NSError {
    switch error {
    case let .invalidArgument(msg):
      return FirestoreErrorCode.invalidArgument.makeNSError(description: msg)
    case let .failedPrecondition(msg):
      return FirestoreErrorCode.failedPrecondition.makeNSError(description: msg)
    case let .aborted(msg):
      return FirestoreErrorCode.aborted.makeNSError(description: msg)
    case let .unimplemented(msg):
      return FirestoreErrorCode.unimplemented.makeNSError(description: msg)
    }
  }

  private static func mapTransportError(_ error: TransportError) -> NSError {
    switch error {
    case let .unimplemented(msg):
      return FirestoreErrorCode.unimplemented.makeNSError(description: msg)
    case let .protocolViolation(msg):
      return FirestoreErrorCode.unavailable.makeNSError(
        description: "HTTP/2 transport protocol error: \(msg)"
      )
    case let .headerListTooLarge(limit):
      return FirestoreErrorCode.unavailable.makeNSError(
        description: "Response header list exceeded limit of \(limit) bytes."
      )
    case let .messageTooLarge(size, limit):
      return FirestoreErrorCode.resourceExhausted.makeNSError(
        description: "Message size \(size) bytes exceeded limit of \(limit) bytes."
      )
    case let .tlsFailed(msg):
      return FirestoreErrorCode.unavailable.makeNSError(description: "TLS handshake failed: \(msg)")
    case let .alpnNegotiationFailed(negotiated):
      return FirestoreErrorCode.unavailable.makeNSError(
        description: "HTTP/2 ALPN negotiation failed (negotiated: \(negotiated ?? "none"))."
      )
    case let .connectionClosed(msg):
      return FirestoreErrorCode.unavailable.makeNSError(
        description: msg.isEmpty ? "Network connection was closed." : msg
      )
    }
  }

  private static func mapSQLiteError(_ error: SQLiteError) -> NSError {
    // Primary SQLite result codes (masked via `status & 0xFF` for extended codes):
    // SQLITE_CORRUPT = 11, SQLITE_FULL = 13, SQLITE_NOTADB = 26.
    func codeForSQLiteStatus(_ status: Int32) -> FirestoreErrorCode.Code {
      switch status & 0xFF {
      case 13:
        return .resourceExhausted
      case 11, 26:
        return .dataLoss
      default:
        return .internal
      }
    }
    switch error {
    case let .openFailed(code, msg):
      return codeForSQLiteStatus(code).makeNSError(
        description: "Failed to open local persistence database (SQLite \(code)): \(msg)"
      )
    case let .execFailed(code, msg, _):
      return codeForSQLiteStatus(code).makeNSError(
        description: "Failed to execute local persistence statement (SQLite \(code)): \(msg)"
      )
    case let .prepareFailed(code, msg, _):
      return codeForSQLiteStatus(code).makeNSError(
        description: "Failed to prepare local persistence statement (SQLite \(code)): \(msg)"
      )
    case let .bindFailed(code, msg, _):
      return codeForSQLiteStatus(code).makeNSError(
        description: "Failed to bind local persistence parameter (SQLite \(code)): \(msg)"
      )
    case let .stepFailed(code, msg):
      return codeForSQLiteStatus(code).makeNSError(
        description: "Failed to step local persistence query (SQLite \(code)): \(msg)"
      )
    case let .walNotEnabled(actual):
      return FirestoreErrorCode.internal.makeNSError(
        description: "Local persistence database failed to enable WAL mode (actual: \(actual))."
      )
    case let .invalidEncodedPath(msg):
      return FirestoreErrorCode.dataLoss.makeNSError(
        description: "Corrupted encoded path in local persistence: \(msg)"
      )
    case let .unsupportedSchemaVersion(existing, supported):
      return FirestoreErrorCode.failedPrecondition.makeNSError(
        description: "Local persistence schema version \(existing) is newer than supported "
          + "version \(supported)."
      )
    }
  }

  private static func mapProtobufWireError(_ error: ProtobufWireError) -> NSError {
    let description: String
    switch error {
    case .truncated:
      description = "Truncated protobuf payload."
    case .invalidVarint:
      description = "Invalid protobuf varint encoding."
    case .invalidTag:
      description = "Invalid protobuf field tag."
    case let .invalidWireType(wireType):
      description = "Unsupported protobuf wire type (\(wireType))."
    case .invalidUTF8:
      description = "Invalid UTF-8 string in protobuf payload."
    case let .invalidLength(length):
      description = "Invalid protobuf length prefix (\(length))."
    case .recursionLimitExceeded:
      description = "Protobuf message nesting exceeded maximum recursion depth."
    case .unsupportedGroupWireType:
      description = "Unsupported protobuf group wire type."
    }
    return FirestoreErrorCode.dataLoss.makeNSError(description: description)
  }

  private static func mapBloomFilterError(_ error: BloomFilterError) -> NSError {
    let description: String
    switch error {
    case let .invalidPadding(padding):
      description = "Invalid existence filter Bloom filter padding (\(padding))."
    case let .invalidHashCount(hashCount):
      description = "Invalid existence filter Bloom filter hash count (\(hashCount))."
    case let .invalidEmptyBitmapPadding(padding):
      description = "Invalid padding (\(padding)) for empty existence filter Bloom filter."
    case let .bitmapTooLarge(size):
      description = "Existence filter Bloom filter bitmap size (\(size)) exceeded limit."
    }
    return FirestoreErrorCode.internal.makeNSError(description: description)
  }
}
