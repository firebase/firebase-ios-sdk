#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/** The Cloud Firestore error domain. */
FOUNDATION_EXPORT NSErrorDomain const FIRFirestoreErrorDomain NS_SWIFT_NAME(FirestoreErrorDomain);

/** Constant indicating an unlimited cache size. */
FOUNDATION_EXPORT const int64_t kFIRFirestoreCacheSizeUnlimited
    NS_SWIFT_NAME(FirestoreCacheSizeUnlimited);

/** Error codes used by Cloud Firestore. */
typedef NS_ERROR_ENUM(FIRFirestoreErrorDomain, FIRFirestoreErrorCode){
  FIRFirestoreErrorCodeOK = 0,
  FIRFirestoreErrorCodeCancelled = 1,
  FIRFirestoreErrorCodeUnknown = 2,
  FIRFirestoreErrorCodeInvalidArgument = 3,
  FIRFirestoreErrorCodeDeadlineExceeded = 4,
  FIRFirestoreErrorCodeNotFound = 5,
  FIRFirestoreErrorCodeAlreadyExists = 6,
  FIRFirestoreErrorCodePermissionDenied = 7,
  FIRFirestoreErrorCodeResourceExhausted = 8,
  FIRFirestoreErrorCodeFailedPrecondition = 9,
  FIRFirestoreErrorCodeAborted = 10,
  FIRFirestoreErrorCodeOutOfRange = 11,
  FIRFirestoreErrorCodeUnimplemented = 12,
  FIRFirestoreErrorCodeInternal = 13,
  FIRFirestoreErrorCodeUnavailable = 14,
  FIRFirestoreErrorCodeDataLoss = 15,
  FIRFirestoreErrorCodeUnauthenticated = 16,
} NS_SWIFT_NAME(FirestoreErrorCode);

NS_ASSUME_NONNULL_END
