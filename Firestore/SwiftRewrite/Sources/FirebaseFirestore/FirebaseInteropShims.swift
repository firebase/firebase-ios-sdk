import FirestoreCore
import Foundation

/// Minimal standalone interop shims so the package builds both standalone (zero external
/// dependencies) and inside `firebase-ios-sdk` (`FIREBASE_SWIFT_FIRESTORE=1`) with real
/// `FirebaseCore`, `FirebaseAuthInterop`, and `FirebaseAppCheckInterop`.
public protocol AuthCredentialsProvider: Sendable {
  func token(forceRefresh: Bool) async throws -> String?
}

public protocol AppCheckTokenProvider: Sendable {
  func token(forceRefresh: Bool) async throws -> String?
}

public struct EmptyAuthCredentialsProvider: AuthCredentialsProvider {
  public init() {}
  public func token(forceRefresh: Bool) async throws -> String? { nil }
}

public struct EmptyAppCheckTokenProvider: AppCheckTokenProvider {
  public init() {}
  public func token(forceRefresh: Bool) async throws -> String? { nil }
}

#if canImport(FirebaseCore) && canImport(FirebaseCoreExtension) && canImport(FirebaseAuthInterop) && canImport(FirebaseAppCheckInterop)
import FirebaseAppCheckInterop
import FirebaseAuthInterop
import FirebaseCore
import FirebaseCoreExtension

final class FirebaseAuthTokenAdapter: FirestoreCore.AuthTokenProvider, @unchecked Sendable {
  private let auth: any AuthInterop
  private let lock = NSLock()
  private var forceNextRefresh = false

  init(auth: any AuthInterop) {
    self.auth = auth
  }

  func token(forceRefresh: Bool) async throws -> String? {
    let shouldForce: Bool = {
      lock.lock()
      defer { lock.unlock() }
      let f = forceRefresh || forceNextRefresh
      forceNextRefresh = false
      return f
    }()
    return try await withCheckedThrowingContinuation { cont in
      auth.getToken(forcingRefresh: shouldForce) { token, error in
        if let error {
          cont.resume(throwing: error)
        } else {
          cont.resume(returning: token)
        }
      }
    }
  }

  func invalidateToken() async {
    setForceNextRefresh()
  }

  private func setForceNextRefresh() {
    lock.lock()
    forceNextRefresh = true
    lock.unlock()
  }
}

final class FirebaseAppCheckTokenAdapter: FirestoreCore.AppCheckTokenProvider, @unchecked Sendable {
  private let appCheck: any AppCheckInterop
  private let lock = NSLock()
  private var forceNextRefresh = false

  init(appCheck: any AppCheckInterop) {
    self.appCheck = appCheck
  }

  func token(forceRefresh: Bool) async throws -> String? {
    let shouldForce: Bool = {
      lock.lock()
      defer { lock.unlock() }
      let f = forceRefresh || forceNextRefresh
      forceNextRefresh = false
      return f
    }()
    return try await withCheckedThrowingContinuation { cont in
      appCheck.getToken(forcingRefresh: shouldForce) { result in
        cont.resume(returning: result.token)
      }
    }
  }

  func invalidateToken() async {
    setForceNextRefresh()
  }

  private func setForceNextRefresh() {
    lock.lock()
    forceNextRefresh = true
    lock.unlock()
  }
}

private final class FirestoreInstanceRegistry: @unchecked Sendable {
  static let shared = FirestoreInstanceRegistry()
  private let lock = NSLock()
  private var instances: [String: Firestore] = [:]

  func instance(app: FirebaseApp, database: String) -> Firestore {
    let key = "\(ObjectIdentifier(app))|\(database)"
    lock.lock()
    defer { lock.unlock() }
    if let existing = instances[key], existing._firebaseApp === app {
      return existing
    }
    guard let projectID = app.options.projectID, !projectID.isEmpty else {
      throwInvalidArgument("FIROptions.projectID must be set to a valid project ID.")
    }
    let authProvider = ComponentType<AuthInterop>.instance(for: AuthInterop.self, in: app.container)
      .map { FirebaseAuthTokenAdapter(auth: $0) }
    let appCheckProvider = ComponentType<AppCheckInterop>.instance(for: AppCheckInterop.self, in: app.container)
      .map { FirebaseAppCheckTokenAdapter(appCheck: $0) }
    let fs = Firestore(
      projectID: projectID,
      databaseID: database,
      authProvider: authProvider,
      appCheckProvider: appCheckProvider
    )
    fs._firebaseApp = app
    instances[key] = fs
    return fs
  }
}

extension Firestore {
  @objc public var app: FirebaseApp {
    _firebaseApp as! FirebaseApp
  }
  @objc(firestore)
  public class func firestore() -> Firestore {
    guard let app = FirebaseApp.app() else {
      throwIllegalState("The default FirebaseApp instance must be configured before calling Firestore.firestore().")
    }
    return firestore(app: app, database: "(default)")
  }

  public class func firestore(app: FirebaseApp) -> Firestore {
    firestore(app: app, database: "(default)")
  }

  @objc(firestoreForApp:)
  public class func _objcFirestore(app: FirebaseApp?) -> Firestore {
    guard let app else {
      throwInvalidArgument(
        "FirebaseApp instance may not be nil. Use FirebaseApp.app() if you'd like to use the default FirebaseApp instance."
      )
    }
    return firestore(app: app, database: "(default)")
  }

  public class func firestore(database: String) -> Firestore {
    guard let app = FirebaseApp.app() else {
      throwIllegalState("The default FirebaseApp instance must be configured before calling Firestore.firestore(database:).")
    }
    return firestore(app: app, database: database)
  }

  @objc(firestoreForDatabase:)
  public class func _objcFirestore(database: String?) -> Firestore {
    guard let database else {
      throwInvalidArgument("Database identifier may not be nil. Use '(default)' if you want the default database")
    }
    return firestore(database: database)
  }

  public class func firestore(app: FirebaseApp, database: String) -> Firestore {
    FirestoreInstanceRegistry.shared.instance(app: app, database: database)
  }

  @objc(firestoreForApp:database:)
  public class func _objcFirestore(app: FirebaseApp?, database: String?) -> Firestore {
    guard let app else {
      throwInvalidArgument(
        "FirebaseApp instance may not be nil. Use FirebaseApp.app() if you'd like to use the default FirebaseApp instance."
      )
    }
    guard let database else {
      throwInvalidArgument("Database identifier may not be nil. Use '(default)' if you want the default database")
    }
    return firestore(app: app, database: database)
  }
}
#endif
