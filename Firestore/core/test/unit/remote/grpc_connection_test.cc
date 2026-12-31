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

#include "Firestore/core/src/remote/grpc_connection.h"

#include <chrono>
#include <future>
#include <memory>
#include <mutex>
#include <string>
#include <thread>
#include <utility>
#include <vector>

#include "Firestore/core/src/core/database_info.h"
#include "Firestore/core/src/credentials/auth_token.h"
#include "Firestore/core/src/model/database_id.h"
#include "Firestore/core/src/remote/connectivity_monitor.h"
#include "Firestore/core/src/remote/firebase_metadata_provider.h"
#include "Firestore/core/src/remote/firebase_metadata_provider_noop.h"
#include "Firestore/core/src/remote/grpc_completion.h"
#include "Firestore/core/src/util/async_queue.h"
#include "Firestore/core/src/util/executor.h"
#include "Firestore/core/src/util/hard_assert.h"
#include "Firestore/core/src/util/status.h"
#include "Firestore/core/src/util/statusor.h"
#include "Firestore/core/src/util/warnings.h"
#include "Firestore/core/test/unit/remote/grpc_stream_tester.h"
#include "Firestore/core/test/unit/testutil/async_testing.h"
#include "absl/memory/memory.h"
#include "absl/strings/str_cat.h"
#include "gtest/gtest.h"

SUPPRESS_DOCUMENTATION_WARNINGS_BEGIN()
#include "grpcpp/channel.h"
#include "grpcpp/completion_queue.h"
#include "grpcpp/generic/async_generic_service.h"
#include "grpcpp/security/server_credentials.h"
#include "grpcpp/server.h"
#include "grpcpp/server_builder.h"
#include "grpcpp/support/status.h"
SUPPRESS_END()

namespace firebase {
namespace firestore {
namespace remote {

using core::DatabaseInfo;
using credentials::AuthToken;
using credentials::User;
using util::AsyncQueue;
using util::Status;
using util::StatusOr;

using NetworkStatus = ConnectivityMonitor::NetworkStatus;
using ResponsesT = grpc::ByteBuffer;

namespace {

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
};

bool IsConnectivityChange(const Status& status) {
  return status.code() == Error::kErrorUnavailable;
}

class ConnectivityObserver : public GrpcStreamObserver {
 public:
  void OnStreamStart() override {
  }
  void OnStreamRead(const grpc::ByteBuffer&) override {
  }
  void OnStreamFinish(const util::Status& status) override {
    if (IsConnectivityChange(status)) {
      ++connectivity_change_count_;
    }
  }

  int connectivity_change_count() const {
    return connectivity_change_count_;
  }
  int connectivity_change_count_ = 0;
};

// Minimal in-process insecure loopback gRPC echo server for testing channel
// backoff, channel reset, and subchannel pool isolation.
class InsecureLoopbackServer {
 public:
  explicit InsecureLoopbackServer(int port = 0) {
    grpc::ServerBuilder builder;
    builder.AddListeningPort(absl::StrCat("127.0.0.1:", port),
                             grpc::InsecureServerCredentials(), &port_);
    builder.RegisterAsyncGenericService(&generic_service_);
    cq_ = builder.AddCompletionQueue();
    server_ = builder.BuildAndStart();

    if (server_ != nullptr && port_ > 0) {
      server_thread_ = std::thread([this] { ServeLoop(); });
    }
  }

  ~InsecureLoopbackServer() {
    if (server_ != nullptr) {
      server_->Shutdown(std::chrono::system_clock::now());
    }
    {
      std::lock_guard<std::mutex> lock(mu_);
      shutting_down_ = true;
      if (cq_ != nullptr) {
        cq_->Shutdown();
      }
    }
    if (server_thread_.joinable()) {
      server_thread_.join();
    } else if (cq_ != nullptr) {
      void* tag = nullptr;
      bool ok = false;
      while (cq_->Next(&tag, &ok)) {
      }
    }
  }

  bool started() const {
    return server_ != nullptr && port_ > 0;
  }

  int port() const {
    return port_;
  }

  std::string target() const {
    return absl::StrCat("127.0.0.1:", port_);
  }

 private:
  enum class Step { kRequest, kRead, kWriteAndFinish };

  struct CallState {
    grpc::GenericServerContext ctx;
    grpc::GenericServerAsyncReaderWriter stream{&ctx};
    grpc::ByteBuffer request;
    Step step = Step::kRequest;
  };

  void SpawnCall() {
    std::lock_guard<std::mutex> lock(mu_);
    if (shutting_down_) {
      return;
    }
    auto* state = new CallState();
    generic_service_.RequestCall(&state->ctx, &state->stream, cq_.get(),
                                 cq_.get(), state);
  }

  void ServeLoop() {
    SpawnCall();

    void* tag = nullptr;
    bool ok = false;
    while (cq_->Next(&tag, &ok)) {
      auto* state = static_cast<CallState*>(tag);
      if (!ok) {
        delete state;
        continue;
      }

      switch (state->step) {
        case Step::kRequest: {
          SpawnCall();
          std::lock_guard<std::mutex> lock(mu_);
          if (shutting_down_) {
            delete state;
            break;
          }
          state->step = Step::kRead;
          state->stream.Read(&state->request, state);
          break;
        }
        case Step::kRead: {
          std::lock_guard<std::mutex> lock(mu_);
          if (shutting_down_) {
            delete state;
            break;
          }
          state->step = Step::kWriteAndFinish;
          state->stream.WriteAndFinish(state->request, grpc::WriteOptions{},
                                       grpc::Status::OK, state);
          break;
        }
        case Step::kWriteAndFinish:
          delete state;
          break;
      }
    }
  }

  int port_ = 0;
  grpc::AsyncGenericService generic_service_;
  std::unique_ptr<grpc::ServerCompletionQueue> cq_;
  std::unique_ptr<grpc::Server> server_;
  std::mutex mu_;
  bool shutting_down_ = false;
  std::thread server_thread_;
};

// Allocates an ephemeral loopback port and immediately closes the server so
// connections to that port fail fast with ECONNREFUSED.
int PickClosedLoopbackPort() {
  InsecureLoopbackServer probe(/*port=*/0);
  HARD_ASSERT(probe.started(), "Failed to start ephemeral probe server");
  return probe.port();
}

// Harness owning a real GrpcConnection and completion-queue polling thread
// targeting an insecure loopback address.
class LoopbackGrpcClient {
 public:
  explicit LoopbackGrpcClient(const std::string& target)
      : database_info_{model::DatabaseId{"test-project", "(default)"}, "",
                       target, /*ssl_enabled=*/false},
        worker_queue_{testutil::AsyncQueueForTesting()},
        rpc_executor_{testutil::ExecutorForTesting("grpc-loopback-rpc")},
        connectivity_monitor_{
            absl::make_unique<FakeConnectivityMonitor>(worker_queue_)},
        metadata_provider_{CreateFirebaseMetadataProviderNoOp()},
        connection_{database_info_, worker_queue_, &grpc_queue_,
                    connectivity_monitor_.get(), metadata_provider_.get()} {
    GrpcConnection::UseInsecureChannel(target);
    rpc_executor_->Execute([this] { PollGrpcQueue(); });
  }

  ~LoopbackGrpcClient() {
    worker_queue_->EnqueueBlocking([this] { connection_.Shutdown(); });
    grpc_queue_.Shutdown();
    rpc_executor_->ExecuteBlocking([] {});
    worker_queue_->EnqueueBlocking([] {});
  }

  StatusOr<std::string> PerformUnaryEcho(const std::string& payload) {
    std::promise<StatusOr<std::string>> promise;
    auto future = promise.get_future();

    std::unique_ptr<GrpcUnaryCall> call;
    worker_queue_->EnqueueBlocking([&] {
      call = connection_.CreateUnaryCall("/firestore.GrpcConnectionTest/Echo",
                                         AuthToken{"", User{}}, "",
                                         MakeByteBuffer(payload));
      call->Start([&promise](const StatusOr<grpc::ByteBuffer>& result) {
        if (result.ok()) {
          promise.set_value(ByteBufferToString(result.ValueOrDie()));
        } else {
          promise.set_value(result.status());
        }
      });
    });

    StatusOr<std::string> outcome = future.get();
    worker_queue_->EnqueueBlocking([&] { call.reset(); });
    return outcome;
  }

  void ResetChannelIfTransientFailure() {
    worker_queue_->EnqueueBlocking(
        [this] { connection_.ResetChannelIfTransientFailure(); });
  }

  std::weak_ptr<grpc::Channel> channel() const {
    return connection_.channel_for_testing();
  }

  bool WaitForChannelState(grpc_connectivity_state expected,
                           std::chrono::milliseconds timeout) const {
    auto deadline = std::chrono::steady_clock::now() + timeout;
    while (std::chrono::steady_clock::now() < deadline) {
      auto ch = connection_.channel_for_testing().lock();
      if (ch && ch->GetState(/*try_to_connect=*/false) == expected) {
        return true;
      }
      std::this_thread::sleep_for(std::chrono::milliseconds(5));
    }
    auto ch = connection_.channel_for_testing().lock();
    return ch && ch->GetState(/*try_to_connect=*/false) == expected;
  }

  const std::shared_ptr<AsyncQueue>& worker_queue() const {
    return worker_queue_;
  }

  GrpcConnection* connection() {
    return &connection_;
  }

 private:
  void PollGrpcQueue() {
    void* tag = nullptr;
    bool ok = false;
    while (grpc_queue_.Next(&tag, &ok)) {
      HARD_ASSERT(tag, "gRPC queue returned a null tag");
      static_cast<GrpcCompletion*>(tag)->Complete(ok);
    }
  }

  DatabaseInfo database_info_;
  std::shared_ptr<AsyncQueue> worker_queue_;
  grpc::CompletionQueue grpc_queue_;
  std::unique_ptr<util::Executor> rpc_executor_;
  std::unique_ptr<FakeConnectivityMonitor> connectivity_monitor_;
  std::unique_ptr<FirebaseMetadataProvider> metadata_provider_;
  GrpcConnection connection_;
};

}  // namespace

class GrpcConnectionTest : public testing::Test {
 public:
  GrpcConnectionTest()
      : worker_queue{testutil::AsyncQueueForTesting()},
        connectivity_monitor{
            absl::make_unique<FakeConnectivityMonitor>(worker_queue)},
        tester{worker_queue, connectivity_monitor.get()} {
  }

  void SetNetworkStatus(NetworkStatus new_status) {
    worker_queue->EnqueueBlocking(
        [&] { connectivity_monitor->set_status(new_status); });
    // Make sure the callback executes.
    worker_queue->EnqueueBlocking([] {});
  }

  std::shared_ptr<AsyncQueue> worker_queue;
  std::unique_ptr<FakeConnectivityMonitor> connectivity_monitor = nullptr;
  GrpcStreamTester tester;
};

TEST_F(GrpcConnectionTest, GrpcStreamsNoticeChangeInConnectivity) {
  ConnectivityObserver observer;

  std::unique_ptr<GrpcStream> stream = tester.CreateStream(&observer);
  stream->Start();
  EXPECT_EQ(observer.connectivity_change_count(), 0);

  SetNetworkStatus(NetworkStatus::Available);
  // Same status shouldn't trigger a callback.
  EXPECT_EQ(observer.connectivity_change_count(), 0);

  tester.KeepPollingGrpcQueue();
  SetNetworkStatus(NetworkStatus::Unavailable);
  EXPECT_EQ(observer.connectivity_change_count(), 1);
}

TEST_F(GrpcConnectionTest, GrpcStreamingCallsNoticeChangeInConnectivity) {
  int change_count = 0;
  std::unique_ptr<GrpcStreamingReader> streaming_call =
      tester.CreateStreamingReader();
  streaming_call->Start(
      0, [&](const std::vector<ResponsesT>) {},
      [&](const util::Status& st, bool) {
        if (IsConnectivityChange(st)) {
          ++change_count;
        }
      });

  SetNetworkStatus(NetworkStatus::Available);
  // Same status shouldn't trigger a callback.
  EXPECT_EQ(change_count, 0);

  tester.KeepPollingGrpcQueue();
  SetNetworkStatus(NetworkStatus::AvailableViaCellular);
  EXPECT_EQ(change_count, 1);
}

TEST_F(GrpcConnectionTest, GrpcUnaryCallsNoticeChangeInConnectivity) {
  int change_count = 0;
  std::unique_ptr<GrpcUnaryCall> unary_call = tester.CreateUnaryCall();
  unary_call->Start([&](const StatusOr<grpc::ByteBuffer>& result) {
    if (IsConnectivityChange(result.status())) {
      ++change_count;
    }
  });

  SetNetworkStatus(NetworkStatus::Available);
  // Same status shouldn't trigger a callback.
  EXPECT_EQ(change_count, 0);

  tester.KeepPollingGrpcQueue();
  SetNetworkStatus(NetworkStatus::AvailableViaCellular);
  EXPECT_EQ(change_count, 1);
}

TEST_F(GrpcConnectionTest, ConnectivityChangeWithSeveralActiveCalls) {
  int changes_count = 0;

  std::unique_ptr<GrpcStreamingReader> foo = tester.CreateStreamingReader();
  foo->Start(
      0, [&](const std::vector<ResponsesT>) {},
      [&](const util::Status&, bool) {
        ++changes_count;
        foo.reset();
      });

  std::unique_ptr<GrpcStreamingReader> bar = tester.CreateStreamingReader();
  bar->Start(
      0, [&](const std::vector<ResponsesT>) {},
      [&](const util::Status&, bool) {
        ++changes_count;
        bar.reset();
      });

  std::unique_ptr<GrpcStreamingReader> baz = tester.CreateStreamingReader();
  baz->Start(
      0, [&](const std::vector<ResponsesT>) {},
      [&](const util::Status&, bool) {
        ++changes_count;
        baz.reset();
      });

  tester.KeepPollingGrpcQueue();
  // Calls will be unregistering themselves with `GrpcConnection` as it notifies
  // them, make sure nothing breaks.
  EXPECT_NO_THROW(SetNetworkStatus(NetworkStatus::Unavailable));
  EXPECT_EQ(changes_count, 3);
}

TEST_F(GrpcConnectionTest, ShutdownFastFinishesActiveCalls) {
  class NoFinishObserver : public GrpcStreamObserver {
   public:
    void OnStreamStart() override {
    }
    void OnStreamRead(const grpc::ByteBuffer&) override {
    }
    void OnStreamFinish(const util::Status&) override {
      FAIL() << "Observer shouldn't have been invoked";
    }
  };

  NoFinishObserver observer;
  std::unique_ptr<GrpcStream> foo = tester.CreateStream(&observer);
  foo->Start();

  std::unique_ptr<GrpcStreamingReader> bar = tester.CreateStreamingReader();
  bar->Start(
      0, [&](const std::vector<ResponsesT>) {},
      [&](const util::Status&, bool) {
        FAIL() << "Callback shouldn't have been invoked";
      });

  std::unique_ptr<GrpcUnaryCall> baz = tester.CreateUnaryCall();
  baz->Start([](const StatusOr<grpc::ByteBuffer>&) {
    FAIL() << "Callback shouldn't have been invoked";
  });

  tester.KeepPollingGrpcQueue();
  worker_queue->EnqueueBlocking([&] { tester.grpc_connection()->Shutdown(); });

  // Destroying a call will throw if it hasn't been properly shut down.
  EXPECT_NO_THROW(foo.reset());
  EXPECT_NO_THROW(bar.reset());
  EXPECT_NO_THROW(baz.reset());
}

TEST_F(GrpcConnectionTest, ConnectivityChangeResetsBothChannelAndStub) {
  int change_count = 0;
  std::unique_ptr<GrpcUnaryCall> unary_call = tester.CreateUnaryCall();
  unary_call->Start([&](const StatusOr<grpc::ByteBuffer>& result) {
    if (IsConnectivityChange(result.status())) {
      ++change_count;
    }
    unary_call.reset();
  });

  std::weak_ptr<grpc::Channel> weak_channel =
      tester.grpc_connection()->channel_for_testing();
  ASSERT_FALSE(weak_channel.expired());

  tester.KeepPollingGrpcQueue();
  SetNetworkStatus(NetworkStatus::Unavailable);
  EXPECT_EQ(change_count, 1);

  // Both grpc_channel_ and grpc_stub_ must be reset so the old channel is
  // actually released rather than retained inside grpc_stub_.
  EXPECT_TRUE(weak_channel.expired());
  EXPECT_TRUE(tester.grpc_connection()->channel_for_testing().expired());
}

TEST(GrpcConnectionLoopbackTest,
     ResetChannelIfTransientFailureNoOpWhenNullOrReady) {
  InsecureLoopbackServer server(/*port=*/0);
  ASSERT_TRUE(server.started());

  LoopbackGrpcClient client(server.target());

  // No-op when no channel has been created yet.
  EXPECT_TRUE(client.channel().expired());
  EXPECT_NO_THROW(client.ResetChannelIfTransientFailure());
  EXPECT_TRUE(client.channel().expired());

  // Establish a READY channel with a real RPC.
  StatusOr<std::string> first_echo = client.PerformUnaryEcho("hello");
  ASSERT_TRUE(first_echo.ok()) << first_echo.status().ToString();
  EXPECT_EQ(first_echo.ValueOrDie(), "hello");
  ASSERT_TRUE(
      client.WaitForChannelState(GRPC_CHANNEL_READY, std::chrono::seconds(2)));

  std::weak_ptr<grpc::Channel> before = client.channel();
  ASSERT_FALSE(before.expired());

  // Open an active stream to verify ResetChannelIfTransientFailure does not
  // disrupt calls when the channel is READY.
  class StreamObserver : public GrpcStreamObserver {
   public:
    void OnStreamStart() override {
    }
    void OnStreamRead(const grpc::ByteBuffer&) override {
    }
    void OnStreamFinish(const util::Status&) override {
      ++finish_count;
    }
    int finish_count = 0;
  };

  StreamObserver observer;
  std::unique_ptr<GrpcStream> active_stream;
  client.worker_queue()->EnqueueBlocking([&] {
    active_stream =
        client.connection()->CreateStream("/firestore.GrpcConnectionTest/Echo",
                                          AuthToken{"", User{}}, "", &observer);
    active_stream->Start();
  });

  client.ResetChannelIfTransientFailure();

  // Channel identity is unchanged and active stream was not closed.
  EXPECT_FALSE(before.expired());
  EXPECT_EQ(before.lock(), client.channel().lock());
  EXPECT_EQ(observer.finish_count, 0);

  // Subsequent RPC continues to succeed on the same channel.
  StatusOr<std::string> second_echo = client.PerformUnaryEcho("world");
  ASSERT_TRUE(second_echo.ok()) << second_echo.status().ToString();
  EXPECT_EQ(second_echo.ValueOrDie(), "world");
  EXPECT_EQ(before.lock(), client.channel().lock());

  client.worker_queue()->EnqueueBlocking([&] {
    active_stream->FinishImmediately();
    active_stream.reset();
  });
}

TEST(GrpcConnectionLoopbackTest,
     ResetChannelIfTransientFailureClearsBackoffAndRecoversImmediately) {
  int port = PickClosedLoopbackPort();
  std::string target = absl::StrCat("127.0.0.1:", port);

  LoopbackGrpcClient client(target);

  // Drive the channel into TRANSIENT_FAILURE against the closed port.
  StatusOr<std::string> failed_echo = client.PerformUnaryEcho("offline");
  ASSERT_FALSE(failed_echo.ok());
  EXPECT_EQ(failed_echo.status().code(), Error::kErrorUnavailable);
  ASSERT_TRUE(client.WaitForChannelState(GRPC_CHANNEL_TRANSIENT_FAILURE,
                                         std::chrono::seconds(2)));

  // Start the server on the same port while the channel is in backoff.
  InsecureLoopbackServer server(port);
  ASSERT_TRUE(server.started());

  std::weak_ptr<grpc::Channel> backed_off_channel = client.channel();
  ASSERT_FALSE(backed_off_channel.expired());
  ASSERT_EQ(backed_off_channel.lock()->GetState(/*try_to_connect=*/false),
            GRPC_CHANNEL_TRANSIENT_FAILURE);

  client.ResetChannelIfTransientFailure();

  // Old backed-off channel and stub must be released immediately.
  EXPECT_TRUE(backed_off_channel.expired());
  EXPECT_TRUE(client.channel().expired());

  // The very next RPC must succeed immediately on a fresh channel without
  // waiting for the old subchannel's reconnect backoff timer.
  auto start = std::chrono::steady_clock::now();
  StatusOr<std::string> recovered_echo = client.PerformUnaryEcho("recovered");
  auto elapsed = std::chrono::steady_clock::now() - start;

  ASSERT_TRUE(recovered_echo.ok()) << recovered_echo.status().ToString();
  EXPECT_EQ(recovered_echo.ValueOrDie(), "recovered");
  EXPECT_LT(elapsed, std::chrono::seconds(5));
  EXPECT_FALSE(client.channel().expired());
}

TEST(GrpcConnectionLoopbackTest,
     LocalSubchannelPoolIsolatesConnectionsToSameInsecureAddress) {
  int port = PickClosedLoopbackPort();
  std::string target = absl::StrCat("127.0.0.1:", port);

  LoopbackGrpcClient client1(target);
  LoopbackGrpcClient client2(target);

  // Drive both connections targeting the exact same insecure address into
  // TRANSIENT_FAILURE.
  StatusOr<std::string> fail1 = client1.PerformUnaryEcho("c1");
  ASSERT_FALSE(fail1.ok());
  EXPECT_EQ(fail1.status().code(), Error::kErrorUnavailable);
  ASSERT_TRUE(client1.WaitForChannelState(GRPC_CHANNEL_TRANSIENT_FAILURE,
                                          std::chrono::seconds(2)));

  StatusOr<std::string> fail2 = client2.PerformUnaryEcho("c2");
  ASSERT_FALSE(fail2.ok());
  EXPECT_EQ(fail2.status().code(), Error::kErrorUnavailable);
  ASSERT_TRUE(client2.WaitForChannelState(GRPC_CHANNEL_TRANSIENT_FAILURE,
                                          std::chrono::seconds(2)));

  // Start the server while both connections hold backed-off subchannels.
  InsecureLoopbackServer server(port);
  ASSERT_TRUE(server.started());

  std::weak_ptr<grpc::Channel> old_channel1 = client1.channel();
  std::weak_ptr<grpc::Channel> old_channel2 = client2.channel();

  // Reset ONLY client2. Without GRPC_ARG_USE_LOCAL_SUBCHANNEL_POOL, client2's
  // new channel would reuse client1's backed-off subchannel from the global
  // subchannel pool and fail immediately with UNAVAILABLE.
  client2.ResetChannelIfTransientFailure();
  EXPECT_FALSE(old_channel1.expired());
  EXPECT_TRUE(old_channel2.expired());

  auto start = std::chrono::steady_clock::now();
  StatusOr<std::string> echo2 = client2.PerformUnaryEcho("isolated");
  auto elapsed = std::chrono::steady_clock::now() - start;

  ASSERT_TRUE(echo2.ok()) << echo2.status().ToString();
  EXPECT_EQ(echo2.ValueOrDie(), "isolated");
  EXPECT_LT(elapsed, std::chrono::seconds(5));
}

}  // namespace remote
}  // namespace firestore
}  // namespace firebase
