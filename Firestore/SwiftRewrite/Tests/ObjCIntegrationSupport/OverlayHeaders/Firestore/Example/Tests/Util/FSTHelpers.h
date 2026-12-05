#import <Foundation/Foundation.h>
#import <XCTest/XCTest.h>
#import <FirebaseFirestore/FIRGeoPoint.h>

NS_ASSUME_NONNULL_BEGIN

#define FSTAssertComparisons(values)                                                               \
  do {                                                                                             \
    for (NSUInteger i = 0; i < [values count]; i++) {                                              \
      for (id left in values[i]) {                                                                 \
        for (NSUInteger j = 0; j < [values count]; j++) {                                          \
          for (id right in values[j]) {                                                            \
            NSComparisonResult expected = [@(i) compare:@(j)];                                     \
            NSComparisonResult result = [left compare:right];                                      \
            NSComparisonResult inverseResult = [right compare:left];                               \
            XCTAssertEqual(result, expected, @"comparing %@ with %@ at (%lu, %lu)", left, right,   \
                           (unsigned long)i, (unsigned long)j);                                    \
            XCTAssertEqual(inverseResult, -expected, @"comparing %@ with %@ at (%lu, %lu)", right, \
                           left, (unsigned long)j, (unsigned long)i);                              \
          }                                                                                        \
        }                                                                                          \
      }                                                                                            \
    }                                                                                              \
  } while (0)

static NSString *const kExceptionPrefix = @"FIRESTORE INTERNAL ASSERTION FAILED: ";

inline NSString *FSTRemoveExceptionPrefix(NSString *exception) {
  if ([exception hasPrefix:kExceptionPrefix]) {
    return [exception substringFromIndex:kExceptionPrefix.length];
  } else {
    return exception;
  }
}

inline NSString *FSTTakeMessagePrefix(NSString *exception, NSInteger length) {
  if ((NSInteger)exception.length < length) {
    return exception;
  }
  return [exception substringToIndex:length];
}

#define FSTAssertThrows(expression, exceptionReason, ...)               \
  do {                                                                  \
    BOOL didThrow = NO;                                                 \
    @try {                                                              \
      (void)(expression);                                               \
    } @catch (NSException *exception) {                                 \
      didThrow = YES;                                                   \
      XCTAssertEqualObjects(FSTRemoveExceptionPrefix(exception.reason), \
                            FSTRemoveExceptionPrefix(exceptionReason)); \
    }                                                                   \
    XCTAssertTrue(didThrow, ##__VA_ARGS__);                             \
  } while (0)

#define FSTAssertExceptionPrefix(expression, prefix, ...)                   \
  do {                                                                      \
    BOOL didThrow = NO;                                                     \
    @try {                                                                  \
      (void)(expression);                                                   \
    } @catch (NSException *exception) {                                     \
      didThrow = YES;                                                       \
      NSString *expectedMessage = FSTRemoveExceptionPrefix(prefix);         \
      NSString *actualMessage = FSTRemoveExceptionPrefix(exception.reason); \
      NSInteger length = expectedMessage.length;                            \
      XCTAssertEqualObjects(FSTTakeMessagePrefix(actualMessage, length),    \
                            FSTTakeMessagePrefix(expectedMessage, length)); \
    }                                                                       \
    XCTAssertTrue(didThrow, ##__VA_ARGS__);                                 \
  } while (0)

NSDate *FSTTestDate(int year, int month, int day, int hour, int minute, int second);
NSData *FSTTestData(int bytes, ...);
FIRGeoPoint *FSTTestGeoPoint(double latitude, double longitude);

NS_ASSUME_NONNULL_END
