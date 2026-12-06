#import <FirebaseFirestore/FirebaseFirestore.h>
#include <cstdint>

#ifdef __cplusplus
namespace firebase {
namespace firestore {
namespace api {

struct TestInternalCacheSettings {
  int64_t size_bytes_val;
  int64_t size_bytes() const { return size_bytes_val; }
};

}  // namespace api
}  // namespace firestore
}  // namespace firebase

@interface FIRPersistentCacheSettings (TestInternal)
- (firebase::firestore::api::TestInternalCacheSettings)internalSettings;
@end
#endif
