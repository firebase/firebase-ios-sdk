#import <Foundation/Foundation.h>

@class FIRDocumentSnapshot;
@class FIRQuerySnapshot;

NS_ASSUME_NONNULL_BEGIN

/** The Cloud Firestore error domain. */
FOUNDATION_EXPORT NSErrorDomain const FIRFirestoreErrorDomain NS_SWIFT_NAME(FirestoreErrorDomain);

/** Constant indicating an unlimited cache size. */
FOUNDATION_EXPORT const int64_t kFIRFirestoreCacheSizeUnlimited
    NS_SWIFT_NAME(FirestoreCacheSizeUnlimited);

/** A block type used to handle document snapshot updates. */
typedef void (^FIRDocumentSnapshotBlock)(FIRDocumentSnapshot *_Nullable snapshot,
                                         NSError *_Nullable error)
    NS_SWIFT_UNAVAILABLE("Use Swift's closure syntax instead.");

/** A block type used to handle query snapshot updates. */
typedef void (^FIRQuerySnapshotBlock)(FIRQuerySnapshot *_Nullable snapshot,
                                      NSError *_Nullable error)
    NS_SWIFT_UNAVAILABLE("Use Swift's closure syntax instead.");

/** A handle associated with registered bundle load observers. */
typedef NSInteger FIRLoadBundleObserverHandle NS_SWIFT_NAME(LoadBundleObserverHandle);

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

/**
 * Internal Objective-C exception trampoline that always executes `finallyBlock`, even when `body`
 * unwinds via an Objective-C `NSException` (which bypasses Swift `defer`).
 */
FOUNDATION_EXPORT void _FSTInvokeWithObjCFinally(void (^NS_NOESCAPE body)(void),
                                                 void (^NS_NOESCAPE finallyBlock)(void));

/**
 * Internal Objective-C exception trampoline that catches any `NSException` thrown by `body` and
 * returns `NO` with the caught exception stored in `outException`.
 */
FOUNDATION_EXPORT BOOL _FSTInvokeCatchingObjCException(
    void (^NS_NOESCAPE body)(void), NSException *_Nullable *_Nullable outException);

/**
 * Internal helper that wraps `setHost:` and `setDispatchQueue:` on `FIRFirestoreSettings` so
 * Objective-C callers passing `nil` raise `FIRInvalidArgumentException` while preserving
 * `nonnull` header annotations.
 */
FOUNDATION_EXPORT void _FSTInstallSettingsNilGuards(Class settingsClass);

NS_ASSUME_NONNULL_END
