internal import FirestoreCore
internal import FirestoreTransport
import Foundation

/// Minimal standalone interop shims so the package builds both standalone (zero external
/// dependencies) and inside `firebase-ios-sdk` (`FIREBASE_SWIFT_FIRESTORE=1`) with real
/// `FirebaseCore`, `FirebaseAuthInterop`, and `FirebaseAppCheckInterop`.
protocol AuthCredentialsProvider: Sendable {
  func token(forceRefresh: Bool) async throws -> String?
}

/// Supplies Firebase App Check tokens for Firestore RPC requests.
protocol AppCheckTokenProvider: Sendable {
  func token(forceRefresh: Bool) async throws -> String?
}

/// Default no-op auth credentials provider used when Firebase Auth is not configured.
struct EmptyAuthCredentialsProvider: AuthCredentialsProvider {
  init() {}
  func token(forceRefresh: Bool) async throws -> String? { nil }
}

/// Default no-op App Check token provider used when Firebase App Check is not configured.
struct EmptyAppCheckTokenProvider: AppCheckTokenProvider {
  init() {}
  func token(forceRefresh: Bool) async throws -> String? { nil }
}

// swiftformat:disable:next wrap
#if canImport(FirebaseCore) && canImport(FirebaseCoreExtension) && canImport(FirebaseAuthInterop) && canImport(FirebaseAppCheckInterop)
  internal import FirebaseAppCheckInterop
  internal import FirebaseAuthInterop
  import FirebaseCore
  internal import FirebaseCoreExtension

  private let authStateDidChangeNotificationName = Notification
    .Name("FIRAuthStateDidChangeInternalNotification")
  private let authStateDidChangeAppKey = "FIRAuthStateDidChangeInternalNotificationAppKey"
  private let authStateDidChangeUIDKey = "FIRAuthStateDidChangeInternalNotificationUIDKey"
  private let appDeleteNotificationName = Notification.Name("FIRAppDeleteNotification")
  private let appDeleteNameKey = "FIRAppNameKey"

  /// Bridges `FirebaseAuthInterop` into `FirestoreCore.AuthTokenProvider`, reading the initial UID
  /// via `auth.getUserID()` and observing `FIRAuthStateDidChangeInternalNotification` for user
  /// switches.
  // SAFETY: Holds only immutable/lock-synchronized Firebase Auth interop references and callback queue.
  final class FirebaseAuthTokenAdapter: FirestoreCore.AuthTokenProvider, @unchecked Sendable {
    private static let maxTokenSwitchRetries = 16

    // SAFETY: Mutable state (`forceNextRefresh`, `tokenCounter`, `currentUser`, `changeHandler`,
    // `hasPendingUserChange`, `observerToken`) is synchronized by `lock`.
    private weak var app: FirebaseApp?
    private let auth: any AuthInterop
    private let lock = NSLock()
    private var forceNextRefresh = false
    private var tokenCounter: Int = 0
    private var currentUser: User
    private var changeHandler: (@Sendable (User) -> Void)?
    private var hasPendingUserChange = false
    private var observerToken: (any NSObjectProtocol)?

    var initialUser: User {
      lock.lock()
      defer { lock.unlock() }
      return currentUser
    }

    init(app: FirebaseApp, auth: any AuthInterop) {
      self.app = app
      self.auth = auth
      currentUser = User(uid: auth.getUserID())
      observerToken = NotificationCenter.default.addObserver(
        forName: authStateDidChangeNotificationName,
        object: nil,
        queue: nil
      ) { [weak self] notification in
        self?.handleAuthNotification(notification)
      }
    }

    deinit {
      stopObserving()
    }

    func setChangeHandler(_ handler: (@Sendable (User) -> Void)?) {
      let pendingUser: User? = {
        lock.lock()
        defer { lock.unlock() }
        changeHandler = handler
        if handler != nil && hasPendingUserChange {
          hasPendingUserChange = false
          return currentUser
        }
        return nil
      }()
      if let pendingUser {
        handler?(pendingUser)
      }
    }

    func stopObserving() {
      let tokenToRemove: (any NSObjectProtocol)? = {
        lock.lock()
        defer { lock.unlock() }
        changeHandler = nil
        hasPendingUserChange = false
        tokenCounter += 1
        let tok = observerToken
        observerToken = nil
        return tok
      }()
      if let tokenToRemove {
        NotificationCenter.default.removeObserver(tokenToRemove)
      }
    }

    private func handleAuthNotification(_ notification: Notification) {
      guard let expectedApp = app else { return }
      let userInfo = notification.userInfo
      guard let notifiedApp = userInfo?[authStateDidChangeAppKey] as? FirebaseApp,
            expectedApp.isEqual(notifiedApp)
      else {
        return
      }
      let uid = userInfo?[authStateDidChangeUIDKey] as? String
      let nextUser = User(uid: uid)
      let handler: (@Sendable (User) -> Void)? = {
        lock.lock()
        defer { lock.unlock() }
        currentUser = nextUser
        tokenCounter += 1
        forceNextRefresh = false
        if changeHandler == nil {
          hasPendingUserChange = true
        }
        return changeHandler
      }()
      handler?(nextUser)
    }

    func token(forceRefresh: Bool) async throws -> String? {
      for _ in 0 ..< Self.maxTokenSwitchRetries {
        try Task.checkCancellation()
        let (shouldForce, initialCounter): (Bool, Int) = {
          lock.lock()
          defer { lock.unlock() }
          let f = forceRefresh || forceNextRefresh
          forceNextRefresh = false
          return (f, tokenCounter)
        }()
        let outcome: Result<String?, any Error> = await withCheckedContinuation { cont in
          auth.getToken(forcingRefresh: shouldForce) { token, error in
            if let error {
              cont.resume(returning: .failure(error))
            } else {
              cont.resume(returning: .success(token))
            }
          }
        }
        let currentCounter: Int = {
          lock.lock()
          defer { lock.unlock() }
          return tokenCounter
        }()
        if currentCounter != initialCounter {
          continue
        }
        switch outcome {
        case let .success(token):
          return token
        case let .failure(error):
          throw error
        }
      }
      throw GRPCStatus(code: .aborted, message: "getToken aborted due to concurrent token change.")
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

  // SAFETY: Holds only immutable Firebase App Check interop reference and lock-synchronized refresh
  // and notification observer state.
  final class FirebaseAppCheckTokenAdapter: FirestoreCore.AppCheckTokenProvider,
    @unchecked Sendable {
    // SAFETY: `forceNextRefresh` and `observerToken` are synchronized by `lock`.
    private let appCheck: any AppCheckInterop
    private let lock = NSLock()
    private var forceNextRefresh = false
    private var observerToken: (any NSObjectProtocol)?

    init(appCheck: any AppCheckInterop) {
      self.appCheck = appCheck
      let notificationName = Notification.Name(appCheck.tokenDidChangeNotificationName())
      observerToken = NotificationCenter.default.addObserver(
        forName: notificationName,
        object: nil,
        queue: nil
      ) { [weak self] _ in
        self?.handleTokenDidChange()
      }
    }

    deinit {
      stopObserving()
    }

    func stopObserving() {
      let tokenToRemove: (any NSObjectProtocol)? = {
        lock.lock()
        defer { lock.unlock() }
        let tok = observerToken
        observerToken = nil
        return tok
      }()
      if let tokenToRemove {
        NotificationCenter.default.removeObserver(tokenToRemove)
      }
    }

    private func handleTokenDidChange() {
      lock.lock()
      forceNextRefresh = false
      lock.unlock()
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

  /// Supplies `x-firebase-client`, `x-firebase-client-log-type`, and `x-firebase-gmpid` headers
  /// matching `FirebaseMetadataProviderApple`.
  // SAFETY: Reads immutable `FirebaseApp` options and thread-safe `HeartbeatLogger` headers.
  final class FirebaseMetadataProviderAdapter: FirestoreCore.FirebaseMetadataProvider,
    @unchecked Sendable {
    // SAFETY: `app` is a weak reference to thread-safe `FirebaseApp`; `gmpAppID` is immutable.
    private weak var app: FirebaseApp?
    private let gmpAppID: String

    init(app: FirebaseApp) {
      self.app = app
      gmpAppID = app.options.googleAppID
    }

    func metadataHeaders() -> [(String, String)] {
      var headers: [(String, String)] = []
      if let app {
        let heartbeat = app.heartbeatLogger.heartbeatCodeForToday()
        if heartbeat != .none {
          headers.append(("x-firebase-client-log-type", String(heartbeat.rawValue)))
        }
      }
      let userAgent = FirebaseApp.firebaseUserAgent()
      if !userAgent.isEmpty {
        headers.append(("x-firebase-client", userAgent))
      }
      if !gmpAppID.isEmpty {
        headers.append(("x-firebase-gmpid", gmpAppID))
      }
      return headers
    }
  }

  @objc(FSTFirestoreMultiDBProvider)
  protocol FSTFirestoreMultiDBProvider: NSObjectProtocol {
    func firestore(forDatabase database: String) -> Firestore
    func removeInstance(withDatabase database: String)
  }

  // SAFETY: `instances` dictionary and app lifecycle state are synchronized by `NSLock`.
  @objc(FSTFirestoreComponent)
  final class FSTFirestoreComponent: NSObject, Library, ComponentLifecycleMaintainer,
    FSTFirestoreMultiDBProvider, @unchecked Sendable {
    // SAFETY: `instances` and `isDeleted` are synchronized by `lock`; `app` is weakly held to match
    // shipping `FSTFirestoreComponent`.
    private weak var app: FirebaseApp?
    private let lock = NSLock()
    private var instances: [String: Firestore] = [:]
    private var isDeleted = false

    init(app: FirebaseApp) {
      self.app = app
      super.init()
    }

    @objc static func componentsToRegister() -> [Component] {
      let creationBlock: ComponentCreationBlock = { container, isCacheable in
        guard let app = container.app else { return nil }
        isCacheable.pointee = true
        return FSTFirestoreComponent(app: app)
      }
      let component = Component(
        FSTFirestoreMultiDBProvider.self,
        instantiationTiming: .lazy,
        creationBlock: creationBlock
      )
      return [component]
    }

    func firestore(forDatabase database: String) -> Firestore {
      guard let app else {
        throwIllegalState("FirebaseApp instance has been deallocated.")
      }
      // Validate and resolve container dependencies outside `lock` so Objective-C exception
      // unwinding and `@synchronized(app.container)` acquisition cannot deadlock against
      // `appWillBeDeleted(_:)`.
      guard let projectID = app.options.projectID, !projectID.isEmpty else {
        throwInvalidArgument("FIROptions.projectID must be set to a valid project ID.")
      }
      lock.lock()
      if let existing = instances[database] {
        lock.unlock()
        return existing
      }
      lock.unlock()

      let candidate = Self.makeFirestore(app: app, projectID: projectID, database: database) {
        [weak self] db in
        self?.removeInstance(withDatabase: db)
      }

      let winner: Firestore? = {
        lock.lock()
        defer { lock.unlock() }
        if isDeleted {
          return nil
        }
        if let existing = instances[database] {
          return existing
        }
        instances[database] = candidate
        return candidate
      }()

      guard let winner else {
        candidate.detachAndTerminateForAppDeletion()
        return candidate
      }
      if winner !== candidate {
        candidate.detachAndTerminateForAppDeletion()
      }
      return winner
    }

    func removeInstance(withDatabase database: String) {
      lock.lock()
      instances.removeValue(forKey: database)
      lock.unlock()
    }

    func appWillBeDeleted(_ app: FirebaseApp) {
      let toTerminate: [Firestore] = {
        lock.lock()
        defer { lock.unlock() }
        isDeleted = true
        let values = Array(instances.values)
        instances.removeAll()
        return values
      }()
      for fs in toTerminate {
        fs.detachAndTerminateForAppDeletion()
      }
    }

    static func makeFirestore(app: FirebaseApp,
                              projectID: String,
                              database: String,
                              onTerminate: @escaping @Sendable (String) -> Void) -> Firestore {
      let authAdapter = ComponentType<AuthInterop>.instance(
        for: AuthInterop.self,
        in: app.container
      )
      .map { FirebaseAuthTokenAdapter(app: app, auth: $0) }
      let appCheckAdapter = ComponentType<AppCheckInterop>.instance(
        for: AppCheckInterop.self,
        in: app.container
      ).map { FirebaseAppCheckTokenAdapter(appCheck: $0) }
      let metadataProvider = FirebaseMetadataProviderAdapter(app: app)
      let fs = Firestore(
        projectID: projectID,
        databaseID: database,
        persistenceKey: app.name,
        initialUser: authAdapter?.initialUser ?? .unauthenticated,
        authProvider: authAdapter,
        appCheckProvider: appCheckAdapter,
        metadataProvider: metadataProvider
      )
      fs._firebaseApp = app
      fs._onTerminate = onTerminate
      if let authAdapter {
        authAdapter.setChangeHandler { [weak fs] nextUser in
          fs?.handleAuthUserChange(nextUser)
        }
      }
      if authAdapter != nil || appCheckAdapter != nil {
        fs._detachExternalObservers = { [weak authAdapter, weak appCheckAdapter] in
          authAdapter?.stopObserving()
          appCheckAdapter?.stopObserving()
        }
      }
      return fs
    }
  }

  /// Fallback registry used only if a `FirebaseApp` was configured before `FSTFirestoreComponent`
  /// registered with `FIRApp`. Observes `kFIRAppDeleteNotification` so deleted apps still evict
  /// cleanly.
  // SAFETY: `instancesByAppKey` map is synchronized by `NSLock`.
  private final class FallbackFirestoreRegistry: @unchecked Sendable {
    // SAFETY: `instancesByAppKey` is synchronized by `lock`.
    static let shared = FallbackFirestoreRegistry()
    private let lock = NSLock()
    private var instancesByAppKey: [String: [String: Firestore]] = [:]

    private init() {
      NotificationCenter.default.addObserver(
        forName: appDeleteNotificationName,
        object: nil,
        queue: nil
      ) { [weak self] notification in
        guard let appName = notification.userInfo?[appDeleteNameKey] as? String else { return }
        self?.evict(appName: appName)
      }
    }

    func instance(app: FirebaseApp, database: String) -> Firestore {
      guard let projectID = app.options.projectID, !projectID.isEmpty else {
        throwInvalidArgument("FIROptions.projectID must be set to a valid project ID.")
      }
      let appName = app.name
      lock.lock()
      if let existing = instancesByAppKey[appName]?[database], existing._firebaseApp === app {
        lock.unlock()
        return existing
      }
      lock.unlock()

      let candidate = FSTFirestoreComponent.makeFirestore(
        app: app,
        projectID: projectID,
        database: database
      ) { [weak self] db in
        self?.remove(appName: appName, database: db)
      }

      let (result, displaced): (Firestore, Firestore?) = {
        lock.lock()
        defer { lock.unlock() }
        if let existing = instancesByAppKey[appName]?[database] {
          if existing._firebaseApp === app {
            return (existing, candidate)
          }
          instancesByAppKey[appName, default: [:]][database] = candidate
          return (candidate, existing)
        }
        instancesByAppKey[appName, default: [:]][database] = candidate
        return (candidate, nil)
      }()
      displaced?.detachAndTerminateForAppDeletion()
      return result
    }

    private func remove(appName: String, database: String) {
      lock.lock()
      instancesByAppKey[appName]?.removeValue(forKey: database)
      if instancesByAppKey[appName]?.isEmpty == true {
        instancesByAppKey.removeValue(forKey: appName)
      }
      lock.unlock()
    }

    private func evict(appName: String) {
      let toTerminate: [Firestore] = {
        lock.lock()
        defer { lock.unlock() }
        let removed = instancesByAppKey.removeValue(forKey: appName)
        return removed.map { Array($0.values) } ?? []
      }()
      for fs in toTerminate {
        fs.detachAndTerminateForAppDeletion()
      }
    }
  }

  public extension Firestore {
    /// The `FirebaseApp` associated with this `Firestore` instance.
    @objc var app: FirebaseApp {
      if let associated = _firebaseApp as? FirebaseApp {
        return associated
      }
      if let defaultApp = FirebaseApp.app() {
        return defaultApp
      }
      throwIllegalState("Firestore instance is not associated with a FirebaseApp.")
    }

    /// Creates, caches, and returns a `Firestore` instance using the default `FirebaseApp`.
    @objc(firestore)
    class func firestore() -> Firestore {
      guard let app = FirebaseApp.app() else {
        throwIllegalState(
          "The default FirebaseApp instance must be configured before calling Firestore.firestore()."
        )
      }
      return firestore(app: app, database: "(default)")
    }

    /// Creates, caches, and returns a `Firestore` instance for the given `FirebaseApp`.
    class func firestore(app: FirebaseApp) -> Firestore {
      firestore(app: app, database: "(default)")
    }

    @available(swift, obsoleted: 1.0)
    @objc(firestoreForApp:)
    class func _objcFirestore(app: FirebaseApp?) -> Firestore {
      guard let app else {
        throwInvalidArgument(
          "FirebaseApp instance may not be nil. Use FirebaseApp.app() if you'd like to use the default FirebaseApp instance."
        )
      }
      return firestore(app: app, database: "(default)")
    }

    /// Creates, caches, and returns a `Firestore` instance for the given `database` on the default
    /// app.
    class func firestore(database: String) -> Firestore {
      guard let app = FirebaseApp.app() else {
        throwIllegalState(
          "The default FirebaseApp instance must be configured before calling Firestore.firestore(database:)."
        )
      }
      return firestore(app: app, database: database)
    }

    @available(swift, obsoleted: 1.0)
    @objc(firestoreForDatabase:)
    class func _objcFirestore(database: String?) -> Firestore {
      guard let database else {
        throwInvalidArgument(
          "Database identifier may not be nil. Use '(default)' if you want the default database"
        )
      }
      return firestore(database: database)
    }

    /// Creates, caches, and returns a `Firestore` instance for the specified `app` and `database`.
    class func firestore(app: FirebaseApp, database: String) -> Firestore {
      if let provider = ComponentType<FSTFirestoreMultiDBProvider>.instance(
        for: FSTFirestoreMultiDBProvider.self,
        in: app.container
      ) {
        return provider.firestore(forDatabase: database)
      }
      return FallbackFirestoreRegistry.shared.instance(app: app, database: database)
    }

    @available(swift, obsoleted: 1.0)
    @objc(firestoreForApp:database:)
    class func _objcFirestore(app: FirebaseApp?, database: String?) -> Firestore {
      guard let app else {
        throwInvalidArgument(
          "FirebaseApp instance may not be nil. Use FirebaseApp.app() if you'd like to use the default FirebaseApp instance."
        )
      }
      guard let database else {
        throwInvalidArgument(
          "Database identifier may not be nil. Use '(default)' if you want the default database"
        )
      }
      return firestore(app: app, database: database)
    }
  }
#endif
