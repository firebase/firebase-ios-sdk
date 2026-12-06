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
  void RunScheduledOperationsUntil(TimerId) {}
};

}  // namespace util

namespace api {

struct TestClientProxy {
  bool terminated = false;
  bool is_terminated() const { return terminated; }
};

struct TestFirestoreWrappedProxy {
  TestClientProxy client_proxy;
  const TestClientProxy *client() const { return &client_proxy; }
};

}  // namespace api
}  // namespace firestore
}  // namespace firebase

@interface FIRFirestore (TestWorkerQueue)
- (firebase::firestore::util::TestWorkerQueueProxy *)workerQueue;
@property(nonatomic, readonly)
    std::shared_ptr<firebase::firestore::api::TestFirestoreWrappedProxy> wrapped;
@end
#endif
