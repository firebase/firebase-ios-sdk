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

/// Describes when a registered component should be instantiated.
enum ComponentInstantiationTiming: Int, Sendable {
  case lazy = 0
  case alwaysEager = 1
  case eagerInDefaultApp = 2
}

/// A portable Swift component registration entry keyed by Swift type (`ObjectIdentifier`).
///
/// On Apple platforms, `FirebaseComponentContainer` also bridges the Objective-C `Protocol`-keyed
/// component system (`FIRLibrary` / `FIRComponent`) on top of the same container.
struct SwiftComponent {
  typealias CreationBlock = (FirebaseComponentContainer, inout Bool) -> Any?

  let typeIdentifier: ObjectIdentifier
  let instantiationTiming: ComponentInstantiationTiming
  let creationBlock: CreationBlock

  init<T>(_ type: T.Type,
          instantiationTiming: ComponentInstantiationTiming = .lazy,
          creationBlock: @escaping CreationBlock) {
    typeIdentifier = ObjectIdentifier(type)
    self.instantiationTiming = instantiationTiming
    self.creationBlock = creationBlock
  }
}

#if _runtime(_ObjC)
  /// Objective-C creation block type matching `FIRComponentCreationBlock`.
  typealias ObjCComponentCreationBlock =
    @convention(block) (FirebaseComponentContainer, UnsafeMutablePointer<ObjCBool>) -> AnyObject?

  /// Runtime Objective-C protocol definition for `FIRLibrary` (declared in
  /// `FirebaseCore/Extension/FIRLibrary.h`).
  @objc(FIRLibrary)
  protocol _CoreLibrary {
    @objc(componentsToRegister)
    static func componentsToRegister() -> [FirebaseComponent]
  }

  /// Runtime Objective-C protocol definition for `FIRComponentLifecycleMaintainer` (declared in
  /// `FirebaseCore/Extension/FIRComponent.h`).
  @objc(FIRComponentLifecycleMaintainer)
  protocol _CoreComponentLifecycleMaintainer {
    @objc(appWillBeDeleted:)
    func appWillBeDeleted(_ app: FirebaseApp)
  }

  /// A component that can be registered with `FirebaseComponentContainer` from Firebase SDKs.
  @usableFromInline
  @objc(FIRComponent)
  final class FirebaseComponent: NSObject, @unchecked Sendable {
    /// The protocol describing functionality provided from the component.
    @objc(protocol)
    let `protocol`: Protocol

    /// The timing of instantiation (`FIRInstantiationTiming` raw value).
    @objc(instantiationTiming)
    let instantiationTiming: Int

    /// A block to instantiate an instance of the component with the appropriate dependencies.
    @objc(creationBlock)
    let creationBlock: ObjCComponentCreationBlock

    private init(protocol: Protocol,
                 instantiationTiming: Int,
                 creationBlock: @escaping ObjCComponentCreationBlock) {
      self.protocol = `protocol`
      self.instantiationTiming = instantiationTiming
      self.creationBlock = creationBlock
      super.init()
    }

    @available(*, unavailable)
    override init() {
      fatalError("init() is unavailable")
    }

    /// Creates a component that will be lazily initialized.
    @objc(componentWithProtocol:creationBlock:)
    dynamic class func component(with protocol: Protocol,
                                 creationBlock: @escaping ObjCComponentCreationBlock)
      -> FirebaseComponent {
      return FirebaseComponent(
        protocol: `protocol`,
        instantiationTiming: ComponentInstantiationTiming.lazy.rawValue,
        creationBlock: creationBlock
      )
    }

    /// Creates a component with explicit instantiation timing.
    @objc(componentWithProtocol:instantiationTiming:creationBlock:)
    dynamic class func component(with protocol: Protocol,
                                 instantiationTiming: Int,
                                 creationBlock: @escaping ObjCComponentCreationBlock)
      -> FirebaseComponent {
      return FirebaseComponent(
        protocol: `protocol`,
        instantiationTiming: instantiationTiming,
        creationBlock: creationBlock
      )
    }
  }

  /// Private non-`FIR` proxy protocol so `FirebaseComponentType` sends pure Objective-C messages
  /// to containers, preserving compatibility with `OCMClassMock([FIRComponentContainer class])`.
  @objc private protocol _CoreComponentContainerProxy {
    @objc(instanceForProtocol:)
    func instance(for protocol: Protocol) -> AnyObject?
  }

  /// Forwarding helper used by the `FIR_COMPONENT` macro and Swift interop accessors.
  @usableFromInline
  @objc(FIRComponentType)
  final class FirebaseComponentType: NSObject {
    @objc(instanceForProtocol:inContainer:)
    dynamic class func instance(for protocol: Protocol,
                                in container: AnyObject?) -> AnyObject? {
      guard let container else {
        return nil
      }
      let proxy = unsafeBitCast(container, to: _CoreComponentContainerProxy.self)
      return proxy.instance(for: `protocol`)
    }
  }
#endif
