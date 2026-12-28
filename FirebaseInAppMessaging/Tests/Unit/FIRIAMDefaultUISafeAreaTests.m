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

#import <TargetConditionals.h>
#if TARGET_OS_IOS

#import <OCMock/OCMock.h>
#import <UIKit/UIKit.h>
#import <XCTest/XCTest.h>

#import "FirebaseInAppMessaging/Sources/DefaultUI/FIRIAMDefaultDisplayImpl.h"
#import "FirebaseInAppMessaging/Sources/DefaultUI/ImageOnly/FIRIAMImageOnlyViewController.h"
#import "FirebaseInAppMessaging/Sources/DefaultUI/Modal/FIRIAMModalViewController.h"
#import "FirebaseInAppMessaging/Sources/Private/Util/FIRIAMTimeFetcher.h"
#import "FirebaseInAppMessaging/Sources/Public/FirebaseInAppMessaging/FIRInAppMessagingRendering.h"

@interface FIRIAMDefaultDisplayImpl (SafeAreaTesting)
+ (NSBundle *)getViewResourceBundle;
@end

@interface FIRIAMImageOnlyViewController (SafeAreaTesting)
- (UIButton *)closeButton;
@end

@interface FIRIAMModalViewController (SafeAreaTesting)
- (UIButton *)closeButton;
@end

/// Tests that the default UI keeps the close button of image-only and modal messages inside the
/// safe area (#17303).
///
/// Each test lays out the real storyboard view controller in a window of a fixed size, adds safe
/// area insets with `additionalSafeAreaInsets` (for example, a status bar on the right edge, as on
/// the outer display of iPhone Duo), and forces the size classes. The window is shown on the
/// simulator's screen, so the device's own insets also apply. The assertions use the view's
/// resulting safe area, so they hold on any simulator.
@interface FIRIAMDefaultUISafeAreaTests : XCTestCase
@property(nonatomic) UIWindow *window;
@end

@implementation FIRIAMDefaultUISafeAreaTests

- (void)tearDown {
  self.window.hidden = YES;
  self.window.rootViewController = nil;
  self.window = nil;
  [super tearDown];
}

#pragma mark - Helpers

/// Returns PNG data for a solid image of the given size, in pixels.
+ (NSData *)imageDataWithSize:(CGSize)size {
  UIGraphicsImageRendererFormat *format = [UIGraphicsImageRendererFormat defaultFormat];
  format.scale = 1;
  UIGraphicsImageRenderer *renderer = [[UIGraphicsImageRenderer alloc] initWithSize:size
                                                                             format:format];
  return [renderer PNGDataWithActions:^(UIGraphicsImageRendererContext *_Nonnull context) {
    [UIColor.cyanColor setFill];
    [context fillRect:CGRectMake(0, 0, size.width, size.height)];
  }];
}

+ (FIRInAppMessagingImageData *)imageDataObjectWithSize:(CGSize)size {
  return [[FIRInAppMessagingImageData alloc] initWithImageURL:@"https://example.com/image.png"
                                                    imageData:[self imageDataWithSize:size]];
}

/// Shows `viewController` as the child of a container that fills a window of `windowSize`, adds
/// `additionalInsets` to its safe area, applies the given size classes, and lays it out.
- (void)layOutViewController:(UIViewController *)viewController
                  windowSize:(CGSize)windowSize
            additionalInsets:(UIEdgeInsets)additionalInsets
         horizontalSizeClass:(UIUserInterfaceSizeClass)horizontalSizeClass
           verticalSizeClass:(UIUserInterfaceSizeClass)verticalSizeClass {
  UIViewController *container = [[UIViewController alloc] init];
  self.window =
      [[UIWindow alloc] initWithFrame:CGRectMake(0, 0, windowSize.width, windowSize.height)];
  self.window.rootViewController = container;
  self.window.hidden = NO;

  [container addChildViewController:viewController];
  viewController.view.frame = container.view.bounds;
  viewController.view.autoresizingMask =
      UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
  [container.view addSubview:viewController.view];
  [viewController didMoveToParentViewController:container];

  if (@available(iOS 17.0, *)) {
    viewController.traitOverrides.horizontalSizeClass = horizontalSizeClass;
    viewController.traitOverrides.verticalSizeClass = verticalSizeClass;
  } else {
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    UITraitCollection *traits = [UITraitCollection traitCollectionWithTraitsFromCollections:@[
      [UITraitCollection traitCollectionWithHorizontalSizeClass:horizontalSizeClass],
      [UITraitCollection traitCollectionWithVerticalSizeClass:verticalSizeClass],
    ]];
    [container setOverrideTraitCollection:traits forChildViewController:viewController];
#pragma clang diagnostic pop
  }
  viewController.additionalSafeAreaInsets = additionalInsets;

  // The modal view controller updates its constraints in viewDidLayoutSubviews, so lay out until
  // the layout settles.
  for (int i = 0; i < 3; i++) {
    [viewController.view setNeedsLayout];
    [self.window layoutIfNeeded];
  }

  UIEdgeInsets insets = viewController.view.safeAreaInsets;
  XCTAssertTrue(insets.top >= additionalInsets.top && insets.left >= additionalInsets.left &&
                    insets.bottom >= additionalInsets.bottom &&
                    insets.right >= additionalInsets.right,
                @"Test setup: safe area insets %@ don't include the additional insets %@",
                NSStringFromUIEdgeInsets(insets), NSStringFromUIEdgeInsets(additionalInsets));
}

- (void)assertButton:(UIButton *)button
    isInsideSafeAreaOfViewController:(UIViewController *)viewController {
  XCTAssertNotNil(button);
  UIView *view = viewController.view;
  CGRect safeAreaFrame = UIEdgeInsetsInsetRect(view.bounds, view.safeAreaInsets);
  CGRect buttonFrame = [button convertRect:button.bounds toView:view];
  XCTAssertTrue(CGRectContainsRect(safeAreaFrame, buttonFrame),
                @"Close button %@ is not inside the safe area %@", NSStringFromCGRect(buttonFrame),
                NSStringFromCGRect(safeAreaFrame));
}

- (FIRIAMImageOnlyViewController *)imageOnlyViewControllerWithImageSize:(CGSize)imageSize {
  NSBundle *resourceBundle = [FIRIAMDefaultDisplayImpl getViewResourceBundle];
  XCTAssertNotNil(resourceBundle);
  FIRInAppMessagingImageOnlyDisplay *message = [[FIRInAppMessagingImageOnlyDisplay alloc]
      initWithCampaignName:@"campaign"
                 imageData:[[self class] imageDataObjectWithSize:imageSize]
                 actionURL:nil
                   appData:nil];
  return [FIRIAMImageOnlyViewController
      instantiateViewControllerWithResourceBundle:resourceBundle
                                   displayMessage:message
                                  displayDelegate:OCMProtocolMock(
                                                      @protocol(FIRInAppMessagingDisplayDelegate))
                                      timeFetcher:[[FIRIAMTimerWithNSDate alloc] init]];
}

- (FIRIAMModalViewController *)modalViewController {
  NSBundle *resourceBundle = [FIRIAMDefaultDisplayImpl getViewResourceBundle];
  XCTAssertNotNil(resourceBundle);
  FIRInAppMessagingActionButton *actionButton =
      [[FIRInAppMessagingActionButton alloc] initWithButtonText:@"Take action"
                                                buttonTextColor:UIColor.blackColor
                                                backgroundColor:UIColor.yellowColor];
  FIRInAppMessagingModalDisplay *message = [[FIRInAppMessagingModalDisplay alloc]
      initWithCampaignName:@"campaign"
                 titleText:@"Title"
                  bodyText:@"Body"
                 textColor:UIColor.blackColor
           backgroundColor:UIColor.whiteColor
                 imageData:[[self class] imageDataObjectWithSize:CGSizeMake(1000, 1000)]
              actionButton:actionButton
                 actionURL:[NSURL URLWithString:@"https://firebase.google.com"]
                   appData:nil];
  return [FIRIAMModalViewController
      instantiateViewControllerWithResourceBundle:resourceBundle
                                   displayMessage:message
                                  displayDelegate:OCMProtocolMock(
                                                      @protocol(FIRInAppMessagingDisplayDelegate))
                                      timeFetcher:[[FIRIAMTimerWithNSDate alloc] init]];
}

#pragma mark - Geometry

// The outer display of iPhone Duo, folded, which has a status bar on the right edge.
static const CGSize kDuoOuterDisplaySize = {466, 678};
static const UIEdgeInsets kRightEdgeStatusBarInsets = {0, 0, 0, 84};

// An iPhone in portrait, with a tall inset at the top.
static const CGSize kPortraitPhoneSize = {402, 874};
static const UIEdgeInsets kTallTopInsets = {62, 0, 0, 0};

// An iPhone in landscape, with the sensor housing on one side.
static const CGSize kLandscapePhoneSize = {874, 402};
static const UIEdgeInsets kLandscapeSideInsets = {0, 62, 0, 62};

#pragma mark - Image-only

- (void)testImageOnlyCloseButtonIsInsideSafeAreaWithStatusBarOnRightEdge {
  FIRIAMImageOnlyViewController *viewController =
      [self imageOnlyViewControllerWithImageSize:CGSizeMake(1000, 1000)];

  [self layOutViewController:viewController
                  windowSize:kDuoOuterDisplaySize
            additionalInsets:kRightEdgeStatusBarInsets
         horizontalSizeClass:UIUserInterfaceSizeClassCompact
           verticalSizeClass:UIUserInterfaceSizeClassRegular];

  [self assertButton:viewController.closeButton isInsideSafeAreaOfViewController:viewController];
}

- (void)testImageOnlyCloseButtonIsInsideSafeAreaForTallImageInPortrait {
  FIRIAMImageOnlyViewController *viewController =
      [self imageOnlyViewControllerWithImageSize:CGSizeMake(600, 2000)];

  [self layOutViewController:viewController
                  windowSize:kPortraitPhoneSize
            additionalInsets:kTallTopInsets
         horizontalSizeClass:UIUserInterfaceSizeClassCompact
           verticalSizeClass:UIUserInterfaceSizeClassRegular];

  [self assertButton:viewController.closeButton isInsideSafeAreaOfViewController:viewController];
}

- (void)testImageOnlyCloseButtonIsInsideSafeAreaForWideImageInLandscape {
  FIRIAMImageOnlyViewController *viewController =
      [self imageOnlyViewControllerWithImageSize:CGSizeMake(2000, 600)];

  [self layOutViewController:viewController
                  windowSize:kLandscapePhoneSize
            additionalInsets:kLandscapeSideInsets
         horizontalSizeClass:UIUserInterfaceSizeClassCompact
           verticalSizeClass:UIUserInterfaceSizeClassCompact];

  [self assertButton:viewController.closeButton isInsideSafeAreaOfViewController:viewController];
}

#pragma mark - Modal

- (void)testModalCloseButtonIsInsideSafeAreaWithStatusBarOnRightEdge {
  FIRIAMModalViewController *viewController = [self modalViewController];

  [self layOutViewController:viewController
                  windowSize:kDuoOuterDisplaySize
            additionalInsets:kRightEdgeStatusBarInsets
         horizontalSizeClass:UIUserInterfaceSizeClassCompact
           verticalSizeClass:UIUserInterfaceSizeClassRegular];

  [self assertButton:viewController.closeButton isInsideSafeAreaOfViewController:viewController];
}

- (void)testModalCloseButtonIsInsideSafeAreaInPortrait {
  FIRIAMModalViewController *viewController = [self modalViewController];

  [self layOutViewController:viewController
                  windowSize:kPortraitPhoneSize
            additionalInsets:kTallTopInsets
         horizontalSizeClass:UIUserInterfaceSizeClassCompact
           verticalSizeClass:UIUserInterfaceSizeClassRegular];

  [self assertButton:viewController.closeButton isInsideSafeAreaOfViewController:viewController];
}

- (void)testModalCloseButtonIsInsideSafeAreaInLandscape {
  FIRIAMModalViewController *viewController = [self modalViewController];

  [self layOutViewController:viewController
                  windowSize:kLandscapePhoneSize
            additionalInsets:kLandscapeSideInsets
         horizontalSizeClass:UIUserInterfaceSizeClassCompact
           verticalSizeClass:UIUserInterfaceSizeClassCompact];

  [self assertButton:viewController.closeButton isInsideSafeAreaOfViewController:viewController];
}

@end

#endif  // TARGET_OS_IOS
