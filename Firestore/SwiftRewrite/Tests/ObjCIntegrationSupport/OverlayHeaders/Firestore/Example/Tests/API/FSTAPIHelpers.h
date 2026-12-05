#import <FirebaseFirestore/FIRCollectionReference.h>
#import <FirebaseFirestore/FIRDocumentReference.h>
#import <FirebaseFirestore/FIRFirestore.h>

#include <string_view>

NS_ASSUME_NONNULL_BEGIN

FIRFirestore *FSTTestFirestore(void);
FIRCollectionReference *FSTTestCollectionRef(const char *path);
FIRDocumentReference *FSTTestDocRef(const char *path);

NS_ASSUME_NONNULL_END
