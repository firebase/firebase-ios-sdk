/*
 * Copyright 2018 Google
 *
 * Licensed under the Apache License, Version 2.0 (the "License");
 * you may not use this file except in compliance with the License.
 * You may obtain a copy of the License at
 *
 *      http://www.apache.org/licenses/LICENSE-2.0
 *
 * Unless required by applicable law or agreed to in writing, software
 * distributed under the License is distributed on an "AS IS" BASIS,
 * WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
 * See the License for the specific language governing permissions and
 * limitations under the License.
 */

#include "Firestore/core/src/remote/connectivity_monitor_apple.h"

#if defined(__APPLE__)

#if TARGET_OS_IOS || TARGET_OS_TV || TARGET_OS_VISION
#import <UIKit/UIKit.h>
#endif

#include <cstdlib>

#include <algorithm>

#include "Firestore/core/src/util/hard_assert.h"
#include "Firestore/core/src/util/log.h"
#include "absl/memory/memory.h"

namespace firebase {
namespace firestore {
namespace remote {

namespace {

using NetworkStatus = ConnectivityMonitor::NetworkStatus;
using util::AsyncQueue;

NetworkStatus ToNetworkStatus(nw_path_t path) {
  nw_path_status_t status = nw_path_get_status(path);
  if (status != nw_path_status_satisfied) {
    return NetworkStatus::Unavailable;
  }

#if TARGET_OS_IPHONE || TARGET_OS_VISION
  if (nw_path_uses_interface_type(path, nw_interface_type_cellular)) {
    return NetworkStatus::AvailableViaCellular;
  }
#endif
  return NetworkStatus::Available;
}

ConnectivityMonitorApple::PathSnapshot ExtractPathSnapshot(nw_path_t path) {
  ConnectivityMonitorApple::PathSnapshot snapshot;
  snapshot.status = ToNetworkStatus(path);
  snapshot.has_ipv4 = nw_path_has_ipv4(path);
  snapshot.has_ipv6 = nw_path_has_ipv6(path);
  snapshot.has_dns = nw_path_has_dns(path);

  auto* interfaces = &snapshot.interfaces;
  nw_path_enumerate_interfaces(path, ^bool(nw_interface_t interface) {
    interfaces->emplace_back(
        nw_interface_get_index(interface),
        static_cast<int>(nw_interface_get_type(interface)));
    return true;
  });
  std::sort(snapshot.interfaces.begin(), snapshot.interfaces.end());

  auto* gateways = &snapshot.gateways;
  nw_path_enumerate_gateways(path, ^bool(nw_endpoint_t endpoint) {
    char* address = nw_endpoint_copy_address_string(endpoint);
    if (address != nullptr) {
      gateways->emplace_back(address);
      std::free(address);
    }
    return true;
  });
  std::sort(snapshot.gateways.begin(), snapshot.gateways.end());

  return snapshot;
}

}  // namespace

ConnectivityMonitorApple::ConnectivityMonitorApple(
    const std::shared_ptr<AsyncQueue>& worker_queue)
    : ConnectivityMonitor{worker_queue}, state_{std::make_shared<State>()} {
  HARD_ASSERT(this->queue()->IsCurrentQueue(),
              "ConnectivityMonitorApple must be constructed on its AsyncQueue. "
              "See class comment for why.");

  monitor_ = nw_path_monitor_create();
  if (!monitor_) {
    LOG_DEBUG("Failed to create network monitor.");
    return;
  }

  dispatch_queue_attr_t attrs = dispatch_queue_attr_make_with_qos_class(
      DISPATCH_QUEUE_SERIAL, QOS_CLASS_UTILITY,
      DISPATCH_QUEUE_PRIORITY_DEFAULT);
  monitor_queue_ = dispatch_queue_create(
      "com.google.firebase.firestore.network.monitor", attrs);

  nw_path_monitor_set_queue(monitor_, monitor_queue_);

  std::weak_ptr<State> weak_state = state_;
  std::weak_ptr<AsyncQueue> weak_queue = queue();

  nw_path_monitor_set_update_handler(monitor_, ^(nw_path_t path) {
    // Do not hold a strong ref to State across Enqueue. If this block held a
    // strong ref, ~ConnectivityMonitorApple() could run to completion on the
    // worker queue while the ref was still alive, and the enqueued inner lambda
    // would then see weak_state as not expired and dereference a freed
    // raw_this.
    if (weak_state.expired()) return;
    auto q = weak_queue.lock();
    if (!q) return;
    auto snapshot = ExtractPathSnapshot(path);
    q->Enqueue([raw_this = this, weak_state, snapshot = std::move(snapshot)]() {
      // Reliable because this lambda and the destructor run on the same
      // serial AsyncQueue.
      if (weak_state.expired()) return;

      raw_this->HandlePathUpdate(snapshot);
    });
  });

  nw_path_monitor_start(monitor_);

#if TARGET_OS_IOS || TARGET_OS_TV || TARGET_OS_VISION
  this->observer_ = [[NSNotificationCenter defaultCenter]
      addObserverForName:UIApplicationWillEnterForegroundNotification
                  object:nil
                   queue:[NSOperationQueue mainQueue]
              usingBlock:^(NSNotification* note) {
                (void)note;
                // Do not hold a strong ref to State across Enqueue. Like the
                // update handler above, this block is not synchronized with
                // the destructor, so it must not extend State's lifetime.
                if (weak_state.expired()) return;
                auto q = weak_queue.lock();
                if (!q) return;

                q->Enqueue([raw_this = this, weak_state] {
                  // Reliable because this lambda and the destructor run on the
                  // same serial AsyncQueue (see update handler above).
                  if (weak_state.expired()) return;

                  if (raw_this->current_status().has_value() &&
                      raw_this->current_status().value() !=
                          NetworkStatus::Unavailable) {
                    raw_this->InvokeRecoveryCallbacks();
                  }
                });
              }];
#endif
}

ConnectivityMonitorApple::~ConnectivityMonitorApple() {
  HARD_ASSERT(this->queue()->IsCurrentQueue(),
              "ConnectivityMonitorApple must be destroyed on its AsyncQueue. "
              "See class comment for why.");

#if TARGET_OS_IOS || TARGET_OS_TV || TARGET_OS_VISION
  if (this->observer_) {
    [[NSNotificationCenter defaultCenter] removeObserver:this->observer_];
    this->observer_ = nil;
  }
#endif

  if (monitor_) {
    // Precondition: monitor_ is non-null and was started successfully
    // by the constructor. Both implied by reaching this point.
    nw_path_monitor_cancel(monitor_);
  }

  state_.reset();
  monitor_ = nullptr;
  monitor_queue_ = nullptr;
}

void ConnectivityMonitorApple::HandlePathUpdate(const PathSnapshot& snapshot) {
  HARD_ASSERT(this->queue()->IsCurrentQueue(),
              "HandlePathUpdate must be called on the AsyncQueue.");

  if (!current_status().has_value()) {
    SetInitialStatus(snapshot.status);
    last_path_ = snapshot;
    return;
  }

  if (snapshot.status != current_status().value()) {
    last_path_ = snapshot;
    InvokeCallbacks(snapshot.status);
    return;
  }

  if (snapshot.status != NetworkStatus::Unavailable &&
      (!last_path_.has_value() || *last_path_ != snapshot)) {
    last_path_ = snapshot;
    InvokeRecoveryCallbacks();
  }
}

std::unique_ptr<ConnectivityMonitor> ConnectivityMonitor::Create(
    const std::shared_ptr<AsyncQueue>& worker_queue) {
  return absl::make_unique<ConnectivityMonitorApple>(worker_queue);
}

}  // namespace remote
}  // namespace firestore
}  // namespace firebase

#endif  // defined(__APPLE__)
