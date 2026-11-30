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

#if canImport(FirebaseCoreObjC)
  import FirebaseCoreObjC
#endif

#if _runtime(_ObjC)
  /// Private non-`FIR` proxy protocols for pure Objective-C message dispatch to app objects,
  /// registrant classes, and lifecycle maintainers (supports real `FIRApp`, `FIRFakeApp`, and
  /// OCMock proxies without Swift class casts).
  @objc private protocol _CoreAppProxy {
    @objc var name: String { get }
    @objc var options: AnyObject? { get }
    @objc var isDefaultApp: Bool { get }
  }

  @objc private protocol _CoreOptionsProxy {
    @objc(GCMSenderID) var gcmSenderID: String? { get }
  }

  @objc private protocol _CoreLibraryClassProxy {
    @objc(componentsToRegister)
    func componentsToRegister() -> NSArray?
  }

  @objc private protocol _CoreLifecycleMaintainerProxy {
    @objc(appWillBeDeleted:)
    func appWillBeDeleted(_ app: AnyObject?)
  }

  /// Runtime Objective-C protocol definitions for `FIRLibrary` and
  /// `FIRComponentLifecycleMaintainer` (declared in `FirebaseCore/Extension/FIRLibrary.h` and
  /// `FIRComponent.h`). Kept `private` so `swiftc -application-extension` does not emit duplicate
  /// `@protocol` declarations into `FirebaseCore-Swift.h`.
  @objc(FIRLibrary)
  private protocol _CoreLibrary {
    @objc(componentsToRegister)
    static func componentsToRegister() -> [FirebaseComponent]
  }

  @objc(FIRComponentLifecycleMaintainer)
  private protocol _CoreComponentLifecycleMaintainer {
    @objc(appWillBeDeleted:)
    func appWillBeDeleted(_ app: FirebaseApp)
  }
#endif

typealias FirebaseComponentContainer = _FirebaseCoreObjCImpl.FirebaseComponentContainer

extension _FirebaseCoreObjCImpl {
  /// A container that holds registered components for a `FirebaseApp` instance.
  ///
  /// Provides a portable Swift type-keyed (`ObjectIdentifier`) registry on all platforms, and on
  /// Apple platforms bridges the Objective-C `Protocol`-keyed `FIRComponentContainer` contract.
  #if _runtime(_ObjC)
    @usableFromInline
    @objc(FIRComponentContainer)
  #endif
  final class FirebaseComponentContainer: NSObject, @unchecked Sendable {
    /// Recursive lock so creation blocks and `appWillBeDeleted:` callbacks can resolve dependent
    /// components from this container on the same thread without deadlocking (matching Objective-C
    /// `@synchronized(self)`). Taken with `withLockReleasedOnException` around those callbacks.
    private let lock = NSRecursiveLock()

    // MARK: - Portable Swift type-keyed registry

    private var swiftComponents: [ObjectIdentifier: SwiftComponent.CreationBlock] = [:]
    private var swiftCachedInstances: [ObjectIdentifier: Any] = [:]
    private var eagerSwiftTypes: [ObjectIdentifier] = []
    private var isDefaultAppContainer = false

    /// Initializes an empty portable component container for Swift type-keyed components.
    init(isDefaultApp: Bool = false) {
      isDefaultAppContainer = isDefaultApp
      #if _runtime(_ObjC)
        cachedInstances = NSMutableDictionary()
        components = NSMutableDictionary()
      #endif
      super.init()
    }

    /// Registers a Swift type-keyed component in this container.
    func register(_ component: SwiftComponent) {
      lock.lock()
      defer { lock.unlock() }
      guard swiftComponents[component.typeIdentifier] == nil else {
        return
      }
      swiftComponents[component.typeIdentifier] = component.creationBlock
      let shouldInstantiateEager =
        component.instantiationTiming == .alwaysEager ||
        (component.instantiationTiming == .eagerInDefaultApp && isDefaultAppContainer)
      if shouldInstantiateEager {
        eagerSwiftTypes.append(component.typeIdentifier)
      }
    }

    /// Resolves a Swift type-keyed component from this container.
    func instance<T>(for type: T.Type) -> T? {
      let identifier = ObjectIdentifier(type)
      return withLockReleasedOnException {
        resolveSwiftInstanceLocked(for: identifier) as? T
      }
    }

    /// Runs `body` with `lock` held, and unlocks it even when `body` raises an Objective-C
    /// exception, as `@synchronized` did. `body` runs creation blocks and `appWillBeDeleted:`,
    /// which are other SDKs' code, and a `defer` doesn't run when an exception unwinds through
    /// Swift frames. Callers such as firebase-cpp-sdk catch those exceptions and keep running.
    private func withLockReleasedOnException<T>(_ body: () -> T) -> T {
      lock.lock()
      #if canImport(FirebaseCoreObjC)
        var result: T?
        _firebaseCoreCallWithCleanup({ result = body() }, { self.lock.unlock() })
        // `body` returned normally, so it set `result`.
        return result!
      #else
        defer { lock.unlock() }
        return body()
      #endif
    }

    private func resolveSwiftInstanceLocked(for identifier: ObjectIdentifier) -> Any? {
      if let cached = swiftCachedInstances[identifier] {
        return cached
      }
      guard let creationBlock = swiftComponents[identifier] else {
        return nil
      }
      var shouldCache = false
      guard let instance = creationBlock(self, &shouldCache) else {
        return nil
      }
      if shouldCache {
        swiftCachedInstances[identifier] = instance
      }
      return instance
    }

    private func instantiateEagerSwiftComponentsLocked() {
      let eagerTypes = eagerSwiftTypes
      eagerSwiftTypes = []
      for identifier in eagerTypes {
        _ = resolveSwiftInstanceLocked(for: identifier)
      }
    }

    private func removeAllSwiftCachedInstancesLocked() {
      swiftCachedInstances.removeAll()
    }

    private func removeAllSwiftComponentsLocked() {
      swiftComponents.removeAll()
      eagerSwiftTypes.removeAll()
    }

    // MARK: - Objective-C Protocol-keyed bridge

    #if _runtime(_ObjC)
      /// Retained protocol references so Objective-C runtime metadata for `FIRLibrary` and
      /// `FIRComponentLifecycleMaintainer` is always emitted, even in Release builds.
      nonisolated(unsafe) static let libraryProtocol: Protocol = _CoreLibrary.self
      private nonisolated(unsafe) static let lifecycleMaintainerProtocol: Protocol =
        _CoreComponentLifecycleMaintainer.self
      private static let objcBlockClass: AnyClass? = NSClassFromString("NSBlock")

      /// Collection of all classes that register to provide components.
      private static let registrantsLock = UnfairLock<Void>(())
      private nonisolated(unsafe) static var globalRegistrants = NSMutableSet()

      /// A weak reference to the app that this container belongs to.
      @objc(app)
      weak var app: AnyObject?

      /// The dictionary of components registered for this app, keyed by `NSStringFromProtocol`.
      @objc(components)
      dynamic var components: NSMutableDictionary

      /// Cached instances of components that requested to be cached, keyed by
      /// `NSStringFromProtocol`.
      @objc(cachedInstances)
      dynamic var cachedInstances: NSMutableDictionary

      /// Protocols of components that have requested to be eagerly instantiated.
      private var eagerProtocolsToInstantiate: [Protocol]?

      @available(*, unavailable)
      override init() {
        fatalError("init() is unavailable. Use init(app:) instead.")
      }

      /// Registers a class globally to provide components for newly initialized containers.
      @objc(registerAsComponentRegistrant:)
      dynamic class func registerAsComponentRegistrant(_ klass: AnyClass) {
        withExtendedLifetime(libraryProtocol) {}
        registrantsLock.withLock { _ in
          registerAsComponentRegistrant(klass, in: globalRegistrants)
        }
      }

      /// Registers a class in a specific registrants set (used by global registration and tests).
      @objc(registerAsComponentRegistrant:inSet:)
      dynamic class func registerAsComponentRegistrant(_ klass: AnyClass,
                                                       in allRegistrants: NSMutableSet) {
        allRegistrants.add(klass)
      }

      /// Initializes a container for a given app using the globally registered component classes.
      @objc(initWithApp:)
      convenience init(app: AnyObject) {
        let componentRegistrants: NSMutableSet = Self.registrantsLock.withLock { _ in
          Self.globalRegistrants.mutableCopy() as? NSMutableSet ?? NSMutableSet()
        }
        // If the app being created is for the ARCore SDK, remove the App Check component (if it
        // exists) since it does not support App Check.
        if Self.isAppForARCore(app),
           let appCheckClass: AnyClass = NSClassFromString("FIRAppCheckComponent") {
          componentRegistrants.remove(appCheckClass)
        }
        self.init(app: app, registrants: componentRegistrants)
      }

      /// Initializes a container for a given app using an explicit set of component registrant
      /// classes.
      @objc(initWithApp:registrants:)
      init(app: AnyObject, registrants allRegistrants: NSMutableSet?) {
        self.app = app
        cachedInstances = NSMutableDictionary()
        components = NSMutableDictionary()
        super.init()
        if let allRegistrants {
          populateComponents(from: allRegistrants, for: app)
        }
      }

      private func populateComponents(from classes: NSSet, for app: AnyObject) {
        eagerProtocolsToInstantiate = []
        let appProxy = unsafeBitCast(app, to: _CoreAppProxy.self)
        var cachedIsDefaultApp: Bool?

        let componentsSelector = #selector(_CoreLibraryClassProxy.componentsToRegister)
        for rawClass in classes {
          let classObject = rawClass as AnyObject
          guard classObject.responds(to: componentsSelector) else {
            continue
          }
          let libraryProxy = unsafeBitCast(classObject, to: _CoreLibraryClassProxy.self)
          guard let registeredComponents = libraryProxy.componentsToRegister() else {
            continue
          }
          for rawComponent in registeredComponents {
            guard let component = rawComponent as? FirebaseComponent else {
              continue
            }
            let protocolName = NSStringFromProtocol(component.protocol)
            if components.object(forKey: protocolName) != nil {
              FirebaseLogger.log(
                level: .error,
                service: FirebaseLogger.coreService,
                code: "I-COR000029",
                message: "Attempted to register protocol \(protocolName), "
                  + "but it already has an implementation."
              )
              continue
            }

            components.setObject(
              component.creationBlock as AnyObject,
              forKey: protocolName as NSString
            )

            let timing = component.instantiationTiming
            let shouldInstantiateEager =
              timing == ComponentInstantiationTiming.alwaysEager.rawValue
            var shouldInstantiateDefaultEager = false
            if timing == ComponentInstantiationTiming.eagerInDefaultApp.rawValue {
              let isDefault = cachedIsDefaultApp ?? appProxy.isDefaultApp
              cachedIsDefaultApp = isDefault
              shouldInstantiateDefaultEager = isDefault
            }
            if shouldInstantiateEager || shouldInstantiateDefaultEager {
              eagerProtocolsToInstantiate?.append(component.protocol)
            }
          }
        }
      }

      /// Instantiates all components that requested eager instantiation.
      @objc(instantiateEagerComponents)
      dynamic func instantiateEagerComponents() {
        withLockReleasedOnException {
          instantiateEagerSwiftComponentsLocked()
          if let eagerProtocols = eagerProtocolsToInstantiate {
            for proto in eagerProtocols {
              _ = instance(for: proto)
            }
            eagerProtocolsToInstantiate = nil
          }
        }
      }

      /// Swift-facing bridge selector for `FirebaseComponentContainer.instance(for:)`.
      @objc(__instanceForProtocol:)
      dynamic func __instance(for protocol: Protocol) -> AnyObject? {
        return instance(for: `protocol`)
      }

      /// Retrieves or creates an instance conforming to `protocol`.
      @objc(instanceForProtocol:)
      dynamic func instance(for protocol: Protocol) -> AnyObject? {
        let protocolName = NSStringFromProtocol(`protocol`)
        return withLockReleasedOnException { () -> AnyObject? in
          if let cachedInstance = cachedInstances.object(forKey: protocolName) {
            return cachedInstance as AnyObject
          }
          guard let rawBlock = components.object(forKey: protocolName) else {
            return nil
          }
          let blockObject = rawBlock as AnyObject
          if let blockClass = Self.objcBlockClass, !blockObject.isKind(of: blockClass) {
            return nil
          }
          // Swift cannot dynamically `as?`-cast Objective-C `NSBlock` instances to
          // `@convention(block)` function types (the runtime cast returns `nil`), so validate
          // `NSBlock` membership above.
          let creationBlock = unsafeBitCast(blockObject, to: ObjCComponentCreationBlock.self)
          return instantiateInstanceLocked(
            for: `protocol`,
            protocolName: protocolName,
            with: creationBlock
          )
        }
      }

      private func instantiateInstanceLocked(for protocol: Protocol,
                                             protocolName: String,
                                             with creationBlock: ObjCComponentCreationBlock)
        -> AnyObject? {
        var shouldCache = ObjCBool(false)
        guard let instance = creationBlock(self, &shouldCache) else {
          return nil
        }

        if !instance.conforms(to: `protocol`) {
          FirebaseLogger.log(
            level: .error,
            service: FirebaseLogger.coreService,
            code: "I-COR000030",
            message: "An instance conforming to \(protocolName) was requested, "
              + "but the instance provided does not conform to the protocol"
          )
        }

        if shouldCache.boolValue {
          cachedInstances.setObject(instance, forKey: protocolName as NSString)
        }

        return instance
      }

      /// Removes all cached instances after notifying any `FIRComponentLifecycleMaintainer`
      /// instances via `appWillBeDeleted:`.
      @objc(removeAllCachedInstances)
      dynamic func removeAllCachedInstances() {
        withLockReleasedOnException {
          let lifecycleProtocol = Self.lifecycleMaintainerProtocol
          let deleteSelector = #selector(_CoreComponentLifecycleMaintainer.appWillBeDeleted(_:))
          for rawInstance in cachedInstances.allValues {
            let instance = rawInstance as AnyObject
            if instance.conforms(to: lifecycleProtocol),
               instance.responds(to: deleteSelector) {
              let maintainer = unsafeBitCast(instance, to: _CoreLifecycleMaintainerProxy.self)
              maintainer.appWillBeDeleted(app)
            }
          }
          cachedInstances.removeAllObjects()
          removeAllSwiftCachedInstancesLocked()
        }
      }

      /// Removes all registered component creation blocks.
      @objc(removeAllComponents)
      dynamic func removeAllComponents() {
        lock.lock()
        defer { lock.unlock() }
        components.removeAllObjects()
        removeAllSwiftComponentsLocked()
      }

      private static func isAppForARCore(_ app: AnyObject) -> Bool {
        let appProxy = unsafeBitCast(app, to: _CoreAppProxy.self)
        guard appProxy.name == "ARCoreFIRApp" else {
          return false
        }
        // ARCore's GCM sender ID (interleaving "406756" and "893798") prevents false positives if a
        // third-party Firebase app happens to be named `ARCoreFIRApp`.
        guard let options = appProxy.options else {
          return false
        }
        let optionsProxy = unsafeBitCast(options, to: _CoreOptionsProxy.self)
        return optionsProxy.gcmSenderID == "480963775968"
      }
    #endif
  }
}
