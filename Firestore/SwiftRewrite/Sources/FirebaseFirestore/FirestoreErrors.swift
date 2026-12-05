@_exported import FirebaseFirestoreObjCShim
internal import FirestoreCore
internal import FirestoreTransport
@_exported import Foundation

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
  public func makeNSError(description: String) -> NSError {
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
/// `FIRFirestoreErrorCode`, and `kFIRFirestoreCacheSizeUnlimited`.
@objc(FSTFirestoreErrorCodeBridge)
public final class _FirestoreErrorCodeBridge: NSObject {
  @objc public class func okErrorCode() -> FirestoreErrorCode.Code { .OK }
}

enum FirestoreErrorMapper {
  static func map(_ error: any Error) -> NSError {
    if let nsErr = error as NSError?, nsErr.domain == FirestoreErrorDomain {
      return nsErr
    }
    if let status = error as? GRPCStatus {
      return FirestoreErrorCode.Code.from(status.code).makeNSError(description: status.message)
    }
    if let engineErr = error as? EngineError {
      switch engineErr {
      case .invalidArgument(let msg):
        return FirestoreErrorCode.invalidArgument.makeNSError(description: msg)
      case .failedPrecondition(let msg):
        return FirestoreErrorCode.failedPrecondition.makeNSError(description: msg)
      case .aborted(let msg):
        return FirestoreErrorCode.aborted.makeNSError(description: msg)
      case .unimplemented(let msg):
        return FirestoreErrorCode.unimplemented.makeNSError(description: msg)
      }
    }
    if let pathErr = error as? PathError {
      switch pathErr {
      case .invalidResourcePath(let msg), .invalidFieldPath(let msg):
        return FirestoreErrorCode.invalidArgument.makeNSError(description: msg)
      }
    }
    if let bundleErr = error as? BundleError {
      return FirestoreErrorCode.invalidArgument.makeNSError(description: "\(bundleErr)")
    }
    if let transportErr = error as? TransportError {
      switch transportErr {
      case .unimplemented:
        return FirestoreErrorCode.unimplemented.makeNSError(description: "\(transportErr)")
      default:
        return FirestoreErrorCode.unavailable.makeNSError(description: "\(transportErr)")
      }
    }
    return error as NSError
  }
}
