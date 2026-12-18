/*
 * Copyright 2017 Google
 *
 * Licensed under the Apache License, Version 2.0 (the "License");
 * you may not use this file except in compliance with the License.
 * You may obtain a copy of the License at
 *
 *      http://www.apache.org/licenses/LICENSE-2.0
 *
 * Unless required by applicable law or agreed to in writing, software
 * distributed under the License is distributed on an "AS IS" BASIS,
 * WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
 * See the License for the specific language governing permissions and
 * limitations under the License.
 */

#import <OCMock/OCMock.h>
#import <UserNotifications/UserNotifications.h>
#import <XCTest/XCTest.h>

#import <GoogleUtilities/GULAppDelegateSwizzler.h>
#import "FirebaseMessaging/Sources/Public/FirebaseMessaging/FIRMessaging.h"

#import "FirebaseMessaging/Sources/FIRMessagingRemoteNotificationsProxy.h"

#pragma mark - Invalid App Delegate or UNNotificationCenter

// On watchOS, `GULApplication` and `GULApplicationDelegate` are `WKExtension`
// and `WKExtensionDelegate`, which are deprecated in watchOS 9.2. These fakes
// must use the same types as the app delegate swizzler.
#if TARGET_OS_WATCH
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
#endif  // TARGET_OS_WATCH

@interface RandomObject : NSObject
@property(nonatomic, weak) id delegate;
@end
@implementation RandomObject
- (void)application:(GULApplication *)application
    didReceiveRemoteNotification:(NSDictionary *)userInfo {
}

- (void)userNotificationCenter:(UNUserNotificationCenter *)center
       willPresentNotification:(UNNotification *)notification
         withCompletionHandler:
             (void (^)(UNNotificationPresentationOptions options))completionHandler {
}

#if !TARGET_OS_TV
- (void)userNotificationCenter:(UNUserNotificationCenter *)center
    didReceiveNotificationResponse:(UNNotificationResponse *)response
             withCompletionHandler:(void (^)(void))completionHandler {
}
#endif  // !TARGET_OS_TV

@end

#pragma mark - Incomplete App Delegate
@interface IncompleteAppDelegate : NSObject <GULApplicationDelegate>
@end
@implementation IncompleteAppDelegate
@end

#pragma mark - Fake AppDelegate
@interface FakeAppDelegate : NSObject <GULApplicationDelegate>
@property(nonatomic) BOOL remoteNotificationMethodWasCalled;
@property(nonatomic) BOOL remoteNotificationWithFetchHandlerWasCalled;
@property(nonatomic, strong) NSData *deviceToken;
@property(nonatomic, strong) NSError *registerForRemoteNotificationsError;
@end
@implementation FakeAppDelegate

#if TARGET_OS_IOS || TARGET_OS_TV || TARGET_OS_VISION
- (void)application:(UIApplication *)application
    didReceiveRemoteNotification:(NSDictionary *)userInfo
          fetchCompletionHandler:(void (^)(UIBackgroundFetchResult))completionHandler {
  self.remoteNotificationWithFetchHandlerWasCalled = YES;
  completionHandler(UIBackgroundFetchResultNewData);
}
#endif  // TARGET_OS_IOS || TARGET_OS_TV || TARGET_OS_VISION

- (void)application:(GULApplication *)application
    didRegisterForRemoteNotificationsWithDeviceToken:(NSData *)deviceToken {
  self.deviceToken = deviceToken;
}

- (void)application:(GULApplication *)application
    didFailToRegisterForRemoteNotificationsWithError:(NSError *)error {
  self.registerForRemoteNotificationsError = error;
}

@end

#pragma mark - Forwarding AppDelegate

// Shaped like the App Delegate that SwiftUI installs for `UIApplicationDelegateAdaptor`: it doesn't
// implement the remote notification methods itself and forwards them to the app's own delegate
// with `forwardingTargetForSelector:`.
@interface ForwardingAppDelegate : NSObject <GULApplicationDelegate>
@property(nonatomic, strong) id<GULApplicationDelegate> fallbackDelegate;
@end
@implementation ForwardingAppDelegate

- (BOOL)respondsToSelector:(SEL)selector {
  return [super respondsToSelector:selector] || [self.fallbackDelegate respondsToSelector:selector];
}

- (id)forwardingTargetForSelector:(SEL)selector {
  if ([self.fallbackDelegate respondsToSelector:selector]) {
    return self.fallbackDelegate;
  }
  return [super forwardingTargetForSelector:selector];
}

@end

#if TARGET_OS_WATCH
#pragma clang diagnostic pop
#endif  // TARGET_OS_WATCH

#pragma mark - Incomplete UNUserNotificationCenterDelegate
@interface IncompleteUserNotificationCenterDelegate : NSObject <UNUserNotificationCenterDelegate>
@end
@implementation IncompleteUserNotificationCenterDelegate
@end

#pragma mark - Fake UNUserNotificationCenterDelegate

@interface FakeUserNotificationCenterDelegate : NSObject <UNUserNotificationCenterDelegate>
@property(nonatomic) BOOL willPresentWasCalled;
@property(nonatomic) BOOL didReceiveResponseWasCalled;
@end
@implementation FakeUserNotificationCenterDelegate
- (void)userNotificationCenter:(UNUserNotificationCenter *)center
       willPresentNotification:(UNNotification *)notification
         withCompletionHandler:
             (void (^)(UNNotificationPresentationOptions options))completionHandler {
  self.willPresentWasCalled = YES;
}
#if !TARGET_OS_TV
- (void)userNotificationCenter:(UNUserNotificationCenter *)center
    didReceiveNotificationResponse:(UNNotificationResponse *)response
             withCompletionHandler:(void (^)(void))completionHandler {
  self.didReceiveResponseWasCalled = YES;
}
#endif  // !TARGET_OS_TV
@end

#if !TARGET_OS_WATCH
/// Minimal stand-in for `UIApplication`/`NSApplication` so `GULAppDelegateSwizzler` can swizzle
/// delegates without an app host (for example under Swift Package Manager).
@interface FakeGULApplication : NSObject
@property(nonatomic, weak) id<GULApplicationDelegate> delegate;
@end
@implementation FakeGULApplication
+ (instancetype)sharedFakeApplication {
  static FakeGULApplication *sharedInstance;
  static dispatch_once_t onceToken;
  dispatch_once(&onceToken, ^{
    sharedInstance = [[FakeGULApplication alloc] init];
  });
  return sharedInstance;
}
@end
#endif  // !TARGET_OS_WATCH

@interface GULAppDelegateSwizzler (FIRMessagingRemoteNotificationsProxyTest)
+ (void)resetProxyOriginalDelegateOnceToken;
@end

#pragma mark - Local, Per-Test Properties

@interface FIRMessagingRemoteNotificationsProxyTest : XCTestCase

@property(nonatomic, strong) FIRMessagingRemoteNotificationsProxy *proxy;
@property(nonatomic, strong) id mockProxyClass;
@property(nonatomic, strong) id mockMessaging;
@property(nonatomic, strong) id mockUserNotificationCenter;
@property(nonatomic, strong) UNUserNotificationCenter *currentNotificationCenter;
#if !TARGET_OS_WATCH
@property(nonatomic, strong) id mockApplicationClass;
#endif  // !TARGET_OS_WATCH

@end

@implementation FIRMessagingRemoteNotificationsProxyTest

- (void)setUp {
  [super setUp];

  [GULAppDelegateSwizzler resetProxyOriginalDelegateOnceToken];

#if !TARGET_OS_WATCH
  if (![GULAppDelegateSwizzler sharedApplication]) {
    _mockApplicationClass = OCMClassMock([GULApplication class]);
    OCMStub([_mockApplicationClass sharedApplication])
        .andReturn([FakeGULApplication sharedFakeApplication]);
  }
#endif  // !TARGET_OS_WATCH

  _mockMessaging = OCMClassMock([FIRMessaging class]);
  OCMStub([_mockMessaging messaging]).andReturn(_mockMessaging);

  _proxy = [[FIRMessagingRemoteNotificationsProxy alloc] init];
  _mockProxyClass = OCMClassMock([FIRMessagingRemoteNotificationsProxy class]);
  // Update +sharedProxy to always return our test instance
  OCMStub([_mockProxyClass sharedProxy]).andReturn(self.proxy);
  _mockUserNotificationCenter = OCMClassMock([UNUserNotificationCenter class]);
  _currentNotificationCenter = _mockUserNotificationCenter;
  OCMStub([_mockUserNotificationCenter currentNotificationCenter])
      .andDo(^(NSInvocation *invocation) {
        __autoreleasing UNUserNotificationCenter *currentNotificationCenter =
            self->_currentNotificationCenter;
        [invocation setReturnValue:&currentNotificationCenter];
      });
}

- (void)tearDown {
#if !TARGET_OS_WATCH
  if (_mockApplicationClass) {
    [FakeGULApplication sharedFakeApplication].delegate = nil;
    [_mockApplicationClass stopMocking];
    _mockApplicationClass = nil;
  }
#endif  // !TARGET_OS_WATCH

  [_mockProxyClass stopMocking];
  _mockProxyClass = nil;

  [_mockMessaging stopMocking];
  _mockMessaging = nil;

  [_mockUserNotificationCenter stopMocking];
  _mockUserNotificationCenter = nil;

  _proxy = nil;
  [super tearDown];
}

#pragma mark - Method Swizzling Tests
#if !TARGET_OS_WATCH  // TODO(chliangGoogle) Figure out why WKExtension is not recognized here.
- (void)testSwizzlingNonAppDelegate {
  RandomObject *invalidAppDelegate = [[RandomObject alloc] init];
  [[GULAppDelegateSwizzler sharedApplication]
      setDelegate:(id<GULApplicationDelegate>)invalidAppDelegate];
  [self.proxy swizzleMethodsIfPossible];

  OCMReject([self.mockMessaging appDidReceiveMessage:[OCMArg any]]);

  [invalidAppDelegate application:[GULAppDelegateSwizzler sharedApplication]
      didReceiveRemoteNotification:@{}];
}

#if !TARGET_OS_OSX
- (void)testSwizzledIncompleteAppDelegateRemoteNotificationMethod {
  XCTestExpectation *expectation = [self expectationWithDescription:@"completion"];
  IncompleteAppDelegate *incompleteAppDelegate = [[IncompleteAppDelegate alloc] init];
  [[GULAppDelegateSwizzler sharedApplication] setDelegate:incompleteAppDelegate];
  [self.proxy swizzleMethodsIfPossible];

  NSDictionary *notification = @{@"test" : @""};
  OCMExpect([self.mockMessaging appDidReceiveMessage:notification]);

  [incompleteAppDelegate application:[GULAppDelegateSwizzler sharedApplication]
        didReceiveRemoteNotification:notification
              fetchCompletionHandler:^(UIBackgroundFetchResult result) {
                [expectation fulfill];
              }];

  [self.mockMessaging verify];
  [self waitForExpectationsWithTimeout:0.5 handler:nil];
}
#endif  // !TARGET_OS_OSX

// This test demonstrates the difference between Firebase 10 and 11. In 10 and earlier the
// swizzler inserts the old `didReceiveRemoteNotification` method. In 11, the new.
- (void)testIncompleteAppDelegateRemoteNotificationWithFetchHandlerMethod {
  IncompleteAppDelegate *incompleteAppDelegate = [[IncompleteAppDelegate alloc] init];
  [[GULAppDelegateSwizzler sharedApplication] setDelegate:incompleteAppDelegate];
  [self.proxy swizzleMethodsIfPossible];

#if TARGET_OS_IOS || TARGET_OS_TV || TARGET_OS_VISION
  SEL remoteNotificationWithFetchHandler =
      @selector(application:didReceiveRemoteNotification:fetchCompletionHandler:);
  XCTAssertTrue([incompleteAppDelegate respondsToSelector:remoteNotificationWithFetchHandler]);
#endif  // TARGET_OS_IOS || TARGET_OS_TV || TARGET_OS_VISION

  SEL remoteNotification = @selector(application:didReceiveRemoteNotification:);
  XCTAssertFalse([incompleteAppDelegate respondsToSelector:remoteNotification]);
}

- (void)testSwizzledAppDelegateRemoteNotificationMethods {
  FakeAppDelegate *appDelegate = [[FakeAppDelegate alloc] init];
  [[GULAppDelegateSwizzler sharedApplication] setDelegate:appDelegate];
  [self.proxy swizzleMethodsIfPossible];

  // Test application:didReceiveRemoteNotification:fetchCompletionHandler:
#if TARGET_OS_IOS || TARGET_OS_TV || TARGET_OS_VISION
  NSDictionary *notification = @{@"test" : @""};
  // Verify our swizzled method was called
  OCMExpect([self.mockMessaging appDidReceiveMessage:notification]);

  [appDelegate application:[GULAppDelegateSwizzler sharedApplication]
      didReceiveRemoteNotification:notification
            fetchCompletionHandler:^(UIBackgroundFetchResult result) {
              XCTAssertEqual(result, UIBackgroundFetchResultNewData);
            }];

  // Verify our original method was called
  XCTAssertTrue(appDelegate.remoteNotificationWithFetchHandlerWasCalled);

  [self.mockMessaging verify];
#endif  // TARGET_OS_IOS || TARGET_OS_TV || TARGET_OS_VISION

  // Verify application:didRegisterForRemoteNotificationsWithDeviceToken:
  NSData *deviceToken = [NSData data];

  OCMExpect([self.mockMessaging setAPNSToken:deviceToken]);

  [appDelegate application:[GULAppDelegateSwizzler sharedApplication]
      didRegisterForRemoteNotificationsWithDeviceToken:deviceToken];

  XCTAssertEqual(appDelegate.deviceToken, deviceToken);
  [self.mockMessaging verify];

  // Verify application:didFailToRegisterForRemoteNotificationsWithError:
  NSError *error = [NSError errorWithDomain:@"tests" code:-1 userInfo:nil];

  [appDelegate application:[GULAppDelegateSwizzler sharedApplication]
      didFailToRegisterForRemoteNotificationsWithError:error];

  XCTAssertEqual(appDelegate.registerForRemoteNotificationsError, error);
}

// Regression test for https://github.com/firebase/firebase-ios-sdk/issues/13566: with a SwiftUI
// `UIApplicationDelegateAdaptor`, the app's own delegate stopped receiving the remote notification
// callbacks once Messaging swizzled the App Delegate.
- (void)testSwizzledForwardingAppDelegateRemoteNotificationMethods {
  FakeAppDelegate *fallbackDelegate = [[FakeAppDelegate alloc] init];
  ForwardingAppDelegate *appDelegate = [[ForwardingAppDelegate alloc] init];
  appDelegate.fallbackDelegate = fallbackDelegate;
  [[GULAppDelegateSwizzler sharedApplication] setDelegate:appDelegate];
  [self.proxy swizzleMethodsIfPossible];

  // Test application:didReceiveRemoteNotification:fetchCompletionHandler:
#if TARGET_OS_IOS || TARGET_OS_TV || TARGET_OS_VISION
  NSDictionary *notification = @{@"test" : @""};
  OCMExpect([self.mockMessaging appDidReceiveMessage:notification]);
  XCTestExpectation *fetchCompletion = [self expectationWithDescription:@"fetch completion"];

  [appDelegate application:[GULAppDelegateSwizzler sharedApplication]
      didReceiveRemoteNotification:notification
            fetchCompletionHandler:^(UIBackgroundFetchResult result) {
              // The app's delegate reports new data and Messaging reports none.
              XCTAssertEqual(result, UIBackgroundFetchResultNewData);
              [fetchCompletion fulfill];
            }];

  XCTAssertTrue(fallbackDelegate.remoteNotificationWithFetchHandlerWasCalled);
  [self.mockMessaging verify];
  [self waitForExpectations:@[ fetchCompletion ] timeout:1];
#endif  // TARGET_OS_IOS || TARGET_OS_TV || TARGET_OS_VISION

  // Test application:didRegisterForRemoteNotificationsWithDeviceToken:
  NSData *deviceToken = [@"token" dataUsingEncoding:NSUTF8StringEncoding];
  OCMExpect([self.mockMessaging setAPNSToken:deviceToken]);

  [appDelegate application:[GULAppDelegateSwizzler sharedApplication]
      didRegisterForRemoteNotificationsWithDeviceToken:deviceToken];

  XCTAssertEqual(fallbackDelegate.deviceToken, deviceToken);
  [self.mockMessaging verify];

  // Test application:didFailToRegisterForRemoteNotificationsWithError:
  NSError *error = [NSError errorWithDomain:@"tests" code:-1 userInfo:nil];

  [appDelegate application:[GULAppDelegateSwizzler sharedApplication]
      didFailToRegisterForRemoteNotificationsWithError:error];

  XCTAssertEqual(fallbackDelegate.registerForRemoteNotificationsError, error);
}
#endif  // !TARGET_OS_WATCH

- (void)testListeningForDelegateChangesOnInvalidUserNotificationCenter {
  XCTSkip(@"https://github.com/firebase/firebase-ios-sdk/issues/14922");
  RandomObject *invalidNotificationCenter = [[RandomObject alloc] init];
  OCMStub([self.mockUserNotificationCenter currentNotificationCenter])
      .andReturn(invalidNotificationCenter);
  [self.proxy swizzleMethodsIfPossible];

  OCMReject([self.mockMessaging appDidReceiveMessage:[OCMArg any]]);

  [(id<UNUserNotificationCenterDelegate>)invalidNotificationCenter.delegate
       userNotificationCenter:self.mockUserNotificationCenter
      willPresentNotification:[UNNotification alloc]
        withCompletionHandler:^(UNNotificationPresentationOptions options){
        }];
}

- (void)testSwizzlingInvalidUserNotificationCenterDelegate {
  RandomObject *invalidDelegate = [[RandomObject alloc] init];
  OCMStub([self.mockUserNotificationCenter delegate]).andReturn(invalidDelegate);
  [self.proxy swizzleMethodsIfPossible];

  OCMReject([self.mockMessaging appDidReceiveMessage:[OCMArg any]]);

  [invalidDelegate userNotificationCenter:self.mockUserNotificationCenter
                  willPresentNotification:[UNNotification alloc]
                    withCompletionHandler:^(UNNotificationPresentationOptions options){
                    }];
}

// Use a fake delegate that doesn't actually implement the needed delegate method.
// Our swizzled method should not be called.

- (void)testIncompleteUserNotificationCenterDelegateMethod {
  IncompleteUserNotificationCenterDelegate *delegate =
      [[IncompleteUserNotificationCenterDelegate alloc] init];
  OCMStub([self.mockUserNotificationCenter delegate]).andReturn(delegate);
  [self.proxy swizzleMethodsIfPossible];
  // Because the incomplete delete does not implement either of the optional delegate methods, we
  // should swizzle nothing. If we had swizzled them, then respondsToSelector: would return YES
  // even though the delegate does not implement the methods.
  SEL willPresentSelector =
      @selector(userNotificationCenter:willPresentNotification:withCompletionHandler:);
  XCTAssertFalse([delegate respondsToSelector:willPresentSelector]);
  SEL didReceiveResponseSelector =
      @selector(userNotificationCenter:didReceiveNotificationResponse:withCompletionHandler:);
  XCTAssertFalse([delegate respondsToSelector:didReceiveResponseSelector]);
}

// Use an object that does actually implement the optional methods. Both should be called.
- (void)testSwizzledUserNotificationsCenterDelegate {
#if !TARGET_OS_TV
  FakeUserNotificationCenterDelegate *delegate = [[FakeUserNotificationCenterDelegate alloc] init];
  OCMStub([self.mockUserNotificationCenter delegate]).andReturn(delegate);
  [self.proxy swizzleMethodsIfPossible];

  NSDictionary *message = @{@"message" : @""};

  // Verify userNotificationCenter:willPresentNotification:withCompletionHandler:
  OCMExpect([self.mockMessaging appDidReceiveMessage:message]);
  // Invoking delegate method should also invoke our swizzled method
  // The swizzled method uses the +sharedProxy, which should be
  // returning our proxy.
  // Use non-nil, proper classes, otherwise our SDK bails out.
  [delegate userNotificationCenter:self.mockUserNotificationCenter
           willPresentNotification:[self userNotificationWithMessage:message]
             withCompletionHandler:^(UNNotificationPresentationOptions options){
             }];

  // Verify our original method was called
  XCTAssertTrue(delegate.willPresentWasCalled);

  // Verify our swizzled method was called
  [self.mockMessaging verify];

  // Verify userNotificationCenter:didReceiveNotificationResponse:withCompletionHandler:
  OCMExpect([self.mockMessaging appDidReceiveMessage:message]);
  [delegate userNotificationCenter:self.mockUserNotificationCenter
      didReceiveNotificationResponse:[self userNotificationResponseWithMessage:message]
               withCompletionHandler:^{
               }];

  // Verify our original method was called
  XCTAssertTrue(delegate.didReceiveResponseWasCalled);

  // Verify our swizzled method was called
  [self.mockMessaging verify];
#endif  // !TARGET_OS_TV
}

- (id)userNotificationResponseWithMessage:(NSDictionary *)message {
#if !TARGET_OS_TV
  // Stub out: response.[mock notification above]
  id mockNotificationResponse = OCMClassMock([UNNotificationResponse class]);
  id mockNotification = [self userNotificationWithMessage:message];
  OCMStub([mockNotificationResponse notification]).andReturn(mockNotification);
  return mockNotificationResponse;
#endif  // !TARGET_OS_TV
  return nil;
}

- (UNNotification *)userNotificationWithMessage:(NSDictionary *)message {
  UNMutableNotificationContent *content = [[UNMutableNotificationContent alloc] init];
#if !TARGET_OS_TV
  content.userInfo = message;
#endif  // !TARGET_OS_TV
  id notificationRequest = OCMClassMock([UNNotificationRequest class]);
  OCMStub([notificationRequest content]).andReturn(content);
  id notification = OCMClassMock([UNNotification class]);
  OCMStub([notification request]).andReturn(notificationRequest);
  return notification;
}

@end
