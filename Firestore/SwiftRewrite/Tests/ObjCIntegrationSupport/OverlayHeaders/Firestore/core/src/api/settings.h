#ifndef FIRESTORE_SWIFTREWRITE_API_SETTINGS_H_
#define FIRESTORE_SWIFTREWRITE_API_SETTINGS_H_

#include <cstdint>

namespace firebase {
namespace firestore {
namespace api {

class Settings {
 public:
  static constexpr int64_t CacheSizeUnlimited = -1;
};

}  // namespace api
}  // namespace firestore
}  // namespace firebase

namespace api = firebase::firestore::api;

#endif
