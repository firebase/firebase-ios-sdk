// Copyright 2020 Google LLC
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

#import <Foundation/Foundation.h>
#import <XCTest/XCTest.h>

#import <FirebaseCore/FIRApp.h>
#import <FirebaseCore/FIRVersion.h>

// The following two macros supply the incantation so that the C
// preprocessor does not try to parse the version as a floating
// point number. See
// https://www.guyrutenberg.com/2008/12/20/expanding-macros-into-string-constants-in-c/
#define STR(x) STR_EXPAND(x)
#define STR_EXPAND(x) #x

@interface VersionTest : XCTestCase
@end

@implementation VersionTest

- (void)testVersion {
  NSString *version = [NSString stringWithUTF8String:(const char *const)STR(FIR_VERSION)];
  XCTAssertEqualObjects(FIRApp.firebaseVersion, version);
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
  XCTAssertEqualObjects(FIRFirebaseVersion(), version);
#pragma clang diagnostic pop
}

// FirebaseCore/Swift/Sources/FirebaseVersion.swift will replace the `Firebase_VERSION` build
// setting as the version's source when FirebaseCore is implemented in Swift. Until then it isn't
// compiled, so check its literal here against the version in Package.swift.
- (void)testFirebaseVersionSwiftMatchesPackageVersion {
  NSString *version = [NSString stringWithUTF8String:(const char *const)STR(FIR_VERSION)];
  NSString *repoRoot = [[[NSString stringWithUTF8String:__FILE__] stringByDeletingLastPathComponent]
      stringByAppendingPathComponent:@"../.."];
  NSString *path =
      [repoRoot stringByAppendingPathComponent:@"FirebaseCore/Swift/Sources/FirebaseVersion.swift"];
  NSError *error;
  NSString *source = [NSString stringWithContentsOfFile:path
                                               encoding:NSUTF8StringEncoding
                                                  error:&error];
  XCTAssertNotNil(source, @"Can't read %@: %@", path, error);
  if (source == nil) {
    return;
  }
  NSRegularExpression *declaration =
      [NSRegularExpression regularExpressionWithPattern:@"^let firebaseVersion = \"([^\"]*)\"$"
                                                options:NSRegularExpressionAnchorsMatchLines
                                                  error:NULL];
  NSArray<NSTextCheckingResult *> *matches =
      [declaration matchesInString:source options:0 range:NSMakeRange(0, source.length)];
  XCTAssertEqual(matches.count, 1, @"Expected one `let firebaseVersion = \"...\"` line in %@",
                 path);
  if (matches.count != 1) {
    return;
  }
  XCTAssertEqualObjects([source substringWithRange:[matches.firstObject rangeAtIndex:1]], version);
}

@end
