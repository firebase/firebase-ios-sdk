/*
 * Copyright 2026 Google LLC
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

#include "Firestore/core/src/remote/remote_store.h"

#include <memory>
#include <string>
#include <utility>
#include <vector>

#include "Firestore/core/src/core/database_info.h"
#include "Firestore/core/src/core/query.h"
#include "Firestore/core/src/credentials/empty_credentials_provider.h"
#include "Firestore/core/src/credentials/user.h"
#include "Firestore/core/src/local/local_store.h"
#include "Firestore/core/src/local/memory_persistence.h"
#include "Firestore/core/src/local/query_engine.h"
#include "Firestore/core/src/local/target_data.h"
#include "Firestore/core/src/model/database_id.h"
#include "Firestore/core/src/model/document_key_set.h"
#include "Firestore/core/src/model/mutation_batch_result.h"
#include "Firestore/core/src/model/snapshot_version.h"
#include "Firestore/core/src/model/types.h"
#include "Firestore/core/src/remote/connectivity_monitor.h"
#include "Firestore/core/src/remote/datastore.h"
#include "Firestore/core/src/remote/firebase_metadata_provider.h"
#include "Firestore/core/src/remote/firebase_metadata_provider_noop.h"
#include "Firestore/core/src/remote/serializer.h"
#include "Firestore/core/src/remote/watch_change.h"
#include "Firestore/core/src/remote/watch_stream.h"
#include "Firestore/core/src/remote/write_stream.h"
#include "Firestore/core/src/util/async_queue.h"
#include "Firestore/core/src/util/status.h"
#include "Firestore/core/test/unit/testutil/async_testing.h"
#include "Firestore/core/test/unit/testutil/testutil.h"
#include "absl/memory/memory.h"
#include "gtest/gtest.h"

namespace firebase {
namespace firestore {
namespace remote {
namespace {

using core::DatabaseInfo;
using credentials::AppCheckCredentialsProvider;
using credentials::AuthCredentialsProvider;
using credentials::EmptyAppCheckCredentialsProvider;
using credentials::EmptyAuthCredentialsProvider;
using credentials::User;
using local::LocalStore;
using local::MemoryPersistence;
using local::QueryEngine;
using local::QueryPurpose;
using local::TargetData;
using model::BatchId;
using model::DatabaseId;
using model::DocumentKeySet;
using model::Mutation;
using model::MutationBatchResult;
using model::OnlineState;
using model::SnapshotVersion;
using model::TargetId;
using util::AsyncQueue;
using util::Status;

using NetworkStatus = ConnectivityMonitor::NetworkStatus;

class FakeConnectivityMonitor : public ConnectivityMonitor {
 public:
  explicit FakeConnectivityMonitor(
      const std::shared_ptr<AsyncQueue>& worker_queue)
      : ConnectivityMonitor{worker_queue} {
    SetInitialStatus(NetworkStatus::Available);
  }

  void set_status(NetworkStatus new_status) {
    MaybeInvokeCallbacks(new_status);
  }

  void trigger_recovery() {
    InvokeRecoveryCallbacks();
  }
};

class FakeWatchStream : public WatchStream {
 public:
  FakeWatchStream(
      const std::shared_ptr<AsyncQueue>& worker_queue,
      std::shared_ptr<AuthCredentialsProvider> auth_credentials,
      std::shared_ptr<AppCheckCredentialsProvider> app_check_credentials,
      Serializer serializer,
      GrpcConnection* grpc_connection,
      WatchStreamCallback* callback)
      : WatchStream{worker_queue,
                    std::move(auth_credentials),
                    std::move(app_check_credentials),
                    std::move(serializer),
                    grpc_connection,
                    callback},
        callback_{callback} {
  }

  void Start() override {
    open_ = true;
    ++start_count_;
    callback_->OnWatchStreamOpen();
  }

  void Stop() override {
    WatchStream::Stop();
    open_ = false;
    ++stop_count_;
  }

  bool IsStarted() const override {
    return open_;
  }

  bool IsOpen() const override {
    return open_;
  }

  void WatchQuery(const TargetData&) override {
  }

  void UnwatchTargetId(TargetId) override {
  }

  void DeliverWatchChange(const WatchChange& change,
                          const SnapshotVersion& version) {
    callback_->OnWatchStreamChange(change, version);
  }

  void Fail(const Status& error) {
    open_ = false;
    callback_->OnWatchStreamClose(error);
  }

  int start_count() const {
    return start_count_;
  }

  int stop_count() const {
    return stop_count_;
  }

 private:
  WatchStreamCallback* callback_ = nullptr;
  bool open_ = false;
  int start_count_ = 0;
  int stop_count_ = 0;
};

class FakeWriteStream : public WriteStream {
 public:
  FakeWriteStream(
      const std::shared_ptr<AsyncQueue>& worker_queue,
      std::shared_ptr<AuthCredentialsProvider> auth_credentials,
      std::shared_ptr<AppCheckCredentialsProvider> app_check_credentials,
      Serializer serializer,
      GrpcConnection* grpc_connection,
      WriteStreamCallback* callback)
      : WriteStream{worker_queue,
                    std::move(auth_credentials),
                    std::move(app_check_credentials),
                    std::move(serializer),
                    grpc_connection,
                    callback},
        callback_{callback} {
  }

  void Start() override {
    open_ = true;
    ++start_count_;
    callback_->OnWriteStreamOpen();
  }

  void Stop() override {
    WriteStream::Stop();
    open_ = false;
    SetHandshakeComplete(false);
    ++stop_count_;
  }

  bool IsStarted() const override {
    return open_;
  }

  bool IsOpen() const override {
    return open_;
  }

  void WriteHandshake() override {
    SetHandshakeComplete(true);
    callback_->OnWriteStreamHandshakeComplete();
  }

  void WriteMutations(const std::vector<Mutation>&) override {
  }

  int start_count() const {
    return start_count_;
  }

  int stop_count() const {
    return stop_count_;
  }

 private:
  WriteStreamCallback* callback_ = nullptr;
  bool open_ = false;
  int start_count_ = 0;
  int stop_count_ = 0;
};

class SpyDatastore : public Datastore {
 public:
  SpyDatastore(
      const DatabaseInfo& database_info,
      const std::shared_ptr<AsyncQueue>& worker_queue,
      std::shared_ptr<AuthCredentialsProvider> auth_credentials,
      std::shared_ptr<AppCheckCredentialsProvider> app_check_credentials,
      ConnectivityMonitor* connectivity_monitor,
      FirebaseMetadataProvider* firebase_metadata_provider)
      : Datastore{database_info,        worker_queue,
                  auth_credentials,     app_check_credentials,
                  connectivity_monitor, firebase_metadata_provider},
        database_info_{database_info},
        worker_queue_{worker_queue},
        auth_credentials_{std::move(auth_credentials)},
        app_check_credentials_{std::move(app_check_credentials)} {
  }

  std::shared_ptr<WatchStream> CreateWatchStream(
      WatchStreamCallback* callback) override {
    watch_stream_ = std::make_shared<FakeWatchStream>(
        worker_queue_, auth_credentials_, app_check_credentials_,
        Serializer{database_info_.database_id()}, grpc_connection(), callback);
    return watch_stream_;
  }

  std::shared_ptr<WriteStream> CreateWriteStream(
      WriteStreamCallback* callback) override {
    write_stream_ = std::make_shared<FakeWriteStream>(
        worker_queue_, auth_credentials_, app_check_credentials_,
        Serializer{database_info_.database_id()}, grpc_connection(), callback);
    return write_stream_;
  }

  void ResetChannelIfTransientFailure() override {
    ++reset_channel_count_;
  }

  int reset_channel_count() const {
    return reset_channel_count_;
  }

  FakeWatchStream* watch_stream() const {
    return watch_stream_.get();
  }

  FakeWriteStream* write_stream() const {
    return write_stream_.get();
  }

 private:
  DatabaseInfo database_info_;
  std::shared_ptr<AsyncQueue> worker_queue_;
  std::shared_ptr<AuthCredentialsProvider> auth_credentials_;
  std::shared_ptr<AppCheckCredentialsProvider> app_check_credentials_;
  std::shared_ptr<FakeWatchStream> watch_stream_;
  std::shared_ptr<FakeWriteStream> write_stream_;
  int reset_channel_count_ = 0;
};

class NoOpRemoteStoreCallback : public RemoteStoreCallback {
 public:
  void ApplyRemoteEvent(const RemoteEvent&) override {
  }
  void HandleRejectedListen(TargetId, Status) override {
  }
  void HandleSuccessfulWrite(MutationBatchResult) override {
  }
  void HandleRejectedWrite(BatchId, Status) override {
  }
  void HandleOnlineStateChange(OnlineState) override {
  }
  DocumentKeySet GetRemoteKeys(TargetId) const override {
    return DocumentKeySet{};
  }
};

TargetData MakeTargetData(TargetId target_id) {
  return TargetData(core::TargetOrPipeline(testutil::Query("docs").ToTarget()),
                    target_id, /*sequence_number=*/0, QueryPurpose::Listen);
}

class RemoteStoreTest : public testing::Test {
 public:
  RemoteStoreTest()
      : database_info_{DatabaseId{"test-project", "(default)"}, "persistence",
                       "localhost", /*ssl_enabled=*/false},
        worker_queue_{testutil::AsyncQueueForTesting()},
        connectivity_monitor_{
            absl::make_unique<FakeConnectivityMonitor>(worker_queue_)},
        metadata_provider_{CreateFirebaseMetadataProviderNoOp()},
        persistence_{MemoryPersistence::WithEagerGarbageCollector()},
        local_store_{absl::make_unique<LocalStore>(
            persistence_.get(), &query_engine_, User::Unauthenticated())},
        datastore_{std::make_shared<SpyDatastore>(
            database_info_,
            worker_queue_,
            std::make_shared<EmptyAuthCredentialsProvider>(),
            std::make_shared<EmptyAppCheckCredentialsProvider>(),
            connectivity_monitor_.get(),
            metadata_provider_.get())},
        remote_store_{absl::make_unique<RemoteStore>(
            local_store_.get(),
            datastore_,
            worker_queue_,
            connectivity_monitor_.get(),
            [this](OnlineState state) { online_states_.push_back(state); })} {
    remote_store_->set_sync_engine(&sync_engine_callback_);
    worker_queue_->EnqueueBlocking([this] {
      local_store_->Start();
      remote_store_->Start();
    });
  }

  ~RemoteStoreTest() override {
    worker_queue_->EnqueueBlocking([this] {
      remote_store_->Shutdown();
      persistence_->Shutdown();
    });
  }

  OnlineState last_online_state() const {
    return online_states_.empty() ? OnlineState::Unknown
                                  : online_states_.back();
  }

  DatabaseInfo database_info_;
  std::shared_ptr<AsyncQueue> worker_queue_;
  std::unique_ptr<FakeConnectivityMonitor> connectivity_monitor_;
  std::unique_ptr<FirebaseMetadataProvider> metadata_provider_;
  QueryEngine query_engine_;
  std::unique_ptr<MemoryPersistence> persistence_;
  std::unique_ptr<LocalStore> local_store_;
  std::shared_ptr<SpyDatastore> datastore_;
  NoOpRemoteStoreCallback sync_engine_callback_;
  std::vector<OnlineState> online_states_;
  std::unique_ptr<RemoteStore> remote_store_;
};

TEST_F(RemoteStoreTest, EnableNetworkResetsChannelIfTransientFailure) {
  // Start() invokes EnableNetwork() once.
  EXPECT_EQ(datastore_->reset_channel_count(), 1);

  worker_queue_->EnqueueBlocking([this] {
    remote_store_->DisableNetwork();
    remote_store_->EnableNetwork();
  });

  EXPECT_EQ(datastore_->reset_channel_count(), 2);
}

TEST_F(RemoteStoreTest, RestartNetworkResetsChannelIfTransientFailure) {
  worker_queue_->EnqueueBlocking(
      [this] { remote_store_->Listen(MakeTargetData(1)); });
  ASSERT_EQ(datastore_->watch_stream()->start_count(), 1);
  int reset_before = datastore_->reset_channel_count();

  // Coarse connectivity change to another available network restarts streams
  // and resets any channel in TRANSIENT_FAILURE.
  worker_queue_->EnqueueBlocking([this] {
    connectivity_monitor_->set_status(NetworkStatus::AvailableViaCellular);
  });
  EXPECT_EQ(datastore_->reset_channel_count(), reset_before + 1);
  EXPECT_EQ(datastore_->watch_stream()->start_count(), 2);

  // Coarse transition to Unavailable is ignored by RemoteStore.
  worker_queue_->EnqueueBlocking([this] {
    connectivity_monitor_->set_status(NetworkStatus::Unavailable);
  });
  EXPECT_EQ(datastore_->reset_channel_count(), reset_before + 1);
  EXPECT_EQ(datastore_->watch_stream()->start_count(), 2);

  // HandleCredentialChange also goes through RestartNetwork().
  worker_queue_->EnqueueBlocking(
      [this] { remote_store_->HandleCredentialChange(); });
  EXPECT_EQ(datastore_->reset_channel_count(), reset_before + 2);
  EXPECT_EQ(datastore_->watch_stream()->start_count(), 3);
}

TEST_F(RemoteStoreTest, RecoveryCallbackShortCircuitsWhenOnline) {
  worker_queue_->EnqueueBlocking([this] {
    remote_store_->Listen(MakeTargetData(1));
    // Receiving any watch message marks OnlineState::Online.
    WatchTargetChange added(WatchTargetChangeState::Added, {1});
    datastore_->watch_stream()->DeliverWatchChange(added,
                                                   SnapshotVersion::None());
  });
  ASSERT_EQ(last_online_state(), OnlineState::Online);

  int reset_before = datastore_->reset_channel_count();
  int watch_starts_before = datastore_->watch_stream()->start_count();
  int watch_stops_before = datastore_->watch_stream()->stop_count();

  worker_queue_->EnqueueBlocking(
      [this] { connectivity_monitor_->trigger_recovery(); });

  EXPECT_EQ(datastore_->reset_channel_count(), reset_before);
  EXPECT_EQ(datastore_->watch_stream()->start_count(), watch_starts_before);
  EXPECT_EQ(datastore_->watch_stream()->stop_count(), watch_stops_before);
  EXPECT_EQ(last_online_state(), OnlineState::Online);
}

TEST_F(RemoteStoreTest, RecoveryCallbackRestartsStreamsWhenOfflineOrUnknown) {
  // 1. OnlineState::Unknown (watch stream started, no response received yet).
  worker_queue_->EnqueueBlocking(
      [this] { remote_store_->Listen(MakeTargetData(1)); });
  ASSERT_EQ(last_online_state(), OnlineState::Unknown);
  ASSERT_EQ(datastore_->watch_stream()->start_count(), 1);
  int reset_before = datastore_->reset_channel_count();

  worker_queue_->EnqueueBlocking(
      [this] { connectivity_monitor_->trigger_recovery(); });
  EXPECT_EQ(datastore_->reset_channel_count(), reset_before + 1);
  EXPECT_EQ(datastore_->watch_stream()->start_count(), 2);

  // 2. OnlineState::Offline (after watch stream failure).
  worker_queue_->EnqueueBlocking([this] {
    datastore_->watch_stream()->Fail(
        Status{Error::kErrorUnavailable, "disconnected"});
  });
  ASSERT_EQ(last_online_state(), OnlineState::Offline);
  int starts_before_offline_recovery =
      datastore_->watch_stream()->start_count();
  int resets_before_offline_recovery = datastore_->reset_channel_count();

  worker_queue_->EnqueueBlocking(
      [this] { connectivity_monitor_->trigger_recovery(); });
  EXPECT_EQ(datastore_->reset_channel_count(),
            resets_before_offline_recovery + 1);
  EXPECT_EQ(datastore_->watch_stream()->start_count(),
            starts_before_offline_recovery + 1);
  EXPECT_EQ(last_online_state(), OnlineState::Unknown);

  // 3. When network is explicitly disabled, recovery callback must be a no-op.
  worker_queue_->EnqueueBlocking([this] { remote_store_->DisableNetwork(); });
  int resets_while_disabled = datastore_->reset_channel_count();
  int starts_while_disabled = datastore_->watch_stream()->start_count();

  worker_queue_->EnqueueBlocking(
      [this] { connectivity_monitor_->trigger_recovery(); });
  EXPECT_EQ(datastore_->reset_channel_count(), resets_while_disabled);
  EXPECT_EQ(datastore_->watch_stream()->start_count(), starts_while_disabled);
}

TEST_F(RemoteStoreTest, DisableNetworkDoesNotResetChannel) {
  int reset_before = datastore_->reset_channel_count();

  worker_queue_->EnqueueBlocking([this] { remote_store_->DisableNetwork(); });

  EXPECT_EQ(datastore_->reset_channel_count(), reset_before);
}

}  // namespace
}  // namespace remote
}  // namespace firestore
}  // namespace firebase
