#import <FirebaseFirestore/FirebaseFirestore.h>

#ifdef __cplusplus
#include <memory>

namespace firebase {
namespace firestore {
namespace util {

enum class TimerId {
  All,
  ListenStreamConnectionBackoff,
  ListenStreamIdle,
  WriteStreamConnectionBackoff,
  WriteStreamIdle,
  HealthCheckTimeout,
  OnlineStateTimeout,
  GarbageCollection,
  RetryTransaction,
  IndexBackfill,
};

struct TestWorkerQueueProxy {
  void SkipDelaysForTimerId(TimerId) {}
};

}  // namespace util
}  // namespace firestore
}  // namespace firebase

@interface FIRFirestore (TestWorkerQueue)
- (firebase::firestore::util::TestWorkerQueueProxy *)workerQueue;
@end
#endif
