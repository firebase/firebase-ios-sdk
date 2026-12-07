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

#import <Foundation/Foundation.h>

@class FIRDocumentSnapshot;
@class FIRQuerySnapshot;

NS_ASSUME_NONNULL_BEGIN

/** The Cloud Firestore error domain. */
FOUNDATION_EXPORT NSErrorDomain const FIRFirestoreErrorDomain NS_SWIFT_NAME(FirestoreErrorDomain);

/** Constant indicating an unlimited cache size. */
FOUNDATION_EXPORT const int64_t
    kFIRFirestoreCacheSizeUnlimited NS_SWIFT_NAME(FirestoreCacheSizeUnlimited);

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

NS_ASSUME_NONNULL_END
