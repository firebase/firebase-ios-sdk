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

#if canImport(FirebaseCore) && canImport(FirebaseCoreExtension)
  #if canImport(FirebaseAuthInterop) && canImport(FirebaseAppCheckInterop)
    internal import FirebaseAppCheckInterop
    internal import FirebaseAuthInterop
    import FirebaseCore
    internal import FirebaseCoreExtension
    internal import FirestoreCore
    internal import FirestoreTransport
    import Foundation

    private let appDeleteNotificationName = Notification.Name("FIRAppDeleteNotification")
    private let appDeleteNameKey = "FIRAppNameKey"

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
        ).map { FirebaseAppCheckTokenAdapter(app: app, appCheck: $0) }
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
        // Check app registration outside `lock` so `@synchronized([FIRApp class])` is never
        // acquired while holding `FallbackFirestoreRegistry.lock`.
        guard FirebaseApp.app(name: appName) === app else {
          let terminated = Firestore(
            projectID: projectID,
            databaseID: database,
            persistenceKey: appName
          )
          terminated._firebaseApp = app
          terminated.detachAndTerminateForAppDeletion()
          return terminated
        }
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

        // Guard against `app.delete()` racing after our initial check and before caching.
        if FirebaseApp.app(name: appName) !== app {
          let evicted: Bool = lock.withLock {
            if instancesByAppKey[appName]?[database] === result {
              instancesByAppKey[appName]?.removeValue(forKey: database)
              if instancesByAppKey[appName]?.isEmpty == true {
                instancesByAppKey.removeValue(forKey: appName)
              }
              return true
            }
            return false
          }
          if evicted {
            result.detachAndTerminateForAppDeletion()
          }
        }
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

      /// Objective-C bridge for `firestore(app:)` validating non-nil `app`.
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

      /// Creates, caches, and returns a `Firestore` instance for the given `database` on the
      /// default
      /// app.
      class func firestore(database: String) -> Firestore {
        guard let app = FirebaseApp.app() else {
          throwIllegalState(
            "The default FirebaseApp instance must be configured before calling Firestore.firestore(database:)."
          )
        }
        return firestore(app: app, database: database)
      }

      /// Objective-C bridge for `firestore(database:)` validating non-nil `database`.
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

      /// Creates, caches, and returns a `Firestore` instance for the specified `app` and
      /// `database`.
      class func firestore(app: FirebaseApp, database: String) -> Firestore {
        if let provider = ComponentType<FSTFirestoreMultiDBProvider>.instance(
          for: FSTFirestoreMultiDBProvider.self,
          in: app.container
        ) {
          return provider.firestore(forDatabase: database)
        }
        return FallbackFirestoreRegistry.shared.instance(app: app, database: database)
      }

      /// Objective-C bridge for `firestore(app:database:)` validating non-nil `app` and `database`.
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
#endif
