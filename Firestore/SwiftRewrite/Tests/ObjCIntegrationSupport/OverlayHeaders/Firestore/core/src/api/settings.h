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
