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

#import <XCTest/XCTest.h>

#import "FirebaseDatabase/Sources/Core/FServerValues.h"
#import "FirebaseDatabase/Sources/Public/FirebaseDatabase/FIRServerValue.h"
#import "FirebaseDatabase/Sources/Snapshot/FLeafNode.h"
#import "FirebaseDatabase/Sources/Snapshot/FSnapshotUtilities.h"

@interface FServerValuesTest : XCTestCase
@end

@implementation FServerValuesTest

- (id)resolveIncrement:(NSNumber *)delta onto:(id)existing {
  id<FNode> node = [FSnapshotUtilities nodeFrom:[FIRServerValue increment:delta]];
  id<FNode> resolved =
      [FServerValues resolveDeferredValueSnapshot:node
                                     withExisting:[FSnapshotUtilities nodeFrom:existing]
                                     serverValues:@{}];
  return [resolved val];
}

// -doubleValue of a compile-time NSNumber literal greater than LLONG_MAX treats
// the value as signed, so @(ULLONG_MAX).doubleValue is -1.
- (void)testIncrementByUnsignedLiteralAboveLongMax {
  NSNumber *result = [self resolveIncrement:@((unsigned long long)ULLONG_MAX) onto:@1];
  XCTAssertEqualObjects(result, @((double)ULLONG_MAX + 1));
  XCTAssertEqual(strcmp(result.objCType, @encode(double)), 0);
}

- (void)testIncrementUnsignedLiteralAboveLongMax {
  NSNumber *result = [self resolveIncrement:@1 onto:@(9223372036854775808ULL)];
  XCTAssertEqualObjects(result, @(9223372036854775808.0 + 1));
}

- (void)testIncrementOverflowBecomesDouble {
  NSNumber *result = [self resolveIncrement:@(LONG_MAX) onto:@1];
  XCTAssertEqualObjects(result, @(LONG_MAX + 1.0));
  XCTAssertEqual(strcmp(result.objCType, @encode(double)), 0);
}

- (void)testIncrementWithoutOverflowStaysInteger {
  NSNumber *result = [self resolveIncrement:@2 onto:@40];
  XCTAssertEqualObjects(result, @42);
  XCTAssertNotEqual(strcmp(result.objCType, @encode(double)), 0);
}

@end
