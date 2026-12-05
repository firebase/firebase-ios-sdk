import FirestoreCore
import FirestoreTransport
import Foundation

/// Cloud Firestore error domain matching `FIRFirestoreErrorDomain`.
public let FirestoreErrorDomain = "FIRFirestoreErrorDomain"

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

/// Error codes used by Cloud Firestore, matching `FIRFirestoreErrorCode`.
@objc(FIRFirestoreErrorCode)
public enum FirestoreErrorCode: Int, Error, CustomNSError, Sendable, Equatable {
  public typealias Code = FirestoreErrorCode

  case OK = 0
  case cancelled = 1
  case unknown = 2
  case invalidArgument = 3
  case deadlineExceeded = 4
  case notFound = 5
  case alreadyExists = 6
  case permissionDenied = 7
  case resourceExhausted = 8
  case failedPrecondition = 9
  case aborted = 10
  case outOfRange = 11
  case unimplemented = 12
  case `internal` = 13
  case unavailable = 14
  case dataLoss = 15
  case unauthenticated = 16

  public static var errorDomain: String { FirestoreErrorDomain }
  public var errorCode: Int { rawValue }
  public var errorUserInfo: [String: Any] { [:] }

  public static func ~= (lhs: FirestoreErrorCode, rhs: any Error) -> Bool {
    if let code = rhs as? FirestoreErrorCode {
      return code == lhs
    }
    let ns = rhs as NSError
    return ns.domain == FirestoreErrorDomain && ns.code == lhs.rawValue
  }
}

extension FirestoreErrorCode {
  public func makeNSError(description: String) -> NSError {
    NSError(
      domain: FirestoreErrorDomain,
      code: rawValue,
      userInfo: [NSLocalizedDescriptionKey: description]
    )
  }

  static func from(_ statusCode: GRPCStatusCode) -> FirestoreErrorCode {
    FirestoreErrorCode(rawValue: Int(statusCode.rawValue)) ?? .unknown
  }
}

enum FirestoreErrorMapper {
  static func map(_ error: any Error) -> NSError {
    if let nsErr = error as NSError?, nsErr.domain == FirestoreErrorDomain {
      return nsErr
    }
    if let status = error as? GRPCStatus {
      return FirestoreErrorCode.from(status.code).makeNSError(description: status.message)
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
