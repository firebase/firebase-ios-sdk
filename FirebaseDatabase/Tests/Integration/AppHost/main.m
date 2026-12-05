/*
 * Copyright 2026 Google LLC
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

// App host for the integration tests. The app host that CocoaPods generates
// doesn't adopt the UIScene life cycle, so apps built with the iOS 27 SDK exit
// at launch. This one creates its window from a scene delegate.

#import <TargetConditionals.h>

#if TARGET_OS_OSX

#import <Cocoa/Cocoa.h>

int main(int argc, const char *argv[]) {
  return NSApplicationMain(argc, argv);
}

#else

#import <UIKit/UIKit.h>

@interface FIRDatabaseTestHostSceneDelegate : UIResponder <UIWindowSceneDelegate>
@property(nonatomic, strong) UIWindow *window;
@end

@implementation FIRDatabaseTestHostSceneDelegate

- (void)scene:(UIScene *)scene
    willConnectToSession:(UISceneSession *)session
                 options:(UISceneConnectionOptions *)connectionOptions {
  self.window = [[UIWindow alloc] initWithWindowScene:(UIWindowScene *)scene];
  self.window.rootViewController = [[UIViewController alloc] init];
  [self.window makeKeyAndVisible];
}

@end

@interface FIRDatabaseTestHostAppDelegate : UIResponder <UIApplicationDelegate>
@end

@implementation FIRDatabaseTestHostAppDelegate

- (UISceneConfiguration *)application:(UIApplication *)application
    configurationForConnectingSceneSession:(UISceneSession *)connectingSceneSession
                                   options:(UISceneConnectionOptions *)options {
  UISceneConfiguration *configuration =
      [[UISceneConfiguration alloc] initWithName:nil sessionRole:connectingSceneSession.role];
  configuration.delegateClass = [FIRDatabaseTestHostSceneDelegate class];
  return configuration;
}

@end

int main(int argc, char *argv[]) {
  @autoreleasepool {
    return UIApplicationMain(argc, argv, nil,
                             NSStringFromClass([FIRDatabaseTestHostAppDelegate class]));
  }
}

#endif  // TARGET_OS_OSX
