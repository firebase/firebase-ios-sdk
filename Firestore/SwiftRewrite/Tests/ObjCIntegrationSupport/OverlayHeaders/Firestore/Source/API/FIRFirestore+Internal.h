#import <FirebaseFirestore/FirebaseFirestore.h>

#ifdef __cplusplus
#include <cstdint>
#include <memory>

extern "C" void FSTRunScheduledOperationsUntil(void *firestore, int32_t timerId);
extern "C" void FSTSkipDelaysForTimerId(void *firestore, int32_t timerId);

namespace firebase {
namespace firestore {
namespace util {

enum class TimerId : int32_t {
  All = 0,
  ListenStreamConnectionBackoff = 1,
  ListenStreamIdle = 2,
  WriteStreamConnectionBackoff = 3,
  WriteStreamIdle = 4,
  HealthCheckTimeout = 5,
  OnlineStateTimeout = 6,
  GarbageCollection = 7,
  RetryTransaction = 8,
  IndexBackfill = 9,
};

struct TestWorkerQueueProxy {
  void *firestorePtr = nullptr;

  void SkipDelaysForTimerId(TimerId timerId) {
    if (firestorePtr != nullptr) {
      FSTSkipDelaysForTimerId(firestorePtr, static_cast<int32_t>(timerId));
    }
  }

  void RunScheduledOperationsUntil(TimerId timerId) {
    if (firestorePtr != nullptr) {
      FSTRunScheduledOperationsUntil(firestorePtr, static_cast<int32_t>(timerId));
    }
  }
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
