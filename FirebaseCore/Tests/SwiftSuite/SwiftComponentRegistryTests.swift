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

@testable import FirebaseCore
internal import FirebaseCoreExtension
import FirebaseCoreTestHooks
import Foundation
import XCTest

private protocol SwiftTestUncachedService {}
private protocol SwiftTestCachedService {}
private protocol SwiftTestEagerService {}
private protocol SwiftTestDefaultEagerService {}
private protocol SwiftTestDependentService {
  var dependency: (any SwiftTestCachedService)? { get }
}

private protocol SwiftTestUnregisteredService {}

private final class SwiftTestUncachedImpl: SwiftTestUncachedService {}
private final class SwiftTestCachedImpl: SwiftTestCachedService {}
private final class SwiftTestEagerImpl: SwiftTestEagerService {}
private final class SwiftTestDefaultEagerImpl: SwiftTestDefaultEagerService {}
private final class SwiftTestDependentImpl: SwiftTestDependentService {
  let dependency: (any SwiftTestCachedService)?
  init(dependency: (any SwiftTestCachedService)?) {
    self.dependency = dependency
  }
}

/// Tests for the portable Swift type-keyed (`ObjectIdentifier`) component registry on
/// `FirebaseComponentContainer`.
final class SwiftComponentRegistryTests: CoreTestCase {
  func testLazyUncachedAndCachedResolution() throws {
    let container = FirebaseComponentContainer()
    container.register(SwiftComponent((any SwiftTestUncachedService).self) { _, _ in
      SwiftTestUncachedImpl()
    })
    container.register(SwiftComponent((any SwiftTestCachedService).self) { _, isCacheable in
      isCacheable = true
      return SwiftTestCachedImpl()
    })

    let uncached1 = try XCTUnwrap(container.instance(for: (any SwiftTestUncachedService).self)
      as? SwiftTestUncachedImpl)
    let uncached2 = try XCTUnwrap(container.instance(for: (any SwiftTestUncachedService).self)
      as? SwiftTestUncachedImpl)
    XCTAssertFalse(uncached1 === uncached2)

    let cached1 = try XCTUnwrap(container.instance(for: (any SwiftTestCachedService).self)
      as? SwiftTestCachedImpl)
    let cached2 = try XCTUnwrap(container.instance(for: (any SwiftTestCachedService).self)
      as? SwiftTestCachedImpl)
    XCTAssertTrue(cached1 === cached2)

    XCTAssertNil(container.instance(for: (any SwiftTestUnregisteredService).self))
  }

  func testDuplicateRegistrationKeepsFirst() throws {
    let container = FirebaseComponentContainer()
    var firstCalls = 0
    var secondCalls = 0
    container.register(SwiftComponent((any SwiftTestUncachedService).self) { _, _ in
      firstCalls += 1
      return SwiftTestUncachedImpl()
    })
    container.register(SwiftComponent((any SwiftTestUncachedService).self) { _, _ in
      secondCalls += 1
      return SwiftTestUncachedImpl()
    })

    XCTAssertNotNil(container.instance(for: (any SwiftTestUncachedService).self))
    XCTAssertEqual(firstCalls, 1)
    XCTAssertEqual(secondCalls, 0)
  }

  func testNilCreationResultReturnsNil() {
    let container = FirebaseComponentContainer()
    container.register(SwiftComponent((any SwiftTestCachedService).self) { _, isCacheable in
      isCacheable = true
      return nil
    })
    XCTAssertNil(container.instance(for: (any SwiftTestCachedService).self))
  }

  func testEagerAndDefaultAppEagerInstantiation() {
    var eagerCount = 0
    var defaultEagerCount = 0

    let nonDefault = FirebaseComponentContainer(isDefaultApp: false)
    nonDefault.register(SwiftComponent((any SwiftTestEagerService).self,
                                       instantiationTiming: .alwaysEager) { _, isCacheable in
        isCacheable = true
        eagerCount += 1
        return SwiftTestEagerImpl()
      })
    nonDefault.register(SwiftComponent((any SwiftTestDefaultEagerService).self,
                                       instantiationTiming: .eagerInDefaultApp) { _, isCacheable in
        isCacheable = true
        defaultEagerCount += 1
        return SwiftTestDefaultEagerImpl()
      })
    nonDefault.instantiateEagerComponents()
    XCTAssertEqual(eagerCount, 1)
    XCTAssertEqual(defaultEagerCount, 0)

    let defaultContainer = FirebaseComponentContainer(isDefaultApp: true)
    defaultContainer.register(SwiftComponent(
      (any SwiftTestDefaultEagerService).self,
      instantiationTiming: .eagerInDefaultApp
    ) { _, isCacheable in
      isCacheable = true
      defaultEagerCount += 1
      return SwiftTestDefaultEagerImpl()
    })
    defaultContainer.instantiateEagerComponents()
    XCTAssertEqual(defaultEagerCount, 1)
  }

  func testReentrantDependencyAndLifecycleRemoval() throws {
    let container = FirebaseComponentContainer()
    container.register(SwiftComponent((any SwiftTestCachedService).self) { _, isCacheable in
      isCacheable = true
      return SwiftTestCachedImpl()
    })
    container.register(SwiftComponent((any SwiftTestDependentService).self) { c, isCacheable in
      isCacheable = true
      let dep = c.instance(for: (any SwiftTestCachedService).self)
      return SwiftTestDependentImpl(dependency: dep)
    })

    let dependent1 = try XCTUnwrap(container.instance(for: (any SwiftTestDependentService).self)
      as? SwiftTestDependentImpl)
    let dep1 = try XCTUnwrap(dependent1.dependency as? SwiftTestCachedImpl)
    let depLookup = try XCTUnwrap(container.instance(for: (any SwiftTestCachedService).self)
      as? SwiftTestCachedImpl)
    XCTAssertTrue(dep1 === depLookup)

    container.removeAllCachedInstances()
    let dependent2 = try XCTUnwrap(container.instance(for: (any SwiftTestDependentService).self)
      as? SwiftTestDependentImpl)
    XCTAssertFalse(dependent1 === dependent2)

    container.removeAllComponents()
    container.removeAllCachedInstances()
    XCTAssertNil(container.instance(for: (any SwiftTestDependentService).self))
  }

  func testARCoreContainerInitialization() {
    let options = makeAppOptions()
    options.gcmSenderID = "480963775968"
    let app = FirebaseApp(instanceWithName: "ARCoreFIRApp", options: options)
    let container = FirebaseComponentContainer(app: app)
    XCTAssertTrue(container.app === app)
  }

  func testExceptionFromCreationBlockDoesNotLockTheContainer() throws {
    // An Objective-C exception from a creation block, which can call other SDKs' Objective-C code,
    // mustn't leave the container locked for other threads.
    let container = FirebaseComponentContainer()
    container.register(SwiftComponent((any SwiftTestUncachedService).self) { _, _ in
      raiseCoreTestException()
      return nil
    })
    container.register(SwiftComponent((any SwiftTestCachedService).self) { _, isCacheable in
      isCacheable = true
      return SwiftTestCachedImpl()
    })
    let exception = CoreTestHooks.exceptionRaised {
      _ = container.instance(for: (any SwiftTestUncachedService).self)
    }
    XCTAssertEqual(exception?.reason, coreTestExceptionReason)

    let resolved = expectation(description: "Get a component on another thread")
    let sendableContainer = UncheckedSendable(container)
    DispatchQueue.global().async {
      XCTAssertNotNil(sendableContainer.value.instance(for: (any SwiftTestCachedService).self))
      resolved.fulfill()
    }
    wait(for: [resolved], timeout: 10)
  }
}
