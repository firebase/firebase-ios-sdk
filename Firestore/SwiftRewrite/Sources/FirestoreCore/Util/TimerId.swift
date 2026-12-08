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

// Cross-SDK provenance:
//   C++:     Firestore/core/src/util/async_queue.h (`TimerId`)
//   Android: firebase-firestore/.../util/AsyncQueue.java (`TimerId`)
//   Web:     packages/firestore/src/util/async_queue.ts (`TimerId`)

import Foundation

/// Well-known delayed-operation identifiers matching `AsyncQueue.TimerId` across sibling SDKs.
public enum TimerId: String, Sendable, Equatable, CaseIterable {
  case all
  case listenStreamIdle = "listen_stream_idle"
  case listenStreamConnectionBackoff = "listen_stream_connection_backoff"
  case writeStreamIdle = "write_stream_idle"
  case writeStreamConnectionBackoff = "write_stream_connection_backoff"
  case healthCheckTimeout = "health_check_timeout"
  case onlineStateTimeout = "online_state_timeout"
  case garbageCollection = "garbage_collection"
  case retryTransaction = "retry_transaction"
  case indexBackfill = "index_backfill"
}
