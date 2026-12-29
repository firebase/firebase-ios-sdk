// Copyright 2022 Google LLC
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

#include <random>

#include "Firestore/core/src/core/filter.h"
#include "Firestore/core/src/core/target.h"
#include "Firestore/core/src/credentials/user.h"
#include "Firestore/core/src/local/index_backfiller.h"
#include "Firestore/core/src/local/leveldb_persistence.h"
#include "Firestore/core/src/local/local_documents_view.h"
#include "Firestore/core/src/local/local_store.h"
#include "Firestore/core/src/local/query_result.h"
#include "Firestore/core/src/model/delete_mutation.h"
#include "Firestore/core/src/model/field_index.h"
#include "Firestore/core/src/model/mutation.h"
#include "Firestore/core/src/model/patch_mutation.h"
#include "Firestore/core/src/model/set_mutation.h"
#include "Firestore/core/test/unit/local/counting_query_engine.h"
#include "Firestore/core/test/unit/local/persistence_testing.h"
#include "Firestore/core/test/unit/testutil/testutil.h"
#include "gtest/gtest.h"

namespace firebase {
namespace firestore {
namespace local {
namespace {

using model::DocumentKey;
using model::FieldIndex;
using model::IndexOffset;
using model::Segment;
using model::SnapshotVersion;
using testutil::DeleteMutation;
using testutil::Doc;
using testutil::Field;
using testutil::Filter;
using testutil::MakeFieldIndex;
using testutil::Map;
using testutil::OrderBy;
using testutil::PatchMutation;
using testutil::Query;
using testutil::Version;

}  // namespace

class IndexBackfillerTest : public ::testing::Test {
 public:
  IndexBackfillerTest()
      : persistence_(LevelDbPersistenceForTesting()),
        remote_document_cache_(persistence_->remote_document_cache()),
        document_overlay_cache_(persistence_->GetDocumentOverlayCache(
            credentials::User::Unauthenticated())),
        local_store_(persistence_.get(),
                     &query_engine_,
                     credentials::User::Unauthenticated()),
        index_manager_(local_store_.index_manager()),
        index_backfiller_(local_store_.index_backfiller()) {
    persistence_->Run("Start Index Manager in BackfillerTests",
                      [&] { index_manager_->Start(); });
  }

  void AddFieldIndex(const std::string& collection_group,
                     const std::string& field) const {
    const auto field_index =
        MakeFieldIndex(collection_group, field, Segment::Kind::kAscending);
    persistence_->Run("AddFieldIndex in BackfillerTests",
                      [&] { index_manager_->AddFieldIndex(field_index); });
  }

  void AddFieldIndex(const std::string& collection_group,
                     const std::string& field,
                     SnapshotVersion version) const {
    const auto field_index =
        FieldIndex(-1, collection_group,
                   {model::Segment{Field(field), Segment::Kind::kAscending}},
                   model::IndexState(0, version, {},
                                     IndexOffset::InitialLargestBatchId()));
    persistence_->Run("AddFieldIndex in BackfillerTests",
                      [&] { index_manager_->AddFieldIndex(field_index); });
  }

  void AddFieldIndex(const std::string& collection_group,
                     const std::string& field,
                     int64_t sequence_number) const {
    const auto field_index =
        FieldIndex(-1, collection_group,
                   {model::Segment{Field(field), Segment::Kind::kAscending}},
                   model::IndexState(sequence_number, IndexOffset::None()));
    persistence_->Run("AddFieldIndex in BackfillerTests",
                      [&] { index_manager_->AddFieldIndex(field_index); });
  }

  /** Creates a document and adds it to the RemoteDocumentCache. */
  void AddDoc(const std::string& path,
              SnapshotVersion readTime,
              const std::string& field,
              int value) const {
    persistence_->Run("AddDoc in BackfillerTests", [&] {
      remote_document_cache_->Add(Doc(path, 10, Map(field, value)), readTime);
    });
  }

  void SetMaxDocumentsToProcess(int new_max) const {
    index_backfiller_->SetMaxDocumentsToProcess(new_max);
  }

  static void SetMaxDocumentsToProcess(LocalStore* local_store, int new_max) {
    local_store->index_backfiller()->SetMaxDocumentsToProcess(new_max);
  }

  void VerifyQueryResults(
      const core::Query& query,
      const std::unordered_set<std::string>& expected_keys) const {
    persistence_->Run("VerifyQueryResults", [&] {
      const core::Target& target = query.ToTarget();
      auto actual_keys = index_manager_->GetDocumentsMatchingTarget(target);
      if (!actual_keys) {
        ASSERT_EQ(0u, expected_keys.size());
      } else {
        ASSERT_EQ(actual_keys.value().size(), expected_keys.size());
        for (const auto& key : actual_keys.value()) {
          EXPECT_TRUE(expected_keys.find(key.ToString()) !=
                      expected_keys.end());
        }
      }
    });
  }

  void VerifyQueryResults(
      const std::string& collection_group,
      const std::unordered_set<std::string>& expected_keys) const {
    VerifyQueryResults(Query(collection_group).AddingOrderBy(OrderBy("foo")),
                       expected_keys);
  }

  /**
   * Adds a set mutation to a batch with the specified id for every specified
   * document path.
   */
  void AddSetMutationsToOverlay(int batch_id,
                                const std::vector<std::string>& paths) const {
    persistence_->Run("AddSetMutationsToOverlay", [&] {
      model::MutationByDocumentKeyMap map;
      for (const auto& path : paths) {
        map[DocumentKey::FromPathString(path)] =
            testutil::SetMutation(path, testutil::Map("foo", "bar"));
      }
      document_overlay_cache_->SaveOverlays(batch_id, map);
    });
  }

  void AddMutationToOverlay(const std::string path,
                            const model::Mutation& mutation) const {
    persistence_->Run("AddMutationToOverlay", [&] {
      document_overlay_cache_->SaveOverlays(
          5, model::MutationByDocumentKeyMap{
                 {DocumentKey::FromPathString(path), mutation}});
    });
  }

  std::unique_ptr<LevelDbPersistence> persistence_;
  RemoteDocumentCache* remote_document_cache_;
  DocumentOverlayCache* document_overlay_cache_;
  CountingQueryEngine query_engine_;
  LocalStore local_store_;
  IndexManager* index_manager_;
  IndexBackfiller* index_backfiller_;
};

TEST_F(IndexBackfillerTest, WritesLatestReadTimeToFieldIndexOnCompletion) {
  AddFieldIndex("coll1", "foo");
  AddFieldIndex("coll2", "bar");
  AddDoc("coll1/docA", Version(10), "foo", 1);
  AddDoc("coll2/docA", Version(20), "bar", 1);
  int documents_processed = static_cast<int>(local_store_.Backfill());
  ASSERT_EQ(2, documents_processed);

  auto field_index1 = index_manager_->GetFieldIndexes("coll1").at(0);
  auto field_index2 = index_manager_->GetFieldIndexes("coll2").at(0);
  EXPECT_EQ(Version(10), field_index1.index_state().index_offset().read_time());
  EXPECT_EQ(Version(20), field_index2.index_state().index_offset().read_time());

  AddDoc("coll1/docB", Version(50, 10), "foo", 1);
  AddDoc("coll1/docC", Version(50), "foo", 1);
  AddDoc("coll2/docB", Version(60), "bar", 1);
  AddDoc("coll2/docC", Version(60, 10), "bar", 1);

  documents_processed = static_cast<int>(local_store_.Backfill());
  ASSERT_EQ(4, documents_processed);

  field_index1 = index_manager_->GetFieldIndexes("coll1").at(0);
  field_index2 = index_manager_->GetFieldIndexes("coll2").at(0);
  EXPECT_EQ(Version(50, 10),
            field_index1.index_state().index_offset().read_time());
  EXPECT_EQ(Version(60, 10),
            field_index2.index_state().index_offset().read_time());
}

TEST_F(IndexBackfillerTest, FetchesDocumentsAfterEarliestReadTime) {
  AddFieldIndex("coll1", "foo", Version(10));

  // Documents before read time should not be fetched.
  AddDoc("coll1/docA", Version(9), "foo", 1);
  int documents_processed = static_cast<int>(local_store_.Backfill());
  ASSERT_EQ(0, documents_processed);

  // Read time should be the highest read time from the cache.
  auto field_index = index_manager_->GetFieldIndexes("coll1").at(0);
  EXPECT_EQ(IndexOffset(Version(10), DocumentKey::Empty(),
                        IndexOffset::InitialLargestBatchId()),
            field_index.index_state().index_offset());

  // Documents that are after the earliest read time
  // but before field index read time are fetched.
  AddDoc("coll1/docB", Version(19), "boo", 1);
  documents_processed = static_cast<int>(local_store_.Backfill());
  ASSERT_EQ(1, documents_processed);

  // Field indexes should now hold the latest read time
  field_index = index_manager_->GetFieldIndexes("coll1").at(0);
  EXPECT_EQ(Version(19), field_index.index_state().index_offset().read_time());
}

TEST_F(IndexBackfillerTest, WritesIndexEntries) {
  AddFieldIndex("coll1", "foo");
  AddFieldIndex("coll2", "bar");
  AddDoc("coll1/docA", Version(10), "foo", 1);
  AddDoc("coll1/docB", Version(10), "boo", 1);
  AddDoc("coll2/docA", Version(10), "bar", 1);
  AddDoc("coll2/docB", Version(10), "car", 1);

  int documents_processed = static_cast<int>(local_store_.Backfill());
  ASSERT_EQ(4, documents_processed);
}

TEST_F(IndexBackfillerTest, WritesOldestDocumentFirst) {
  SetMaxDocumentsToProcess(2);

  AddFieldIndex("coll1", "foo");
  AddDoc("coll1/docA", Version(5), "foo", 1);
  AddDoc("coll1/docB", Version(3), "foo", 1);
  AddDoc("coll1/docC", Version(10), "foo", 1);

  int documents_processed = static_cast<int>(local_store_.Backfill());
  ASSERT_EQ(2, documents_processed);

  VerifyQueryResults("coll1", {"coll1/docA", "coll1/docB"});

  documents_processed = static_cast<int>(local_store_.Backfill());
  ASSERT_EQ(1, documents_processed);

  VerifyQueryResults("coll1", {"coll1/docA", "coll1/docB", "coll1/docC"});
}

TEST_F(IndexBackfillerTest, UsesDocumentKeyOffsetForLargeSnapshots) {
  SetMaxDocumentsToProcess(2);

  AddFieldIndex("coll1", "foo");
  AddDoc("coll1/docA", Version(1), "foo", 1);
  AddDoc("coll1/docB", Version(1), "foo", 1);
  AddDoc("coll1/docC", Version(1), "foo", 1);

  int documents_processed = static_cast<int>(local_store_.Backfill());
  ASSERT_EQ(2, documents_processed);

  VerifyQueryResults("coll1", {"coll1/docA", "coll1/docB"});

  documents_processed = static_cast<int>(local_store_.Backfill());
  ASSERT_EQ(1, documents_processed);

  VerifyQueryResults("coll1", {"coll1/docA", "coll1/docB", "coll1/docC"});
}

TEST_F(IndexBackfillerTest, UpdatesCollectionGroups) {
  SetMaxDocumentsToProcess(2);

  AddFieldIndex("coll1", "foo");
  AddFieldIndex("coll2", "foo");

  AddDoc("coll1/docA", Version(10), "foo", 1);
  AddDoc("coll1/docB", Version(20), "foo", 1);
  AddDoc("coll2/docA", Version(30), "foo", 1);

  absl::optional<std::string> collection_group =
      index_manager_->GetNextCollectionGroupToUpdate();
  ASSERT_TRUE(collection_group.has_value());
  ASSERT_EQ("coll1", collection_group.value());

  int documents_processed = static_cast<int>(local_store_.Backfill());
  ASSERT_EQ(2, documents_processed);

  // Check that coll1 was backfilled and that coll2 is next
  collection_group = index_manager_->GetNextCollectionGroupToUpdate();
  ASSERT_TRUE(collection_group.has_value());
  ASSERT_EQ("coll2", collection_group.value());
}

TEST_F(IndexBackfillerTest, PrioritizesNewCollectionGroups) {
  SetMaxDocumentsToProcess(1);

  // In this test case, `coll3` is a new collection group that hasn't been
  // indexed, so it should be processed ahead of the other collection groups.
  AddFieldIndex("coll1", "foo", /* sequenceNumber= */ 1);
  AddFieldIndex("coll2", "foo", /* sequenceNumber= */ 2);
  AddFieldIndex("coll3", "foo", /* sequenceNumber= */ 0);

  AddDoc("coll1/doc", Version(10), "foo", 1);
  AddDoc("coll2/doc", Version(20), "foo", 1);
  AddDoc("coll3/doc", Version(30), "foo", 1);

  // Check that coll3 is the next collection ID the backfiller should update
  absl::optional<std::string> collection_group =
      index_manager_->GetNextCollectionGroupToUpdate();
  ASSERT_TRUE(collection_group.has_value());
  ASSERT_EQ("coll3", collection_group.value());

  int documents_processed = static_cast<int>(local_store_.Backfill());
  ASSERT_EQ(1, documents_processed);

  VerifyQueryResults("coll3", {"coll3/doc"});
}

TEST_F(IndexBackfillerTest, WritesUntilCap) {
  SetMaxDocumentsToProcess(3);

  AddFieldIndex("coll1", "foo");
  AddFieldIndex("coll2", "foo");
  AddDoc("coll1/docA", Version(10), "foo", 1);
  AddDoc("coll1/docB", Version(20), "foo", 1);
  AddDoc("coll2/docA", Version(30), "foo", 1);
  AddDoc("coll2/docA", Version(40), "foo", 1);

  int documents_processed = static_cast<int>(local_store_.Backfill());
  ASSERT_EQ(3, documents_processed);

  VerifyQueryResults("coll1", {"coll1/docA", "coll1/docB"});
  VerifyQueryResults("coll2", {"coll2/docA"});
}

TEST_F(IndexBackfillerTest, UsesLatestReadTimeForEmptyCollections) {
  AddFieldIndex("coll", "foo", Version(1));
  AddDoc("readtime/doc", Version(1), "foo", 1);

  int documents_processed = static_cast<int>(local_store_.Backfill());
  ASSERT_EQ(0, documents_processed);

  AddDoc("coll/ignored", Version(2), "foo", 1);
  AddDoc("coll/added", Version(3), "foo", 1);

  documents_processed = static_cast<int>(local_store_.Backfill());
  ASSERT_EQ(2, documents_processed);
}

TEST_F(IndexBackfillerTest, HandlesLocalMutationsAfterRemoteDocs) {
  SetMaxDocumentsToProcess(2);
  AddFieldIndex("coll1", "foo");

  AddDoc("coll1/docA", Version(10), "foo", 1);
  AddDoc("coll1/docB", Version(20), "foo", 1);
  AddDoc("coll1/docC", Version(30), "foo", 1);
  AddSetMutationsToOverlay(1, {"coll1/docD"});

  int documents_processed = static_cast<int>(local_store_.Backfill());
  ASSERT_EQ(2, documents_processed);
  VerifyQueryResults("coll1", {"coll1/docA", "coll1/docB"});

  documents_processed = static_cast<int>(local_store_.Backfill());
  ASSERT_EQ(2, documents_processed);
  VerifyQueryResults("coll1",
                     {"coll1/docA", "coll1/docB", "coll1/docC", "coll1/docD"});
}

TEST_F(IndexBackfillerTest,
       MutationsUpToDocumentLimitAndUpdatesBatchIdOnIndex) {
  SetMaxDocumentsToProcess(2);
  AddFieldIndex("coll1", "foo");
  AddDoc("coll1/docA", Version(10), "foo", 1);
  AddSetMutationsToOverlay(2, {"coll1/docB"});
  AddSetMutationsToOverlay(3, {"coll1/docC"});
  AddSetMutationsToOverlay(4, {"coll1/docD"});

  int documents_processed = static_cast<int>(local_store_.Backfill());
  ASSERT_EQ(2, documents_processed);
  VerifyQueryResults("coll1", {"coll1/docA", "coll1/docB"});
  auto field_index = index_manager_->GetFieldIndexes("coll1").at(0);
  ASSERT_EQ(2, field_index.index_state().index_offset().largest_batch_id());

  documents_processed = static_cast<int>(local_store_.Backfill());
  ASSERT_EQ(2, documents_processed);
  VerifyQueryResults("coll1",
                     {"coll1/docA", "coll1/docB", "coll1/docC", "coll1/docD"});
  field_index = index_manager_->GetFieldIndexes("coll1").at(0);
  ASSERT_EQ(4, field_index.index_state().index_offset().largest_batch_id());
}

TEST_F(IndexBackfillerTest, MutationFinishesMutationBatchEvenIfItExceedsLimit) {
  SetMaxDocumentsToProcess(2);
  AddFieldIndex("coll1", "foo");
  AddDoc("coll1/docA", Version(10), "foo", 1);
  AddSetMutationsToOverlay(2, {"coll1/docB", "coll1/docC", "coll1/docD"});
  AddSetMutationsToOverlay(3, {"coll1/docE"});

  int documents_processed = static_cast<int>(local_store_.Backfill());
  ASSERT_EQ(4, documents_processed);
  VerifyQueryResults("coll1",
                     {"coll1/docA", "coll1/docB", "coll1/docC", "coll1/docD"});
}

TEST_F(IndexBackfillerTest, MutationsFromHighWaterMark) {
  SetMaxDocumentsToProcess(2);
  AddFieldIndex("coll1", "foo");
  AddDoc("coll1/docA", Version(10), "foo", 1);
  AddSetMutationsToOverlay(3, {"coll1/docB"});

  int documents_processed = static_cast<int>(local_store_.Backfill());
  ASSERT_EQ(2, documents_processed);
  VerifyQueryResults("coll1", {"coll1/docA", "coll1/docB"});

  AddSetMutationsToOverlay(1, {"coll1/docC"});
  AddSetMutationsToOverlay(2, {"coll1/docD"});
  documents_processed = static_cast<int>(local_store_.Backfill());
  ASSERT_EQ(0, documents_processed);
}

TEST_F(IndexBackfillerTest, UpdatesExistingDocToNewValue) {
  const auto& query = Query("coll").AddingFilter(Filter("foo", "==", 2));
  AddFieldIndex("coll", "foo");

  AddDoc("coll/doc", Version(10), "foo", 1);

  int documents_processed = static_cast<int>(local_store_.Backfill());
  ASSERT_EQ(1, documents_processed);
  VerifyQueryResults(query, {});

  // Update doc to new remote version with new value.
  AddDoc("coll/doc", Version(40), "foo", 2);
  local_store_.Backfill();

  VerifyQueryResults(query, {"coll/doc"});
}

TEST_F(IndexBackfillerTest, UpdatesDocsThatNoLongerMatch) {
  const auto& query = Query("coll").AddingFilter(Filter("foo", ">", 0));
  AddFieldIndex("coll", "foo");
  AddDoc("coll/doc", Version(10), "foo", 1);

  int documents_processed = static_cast<int>(local_store_.Backfill());
  ASSERT_EQ(1, documents_processed);
  VerifyQueryResults(query, {"coll/doc"});

  // Update doc to new remote version with new value that doesn't match field
  // index.
  AddDoc("coll/doc", Version(40), "foo", -1);

  documents_processed = static_cast<int>(local_store_.Backfill());
  ASSERT_EQ(1, documents_processed);
  VerifyQueryResults(query, {});
}

TEST_F(IndexBackfillerTest, DoesNotProcessSameDocumentTwice) {
  AddFieldIndex("coll", "foo");
  AddDoc("coll/doc", Version(5), "foo", 1);
  AddSetMutationsToOverlay(1, {"coll/doc"});

  int documents_processed = static_cast<int>(local_store_.Backfill());
  ASSERT_EQ(1, documents_processed);

  const auto field_index = index_manager_->GetFieldIndexes("coll").at(0);
  ASSERT_EQ(Version(5), field_index.index_state().index_offset().read_time());
  ASSERT_EQ(1, field_index.index_state().index_offset().largest_batch_id());
}

TEST_F(IndexBackfillerTest, AppliesSetToRemoteDoc) {
  AddFieldIndex("coll", "foo");
  AddDoc("coll/doc", Version(5), "boo", 1);

  int documents_processed = static_cast<int>(local_store_.Backfill());
  ASSERT_EQ(1, documents_processed);

  model::Mutation patch = PatchMutation("coll/doc", Map("foo", "bar"));
  AddMutationToOverlay("coll/doc", patch);

  documents_processed = static_cast<int>(local_store_.Backfill());
  ASSERT_EQ(1, documents_processed);

  VerifyQueryResults("coll", {"coll/doc"});
}

TEST_F(IndexBackfillerTest, AppliesPatchToRemoteDoc) {
  const auto& query_a = Query("coll").AddingOrderBy(OrderBy("a"));
  const auto& query_b = Query("coll").AddingOrderBy(OrderBy("b"));

  AddFieldIndex("coll", "a");
  AddFieldIndex("coll", "b");
  AddDoc("coll/doc", Version(5), "a", 1);

  int documents_processed = static_cast<int>(local_store_.Backfill());
  ASSERT_EQ(1, documents_processed);

  VerifyQueryResults(query_a, {"coll/doc"});
  VerifyQueryResults(query_b, {});

  model::Mutation patch = PatchMutation("coll/doc", Map("b", 1));
  AddMutationToOverlay("coll/doc", patch);
  documents_processed = static_cast<int>(local_store_.Backfill());
  ASSERT_EQ(1, documents_processed);

  VerifyQueryResults(query_a, {"coll/doc"});
  VerifyQueryResults(query_b, {"coll/doc"});
}

TEST_F(IndexBackfillerTest, AppliesDeleteToRemoteDoc) {
  AddFieldIndex("coll", "foo");
  AddDoc("coll/doc", Version(5), "foo", 1);

  int documents_processed = static_cast<int>(local_store_.Backfill());
  ASSERT_EQ(1, documents_processed);

  const model::DeleteMutation delete_mutation = DeleteMutation("coll/doc");
  AddMutationToOverlay("coll/doc", delete_mutation);
  documents_processed = static_cast<int>(local_store_.Backfill());
  ASSERT_EQ(1, documents_processed);

  persistence_->Run("BackfillAppliesDeleteToRemoteDoc", [&] {
    auto query = Query("coll").AddingFilter(Filter("foo", "==", 2));
    const core::Target& target = query.ToTarget();
    const auto matching = index_manager_->GetDocumentsMatchingTarget(target);
    ASSERT_TRUE(matching.has_value() && matching.value().empty());
  });
}

TEST_F(IndexBackfillerTest, ReindexesDocumentsWhenNewIndexIsAdded) {
  const auto& query_a = Query("coll").AddingOrderBy(OrderBy("a"));
  const auto& query_b = Query("coll").AddingOrderBy(OrderBy("b"));

  AddFieldIndex("coll", "a");
  AddDoc("coll/doc1", Version(1), "a", 1);
  AddDoc("coll/doc2", Version(1), "b", 1);

  int documents_processed = static_cast<int>(local_store_.Backfill());
  ASSERT_EQ(2, documents_processed);
  VerifyQueryResults(query_a, {"coll/doc1"});
  VerifyQueryResults(query_b, {});

  AddFieldIndex("coll", "b");
  documents_processed = static_cast<int>(local_store_.Backfill());
  ASSERT_EQ(2, documents_processed);

  VerifyQueryResults(query_a, {"coll/doc1"});
  VerifyQueryResults(query_b, {"coll/doc2"});
}

TEST_F(IndexBackfillerTest, BackfillsOldestDocumentsAcrossMultipleParents) {
  SetMaxDocumentsToProcess(2);

  AddFieldIndex("timeline_items", "foo");
  // Earlier-sorting parent has a newer read time than the later-sorting parent.
  AddDoc("users/a/timeline_items/doc_new", Version(200), "foo", 1);
  AddDoc("users/m/timeline_items/doc1", Version(100), "foo", 1);
  AddDoc("users/m/timeline_items/doc2", Version(100), "foo", 1);
  AddDoc("users/m/timeline_items/doc3", Version(100), "foo", 1);

  int documents_processed = static_cast<int>(local_store_.Backfill());
  ASSERT_EQ(2, documents_processed);

  auto field_index = index_manager_->GetFieldIndexes("timeline_items").at(0);
  EXPECT_EQ(Version(100), field_index.index_state().index_offset().read_time());
  EXPECT_EQ(DocumentKey::FromPathString("users/m/timeline_items/doc2"),
            field_index.index_state().index_offset().document_key());

  const auto collection_group_query =
      testutil::CollectionGroupQuery("timeline_items")
          .AddingFilter(Filter("foo", "==", 1));
  VerifyQueryResults(collection_group_query, {"users/m/timeline_items/doc1",
                                              "users/m/timeline_items/doc2"});

  documents_processed = static_cast<int>(local_store_.Backfill());
  ASSERT_EQ(2, documents_processed);

  field_index = index_manager_->GetFieldIndexes("timeline_items").at(0);
  EXPECT_EQ(Version(200), field_index.index_state().index_offset().read_time());

  VerifyQueryResults(
      collection_group_query,
      {"users/a/timeline_items/doc_new", "users/m/timeline_items/doc1",
       "users/m/timeline_items/doc2", "users/m/timeline_items/doc3"});

  // Also verify single-collection execution through QueryEngine sees all three
  // documents under users/m/timeline_items.
  const auto single_collection_query =
      Query("users/m/timeline_items").AddingFilter(Filter("foo", "==", 1));
  const auto query_result =
      local_store_.ExecuteQuery(core::QueryOrPipeline(single_collection_query),
                                /*use_previous_results=*/true);
  EXPECT_EQ(3u, query_result.documents().size());
}

TEST_F(IndexBackfillerTest, UsesDocumentKeyOffsetAcrossMultipleParents) {
  SetMaxDocumentsToProcess(2);

  AddFieldIndex("items", "foo");
  AddDoc("users/a/items/doc1", Version(10), "foo", 1);
  AddDoc("users/m/items/doc1", Version(10), "foo", 1);
  AddDoc("users/z/items/doc1", Version(10), "foo", 1);

  int documents_processed = static_cast<int>(local_store_.Backfill());
  ASSERT_EQ(2, documents_processed);
  auto field_index = index_manager_->GetFieldIndexes("items").at(0);
  EXPECT_EQ(DocumentKey::FromPathString("users/m/items/doc1"),
            field_index.index_state().index_offset().document_key());

  documents_processed = static_cast<int>(local_store_.Backfill());
  ASSERT_EQ(1, documents_processed);

  VerifyQueryResults(
      testutil::CollectionGroupQuery("items").AddingFilter(
          Filter("foo", "==", 1)),
      {"users/a/items/doc1", "users/m/items/doc1", "users/z/items/doc1"});
}

TEST_F(IndexBackfillerTest, HandlesDuplicateReadTimesWithLocalOverlays) {
  SetMaxDocumentsToProcess(2);

  AddFieldIndex("items", "foo");
  // Update the same document twice so it has two remote_document_read_time
  // rows, then add a newer document in another parent with a local delete.
  AddDoc("users/a/items/doc1", Version(10), "foo", 1);
  AddDoc("users/a/items/doc1", Version(20), "foo", 1);
  AddDoc("users/b/items/doc2", Version(30), "foo", 1);
  AddDoc("users/b/items/doc3", Version(40), "foo", 1);
  AddMutationToOverlay("users/b/items/doc3",
                       DeleteMutation("users/b/items/doc3"));

  // Batch 1 should deduplicate doc1 and fill both slots with doc1 and doc2
  // instead of prematurely consuming doc3's overlay.
  int documents_processed = static_cast<int>(local_store_.Backfill());
  ASSERT_EQ(2, documents_processed);

  auto field_index = index_manager_->GetFieldIndexes("items").at(0);
  EXPECT_EQ(Version(30), field_index.index_state().index_offset().read_time());
  EXPECT_EQ(IndexOffset::InitialLargestBatchId(),
            field_index.index_state().index_offset().largest_batch_id());

  // Querying users/b/items before Batch 2 must not resurrect locally deleted
  // doc3.
  const auto query =
      Query("users/b/items").AddingFilter(Filter("foo", "==", 1));
  const auto query_result =
      local_store_.ExecuteQuery(core::QueryOrPipeline(query),
                                /*use_previous_results=*/true);
  EXPECT_EQ(1u, query_result.documents().size());
  EXPECT_TRUE(query_result.documents().contains(
      DocumentKey::FromPathString("users/b/items/doc2")));
}

TEST_F(IndexBackfillerTest, AdvancesPastDeletedAndRemovedDocuments) {
  SetMaxDocumentsToProcess(2);

  AddFieldIndex("items", "foo");
  AddDoc("users/a/items/deleted_doc", Version(10), "foo", 1);
  ASSERT_EQ(1, static_cast<int>(local_store_.Backfill()));

  const auto cg_query = testutil::CollectionGroupQuery("items").AddingFilter(
      Filter("foo", "==", 1));
  VerifyQueryResults(cg_query, {"users/a/items/deleted_doc"});

  // Remotely delete deleted_doc (NoDocument) and cache + Remove() another doc
  // across parents, followed by a live doc at a newer read time.
  persistence_->Run("DeleteAndRemoveDocs", [&] {
    remote_document_cache_->Add(
        testutil::DeletedDoc("users/a/items/deleted_doc", 20), Version(20));
    remote_document_cache_->Add(
        Doc("users/b/items/evicted_doc", 10, Map("foo", 1)), Version(30));
    remote_document_cache_->Remove(
        DocumentKey::FromPathString("users/b/items/evicted_doc"));
  });
  AddDoc("users/c/items/live_doc", Version(40), "foo", 1);

  // Batch 1 processes deleted_doc and evicted_doc, removing stale index entries
  // and advancing the offset instead of livelocking.
  ASSERT_EQ(2, static_cast<int>(local_store_.Backfill()));
  VerifyQueryResults(cg_query, {});

  // Batch 2 reaches live_doc cleanly.
  ASSERT_EQ(1, static_cast<int>(local_store_.Backfill()));
  VerifyQueryResults(cg_query, {"users/c/items/live_doc"});
}

TEST_F(IndexBackfillerTest, BackfillsNumericDocumentIdsAtEqualReadTime) {
  SetMaxDocumentsToProcess(2);

  AddFieldIndex("items", "foo");
  AddDoc("users/m/items/A", Version(100), "foo", 1);
  AddDoc("users/m/items/B", Version(100), "foo", 1);
  AddDoc("users/m/items/C", Version(100), "foo", 1);
  AddDoc("users/m/items/__id10__", Version(100), "foo", 1);
  AddDoc("users/m/items/__id2__", Version(100), "foo", 1);

  const auto cg_query = testutil::CollectionGroupQuery("items").AddingFilter(
      Filter("foo", "==", 1));

  // Numeric IDs sort ahead of string IDs in DocumentKey order (__id2__,
  // __id10__, A, B, C).
  ASSERT_EQ(2, static_cast<int>(local_store_.Backfill()));
  VerifyQueryResults(cg_query,
                     {"users/m/items/__id2__", "users/m/items/__id10__"});

  ASSERT_EQ(2, static_cast<int>(local_store_.Backfill()));
  ASSERT_EQ(1, static_cast<int>(local_store_.Backfill()));
  VerifyQueryResults(cg_query,
                     {"users/m/items/__id2__", "users/m/items/__id10__",
                      "users/m/items/A", "users/m/items/B", "users/m/items/C"});
}

TEST(IndexBackfillerRandomizedTest, MultiParentBackfillMatchesFullScan) {
  std::mt19937 rng(17308);
  const std::vector<std::string> collections = {
      "items", "users/a/items", "users/m/items", "users/z/items"};
  const std::vector<std::string> doc_ids = {"doc0", "doc1",    "doc2",    "A",
                                            "B",    "__id2__", "__id10__"};

  for (int trial = 0; trial < 20; ++trial) {
    auto persistence = LevelDbPersistenceForTesting();
    CountingQueryEngine query_engine;
    const auto user = credentials::User::Unauthenticated();
    LocalStore local_store(persistence.get(), &query_engine, user);
    auto* remote_cache = persistence->remote_document_cache();
    auto* overlay_cache = persistence->GetDocumentOverlayCache(user);
    auto* index_manager = persistence->GetIndexManager(user);
    auto* mutation_queue = persistence->GetMutationQueue(user, index_manager);
    LocalDocumentsView oracle_view(remote_cache, mutation_queue, overlay_cache,
                                   index_manager);

    persistence->Run("StartIndexManager", [&] {
      index_manager->Start();
      index_manager->AddFieldIndex(
          MakeFieldIndex("items", "foo", Segment::Kind::kAscending));
    });

    int batch_cap = static_cast<int>(rng() % 6) + 1;
    IndexBackfillerTest::SetMaxDocumentsToProcess(&local_store, batch_cap);

    int next_batch_id = 1;
    int max_read_time = 1;
    auto apply_random_ops = [&](int op_count, int min_read_time) {
      persistence->Run("ApplyRandomOps", [&] {
        for (int i = 0; i < op_count; ++i) {
          const std::string& coll = collections[rng() % collections.size()];
          const std::string& id = doc_ids[rng() % doc_ids.size()];
          std::string path = coll + "/" + id;
          int read_time = min_read_time + static_cast<int>(rng() % 12);
          max_read_time = std::max(max_read_time, read_time);
          int action = static_cast<int>(rng() % 10);

          if (action < 5) {
            int val = (rng() % 2 == 0) ? 1 : 2;
            remote_cache->Add(Doc(path, read_time, Map("foo", val)),
                              Version(read_time));
          } else if (action < 7) {
            remote_cache->Add(testutil::DeletedDoc(path, read_time),
                              Version(read_time));
          } else if (action == 7) {
            remote_cache->Remove(DocumentKey::FromPathString(path));
          } else if (action == 8) {
            int val = (rng() % 2 == 0) ? 1 : 2;
            overlay_cache->SaveOverlays(
                next_batch_id++,
                {{DocumentKey::FromPathString(path),
                  testutil::SetMutation(path, Map("foo", val))}});
          } else {
            overlay_cache->SaveOverlays(
                next_batch_id++,
                {{DocumentKey::FromPathString(path), DeleteMutation(path)}});
          }
        }
      });
    };

    auto assert_matches_full_scan = [&] {
      std::vector<core::Query> queries;
      for (const auto& coll : collections) {
        queries.push_back(Query(coll).AddingFilter(Filter("foo", "==", 1)));
      }
      queries.push_back(testutil::CollectionGroupQuery("items").AddingFilter(
          Filter("foo", "==", 1)));

      for (const auto& query : queries) {
        auto indexed = local_store.ExecuteQuery(core::QueryOrPipeline(query),
                                                /*use_previous_results=*/true);
        auto expected = persistence->Run("FullScanOracle", [&] {
          return oracle_view.GetDocumentsMatchingQuery(
              core::QueryOrPipeline(query), IndexOffset::None());
        });
        ASSERT_EQ(indexed.documents().size(), expected.size())
            << "trial=" << trial << " query=" << query.ToString();
        for (const auto& kv : expected) {
          ASSERT_TRUE(indexed.documents().contains(kv.first))
              << "trial=" << trial << " missing key=" << kv.first.ToString()
              << " query=" << query.ToString();
        }
      }
    };

    // Populate initial multi-parent cache, step partway through backfill,
    // inject newer remote writes/overlays, then drain to completion.
    apply_random_ops(30, /*min_read_time=*/1);
    assert_matches_full_scan();

    for (int step = 0; step < 3; ++step) {
      local_store.Backfill();
      assert_matches_full_scan();
    }

    apply_random_ops(15, /*min_read_time=*/max_read_time + 1);
    assert_matches_full_scan();

    bool drained = false;
    for (int step = 0; step < 100; ++step) {
      size_t processed = local_store.Backfill();
      assert_matches_full_scan();
      if (processed == 0) {
        drained = true;
        break;
      }
    }
    ASSERT_TRUE(drained) << "trial=" << trial << " livelocked during backfill";
    persistence->Shutdown();
  }
}

}  // namespace local
}  // namespace firestore
}  // namespace firebase
