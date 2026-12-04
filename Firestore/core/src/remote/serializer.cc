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

#include "Firestore/core/src/remote/serializer.h"

#include <pb_decode.h>
#include <pb_encode.h>
#include <optional>

#include <algorithm>
#include <functional>
#include <limits>
#include <map>
#include <set>
#include <string>
#include <utility>
#include <vector>

#include "Firestore/Protos/nanopb/google/firestore/v1/document.nanopb.h"
#include "Firestore/Protos/nanopb/google/firestore/v1/firestore.nanopb.h"
#include "Firestore/core/include/firebase/firestore/firestore_errors.h"
#include "Firestore/core/include/firebase/firestore/timestamp.h"
#include "Firestore/core/src/core/bound.h"
#include "Firestore/core/src/core/field_filter.h"
#include "Firestore/core/src/core/pipeline_util.h"
#include "Firestore/core/src/core/query.h"
#include "Firestore/core/src/local/target_data.h"
#include "Firestore/core/src/model/delete_mutation.h"
#include "Firestore/core/src/model/field_path.h"
#include "Firestore/core/src/model/mutable_document.h"
#include "Firestore/core/src/model/patch_mutation.h"
#include "Firestore/core/src/model/resource_path.h"
#include "Firestore/core/src/model/server_timestamp_util.h"
#include "Firestore/core/src/model/set_mutation.h"
#include "Firestore/core/src/model/snapshot_version.h"
#include "Firestore/core/src/model/value_util.h"
#include "Firestore/core/src/model/verify_mutation.h"
#include "Firestore/core/src/nanopb/byte_string.h"
#include "Firestore/core/src/nanopb/nanopb_util.h"
#include "Firestore/core/src/nanopb/reader.h"
#include "Firestore/core/src/nanopb/writer.h"
#include "Firestore/core/src/timestamp_internal.h"
#include "Firestore/core/src/util/comparison.h"
#include "Firestore/core/src/util/hard_assert.h"
#include "Firestore/core/src/util/status.h"
#include "Firestore/core/src/util/statusor.h"
#include "Firestore/core/src/util/string_format.h"
#include "absl/algorithm/container.h"
#include "absl/types/span.h"

namespace firebase {
namespace firestore {
namespace remote {

using core::Bound;
using core::CollectionGroupId;
using core::CompositeFilter;
using core::Direction;
using core::FieldFilter;
using core::Filter;
using core::OrderBy;
using core::Query;
using core::Target;
using local::QueryPurpose;
using local::TargetData;
using model::ArrayTransform;
using model::DatabaseId;
using model::DeepClone;
using model::DeleteMutation;
using model::DocumentKey;
using model::EncodeServerTimestamp;
using model::FieldMask;
using model::FieldPath;
using model::FieldTransform;
using model::IsNaNValue;
using model::IsNullValue;
using model::MutableDocument;
using model::Mutation;
using model::MutationResult;
using model::NaNValue;
using model::NullValue;
using model::NumericIncrementTransform;
using model::NumericMaximumTransform;
using model::NumericMinimumTransform;
using model::ObjectValue;
using model::PatchMutation;
using model::Precondition;
using model::ResourcePath;
using model::ServerTimestampTransform;
using model::SetMutation;
using model::SnapshotVersion;
using model::TargetId;
using model::TransformOperation;
using model::VerifyMutation;
using nanopb::ByteString;
using nanopb::CheckedSize;
using nanopb::MakeArray;
using nanopb::MakeMessage;
using nanopb::MakeSharedMessage;
using nanopb::MakeStringView;
using nanopb::Message;
using nanopb::ReleaseFieldOwnership;
using nanopb::SafeReadBoolean;
using nanopb::SetRepeatedField;
using nanopb::SharedMessage;
using nanopb::Writer;
using remote::WatchChange;
using util::ComparisonResult;
using util::ReadContext;
using util::Status;
using util::StatusOr;
using util::StringFormat;

pb_bytes_array_t* Serializer::EncodeString(const std::string& str) {
  return nanopb::MakeBytesArray(str);
}

std::string Serializer::DecodeString(const pb_bytes_array_t* str) {
  return nanopb::MakeString(str);
}

namespace {

/**
 * Creates the prefix for a fully qualified resource path, without a local path
 * on the end.
 */
ResourcePath DatabaseName(const DatabaseId& database_id) {
  return ResourcePath{"projects", database_id.project_id(), "databases",
                      database_id.database_id()};
}

/**
 * Validates that a path has a prefix that looks like a valid encoded
 * database ID.
 */
bool IsValidResourceName(const ResourcePath& path) {
  // Resource names have at least 4 components (project ID, database ID)
  // and commonly the (root) resource type, e.g. documents
  return path.size() >= 4 && path[0] == "projects" && path[2] == "databases";
}

/**
 * Decodes a fully qualified resource name into a resource path and validates
 * that there is a project and database encoded in the path along with a local
 * path.
 */
ResourcePath ExtractLocalPathFromResourceName(
    ReadContext* context, const ResourcePath& resource_name) {
  if (resource_name.size() <= 4 || resource_name[4] != "documents") {
    context->Fail(StringFormat("Tried to deserialize invalid key %s",
                               resource_name.CanonicalString()));
    return ResourcePath{};
  }
  return resource_name.PopFirst(5);
}

Filter InvalidFilter() {
  // The exact value doesn't matter. Note that there's no way to create the base
  // class `Filter`, so it has to be one of the derived classes.
  return FieldFilter::Create({}, {},
                             MakeSharedMessage(google_firestore_v1_Value{}));
}

FieldPath InvalidFieldPath() {
  return FieldPath::EmptyPath();
}

std::optional<SnapshotVersion> NotNoneVersionOrNullOpt(
    const SnapshotVersion& version) {
  if (version == SnapshotVersion::None()) {
    return std::nullopt;
  } else {
    return version;
  }
}

}  // namespace

Serializer::Serializer(DatabaseId database_id)
    : database_id_(std::move(database_id)) {
}

pb_bytes_array_t* Serializer::EncodeDatabaseName() const {
  return EncodeString(DatabaseName(database_id_).CanonicalString());
}

pb_bytes_array_t* Serializer::EncodeKey(const DocumentKey& key) const {
  return EncodeResourceName(database_id_, key.path());
}

void Serializer::ValidateDocumentKeyPath(
    ReadContext* context, const ResourcePath& resource_name) const {
  if (resource_name.size() < 5) {
    context->Fail(
        StringFormat("Attempted to decode invalid key: '%s'. Should have at "
                     "least 5 segments.",
                     resource_name.CanonicalString()));
  } else if (resource_name[1] != database_id_.project_id()) {
    context->Fail(
        StringFormat("Tried to deserialize key from different project. "
                     "Expected: '%s'. Found: '%s'. (Full key: '%s')",
                     database_id_.project_id(), resource_name[1],
                     resource_name.CanonicalString()));
  } else if (resource_name[3] != database_id_.database_id()) {
    context->Fail(
        StringFormat("Tried to deserialize key from different database. "
                     "Expected: '%s'. Found: '%s'. (Full key: '%s')",
                     database_id_.database_id(), resource_name[3],
                     resource_name.CanonicalString()));
  }
}

DocumentKey Serializer::DecodeKey(ReadContext* context,
                                  const pb_bytes_array_t* name) const {
  ResourcePath resource_name =
      DecodeResourceName(context, MakeStringView(name));
  ValidateDocumentKeyPath(context, resource_name);

  return DecodeKey(context, resource_name);
}

DocumentKey Serializer::DecodeKey(ReadContext* context,
                                  const ResourcePath& resource_name) const {
  ResourcePath local_path =
      ExtractLocalPathFromResourceName(context, resource_name);

  if (!DocumentKey::IsDocumentKey(local_path)) {
    context->Fail(StringFormat("Invalid document key path: %s",
                               local_path.CanonicalString()));
  }

  // Avoid assertion failures in DocumentKey if local_path is invalid.
  if (!context->status().ok()) return DocumentKey{};
  return DocumentKey{std::move(local_path)};
}

pb_bytes_array_t* Serializer::EncodeQueryPath(const ResourcePath& path) const {
  return EncodeResourceName(database_id_, path);
}

ResourcePath Serializer::DecodeQueryPath(ReadContext* context,
                                         absl::string_view name) const {
  ResourcePath resource = DecodeResourceName(context, name);
  if (resource.size() == 4) {
    // In v1beta1 queries for collections at the root did not have a trailing
    // "/documents". In v1 all resource paths contain "/documents". Preserve the
    // ability to read the v1beta1 form for compatibility with queries persisted
    // in the local target cache.
    return ResourcePath::Empty();
  } else {
    return ExtractLocalPathFromResourceName(context, resource);
  }
}

pb_bytes_array_t* Serializer::EncodeResourceName(
    const DatabaseId& database_id, const ResourcePath& path) const {
  return Serializer::EncodeString(DatabaseName(database_id)
                                      .Append("documents")
                                      .Append(path)
                                      .CanonicalString());
}

ResourcePath Serializer::DecodeResourceName(ReadContext* context,
                                            absl::string_view encoded) const {
  auto maybe_resource = ResourcePath::FromStringStatus(encoded);
  if (!maybe_resource.ok()) {
    context->Fail(maybe_resource.status().error_message());
    return {};
  }
  auto resource = std::move(maybe_resource).ConsumeValueOrDie();
  if (!IsValidResourceName(resource)) {
    context->Fail(StringFormat("Tried to deserialize an invalid key: %s",
                               resource.CanonicalString()));
  }
  return resource;
}

google_firestore_v1_Document Serializer::EncodeDocument(
    const DocumentKey& key, const ObjectValue& object_value) const {
  google_firestore_v1_Document result{};

  result.name = EncodeKey(key);

  // Encode Document.fields (unless it's empty)
  const google_firestore_v1_MapValue& map_value = object_value.Get().map_value;
  SetRepeatedField(
      &result.fields, &result.fields_count,
      absl::Span<google_firestore_v1_MapValue_FieldsEntry>(
          map_value.fields, map_value.fields_count),
      [](const google_firestore_v1_MapValue_FieldsEntry& entry) {
        // TODO(mrschmidt): Figure out how to remove this copy
        return google_firestore_v1_Document_FieldsEntry{
            nanopb::MakeBytesArray(entry.key->bytes, entry.key->size),
            *DeepClone(entry.value).release()};
      });

  // Skip Document.create_time and Document.update_time, since they're
  // output-only fields.

  return result;
}

MutableDocument Serializer::DecodeMaybeDocument(
    ReadContext* context,
    google_firestore_v1_BatchGetDocumentsResponse& response) const {
  switch (response.which_result) {
    case google_firestore_v1_BatchGetDocumentsResponse_found_tag:
      return DecodeFoundDocument(context, response);
    case google_firestore_v1_BatchGetDocumentsResponse_missing_tag:
      return DecodeMissingDocument(context, response);
    default:
      context->Fail(
          StringFormat("Unknown result case: %s", response.which_result));
      return MutableDocument::InvalidDocument({});
  }

  UNREACHABLE();
}

MutableDocument Serializer::DecodeFoundDocument(
    ReadContext* context,
    google_firestore_v1_BatchGetDocumentsResponse& response) const {
  HARD_ASSERT(response.which_result ==
                  google_firestore_v1_BatchGetDocumentsResponse_found_tag,
              "Tried to deserialize a found document from a missing document.");

  DocumentKey key = DecodeKey(context, response.found.name);
  ObjectValue value = ObjectValue::FromFieldsEntry(response.found.fields,
                                                   response.found.fields_count);
  SnapshotVersion version = DecodeVersion(context, response.found.update_time);

  if (version == SnapshotVersion::None()) {
    context->Fail("Got a document response with no snapshot version");
  }

  return MutableDocument::FoundDocument(std::move(key), version,
                                        std::move(value));
}

MutableDocument Serializer::DecodeMissingDocument(
    ReadContext* context,
    const google_firestore_v1_BatchGetDocumentsResponse& response) const {
  HARD_ASSERT(response.which_result ==
                  google_firestore_v1_BatchGetDocumentsResponse_missing_tag,
              "Tried to deserialize a missing document from a found document.");

  DocumentKey key = DecodeKey(context, response.missing);
  SnapshotVersion version = DecodeVersion(context, response.read_time);

  if (version == SnapshotVersion::None()) {
    context->Fail("Got a no document response with no snapshot version");
  }

  return MutableDocument::NoDocument(std::move(key), version);
}

google_firestore_v1_Write Serializer::EncodeMutation(
    const Mutation& mutation) const {
  HARD_ASSERT(mutation.is_valid(), "Invalid mutation encountered.");
  google_firestore_v1_Write result{};

  if (!mutation.precondition().is_none()) {
    result.has_current_document = true;
    result.current_document = EncodePrecondition(mutation.precondition());
  }

  SetRepeatedField(&result.update_transforms, &result.update_transforms_count,
                   mutation.field_transforms(), [&](const FieldTransform& t) {
                     return EncodeFieldTransform(t);
                   });

  switch (mutation.type()) {
    case Mutation::Type::Set: {
      result.which_operation = google_firestore_v1_Write_update_tag;
      result.update = EncodeDocument(
          mutation.key(), static_cast<const SetMutation&>(mutation).value());
      return result;
    }

    case Mutation::Type::Patch: {
      result.which_operation = google_firestore_v1_Write_update_tag;
      auto patch_mutation = static_cast<const PatchMutation&>(mutation);
      result.update = EncodeDocument(mutation.key(), patch_mutation.value());
      // Note: the fact that this field is set (even if the mask is empty) is
      // what makes the backend treat this as a patch mutation, not a set
      // mutation.
      result.has_update_mask = true;
      if (patch_mutation.field_mask().value().size() != 0) {
        result.update_mask =
            EncodeFieldMask(patch_mutation.field_mask().value());
      }
      return result;
    }

    case Mutation::Type::Delete: {
      result.which_operation = google_firestore_v1_Write_delete_tag;
      result.delete_ = EncodeKey(mutation.key());
      return result;
    }

    case Mutation::Type::Verify: {
      result.which_operation = google_firestore_v1_Write_verify_tag;
      result.verify = EncodeKey(mutation.key());
      return result;
    }
  }

  UNREACHABLE();
}

Mutation Serializer::DecodeMutation(ReadContext* context,
                                    google_firestore_v1_Write& mutation) const {
  auto precondition = Precondition::None();
  if (mutation.has_current_document) {
    precondition = DecodePrecondition(context, mutation.current_document);
  }

  std::vector<FieldTransform> field_transforms;
  for (size_t i = 0; i < mutation.update_transforms_count; i++) {
    field_transforms.push_back(
        DecodeFieldTransform(context, mutation.update_transforms[i]));
  }

  switch (mutation.which_operation) {
    case google_firestore_v1_Write_update_tag: {
      DocumentKey key = DecodeKey(context, mutation.update.name);
      ObjectValue value = ObjectValue::FromFieldsEntry(
          mutation.update.fields, mutation.update.fields_count);
      if (mutation.has_update_mask) {
        FieldMask mask = DecodeFieldMask(context, mutation.update_mask);
        return PatchMutation(std::move(key), std::move(value), std::move(mask),
                             std::move(precondition),
                             std::move(field_transforms));
      } else {
        return SetMutation(std::move(key), std::move(value),
                           std::move(precondition),
                           std::move(field_transforms));
      }
    }

    case google_firestore_v1_Write_delete_tag:
      return DeleteMutation(DecodeKey(context, mutation.delete_),
                            std::move(precondition));

    case google_firestore_v1_Write_verify_tag: {
      return VerifyMutation(DecodeKey(context, mutation.verify),
                            std::move(precondition));
    }

    default:
      context->Fail(StringFormat("Unknown mutation operation: %s",
                                 mutation.which_operation));
      return {};
  }

  UNREACHABLE();
}

/* static */
google_firestore_v1_Precondition Serializer::EncodePrecondition(
    const Precondition& precondition) {
  google_firestore_v1_Precondition result{};

  switch (precondition.type()) {
    case Precondition::Type::None:
      HARD_FAIL("Can't serialize an empty precondition");

    case Precondition::Type::UpdateTime:
      result.which_condition_type =
          google_firestore_v1_Precondition_update_time_tag;
      result.update_time = EncodeVersion(precondition.update_time());
      return result;

    case Precondition::Type::Exists:
      result.which_condition_type = google_firestore_v1_Precondition_exists_tag;
      result.exists = precondition.exists();
      return result;
  }

  UNREACHABLE();
}

/* static */
Precondition Serializer::DecodePrecondition(
    ReadContext* context,
    const google_firestore_v1_Precondition& precondition) {
  switch (precondition.which_condition_type) {
    // 0 => type unset. nanopb doesn't provide a constant for this, so we use a
    // raw integer.
    case 0:
      return Precondition::None();
    case google_firestore_v1_Precondition_exists_tag: {
      // TODO(rsgowman): Refactor with other instance of bit_cast.

      // Due to the nanopb implementation, precondition.exists could be an
      // integer other than 0 or 1, (such as 2). This leads to undefined
      // behaviour when it's read as a boolean. eg. on at least gcc, the value
      // is treated as both true *and* false. So we'll instead memcpy to an
      // integer (via absl::bit_cast) and compare with 0.
      int bool_as_int = absl::bit_cast<int8_t>(precondition.exists);
      return Precondition::Exists(bool_as_int != 0);
    }
    case google_firestore_v1_Precondition_update_time_tag:
      return Precondition::UpdateTime(
          DecodeVersion(context, precondition.update_time));
  }

  context->Fail(StringFormat("Unknown Precondition type: %s",
                             precondition.which_condition_type));
  return Precondition::None();
}

/* static */
google_firestore_v1_DocumentMask Serializer::EncodeFieldMask(
    const FieldMask& mask) {
  google_firestore_v1_DocumentMask result{};
  SetRepeatedField(
      &result.field_paths, &result.field_paths_count, mask,
      [&](const FieldPath& path) { return EncodeFieldPath(path); });
  return result;
}

/* static */
FieldMask Serializer::DecodeFieldMask(
    ReadContext* context, const google_firestore_v1_DocumentMask& mask) {
  std::set<FieldPath> fields;
  for (size_t i = 0; i < mask.field_paths_count; i++) {
    fields.insert(DecodeFieldPath(context, mask.field_paths[i]));
  }
  return FieldMask(std::move(fields));
}

google_firestore_v1_DocumentTransform_FieldTransform
Serializer::EncodeFieldTransform(const FieldTransform& field_transform) const {
  using Type = TransformOperation::Type;

  google_firestore_v1_DocumentTransform_FieldTransform proto{};
  proto.field_path = EncodeFieldPath(field_transform.path());

  switch (field_transform.transformation().type()) {
    case Type::ServerTimestamp:
      proto.which_transform_type =
          google_firestore_v1_DocumentTransform_FieldTransform_set_to_server_value_tag;  // NOLINT
      proto.set_to_server_value =
          google_firestore_v1_DocumentTransform_FieldTransform_ServerValue_REQUEST_TIME;  // NOLINT
      return proto;

    case Type::ArrayUnion:
      proto.which_transform_type =
          google_firestore_v1_DocumentTransform_FieldTransform_append_missing_elements_tag;  // NOLINT
      // TODO(mrschmidt): Figure out how to remove this copy
      proto.append_missing_elements =
          *DeepClone(
               ArrayTransform(field_transform.transformation()).elements())
               .release();
      return proto;

    case Type::ArrayRemove:
      proto.which_transform_type =
          google_firestore_v1_DocumentTransform_FieldTransform_remove_all_from_array_tag;  // NOLINT
      // TODO(mrschmidt): Figure out how to remove this copy
      proto.remove_all_from_array =
          *DeepClone(
               ArrayTransform(field_transform.transformation()).elements())
               .release();
      return proto;

    case Type::Increment: {
      proto.which_transform_type =
          google_firestore_v1_DocumentTransform_FieldTransform_increment_tag;
      const auto& increment = static_cast<const NumericIncrementTransform&>(
          field_transform.transformation());
      proto.increment = *DeepClone(increment.operand()).release();
      return proto;
    }

    case Type::Minimum: {
      proto.which_transform_type =
          google_firestore_v1_DocumentTransform_FieldTransform_minimum_tag;
      const auto& minimum = static_cast<const NumericMinimumTransform&>(
          field_transform.transformation());
      proto.minimum = *DeepClone(minimum.operand()).release();
      return proto;
    }

    case Type::Maximum: {
      proto.which_transform_type =
          google_firestore_v1_DocumentTransform_FieldTransform_maximum_tag;
      const auto& maximum = static_cast<const NumericMaximumTransform&>(
          field_transform.transformation());
      proto.maximum = *DeepClone(maximum.operand()).release();
      return proto;
    }
  }

  UNREACHABLE();
}

FieldTransform Serializer::DecodeFieldTransform(
    ReadContext* context,
    google_firestore_v1_DocumentTransform_FieldTransform& proto) const {
  FieldPath field = DecodeFieldPath(context, proto.field_path);

  switch (proto.which_transform_type) {
    case google_firestore_v1_DocumentTransform_FieldTransform_set_to_server_value_tag: {  // NOLINT
      HARD_ASSERT(
          proto.set_to_server_value ==
              google_firestore_v1_DocumentTransform_FieldTransform_ServerValue_REQUEST_TIME,  // NOLINT
          "Unknown transform setToServerValue: %s", proto.set_to_server_value);

      return FieldTransform(std::move(field), ServerTimestampTransform());
    }

    case google_firestore_v1_DocumentTransform_FieldTransform_append_missing_elements_tag: {  // NOLINT
      FieldTransform field_transform(
          std::move(field),
          ArrayTransform(TransformOperation::Type::ArrayUnion,
                         MakeMessage(proto.append_missing_elements)));
      // Release field ownership to prevent double-freeing. The values are now
      // owned by the FieldTransform.
      proto.append_missing_elements = {};
      return field_transform;
    }

    case google_firestore_v1_DocumentTransform_FieldTransform_remove_all_from_array_tag: {  // NOLINT
      FieldTransform field_transform(
          std::move(field),
          ArrayTransform(TransformOperation::Type::ArrayRemove,
                         MakeMessage(proto.remove_all_from_array)));
      // Release field ownership to prevent double-freeing. The values are now
      // owned by the FieldTransform.
      proto.append_missing_elements = {};
      return field_transform;
    }

    case google_firestore_v1_DocumentTransform_FieldTransform_increment_tag: {
      FieldTransform field_transform(
          std::move(field),
          NumericIncrementTransform(MakeMessage(proto.increment)));
      proto.increment = {};
      return field_transform;
    }

    case google_firestore_v1_DocumentTransform_FieldTransform_minimum_tag: {
      FieldTransform field_transform(
          std::move(field),
          NumericMinimumTransform(MakeMessage(proto.minimum)));
      proto.minimum = {};
      return field_transform;
    }

    case google_firestore_v1_DocumentTransform_FieldTransform_maximum_tag: {
      FieldTransform field_transform(
          std::move(field),
          NumericMaximumTransform(MakeMessage(proto.maximum)));
      proto.maximum = {};
      return field_transform;
    }
  }

  UNREACHABLE();
}

google_firestore_v1_Target Serializer::EncodeTarget(
    const TargetData& target_data) const {
  google_firestore_v1_Target result{};
  const core::TargetOrPipeline& target_or_pipeline =
      target_data.target_or_pipeline();

  if (target_or_pipeline.IsPipeline()) {
    result.which_target_type = google_firestore_v1_Target_pipeline_query_tag;
    result.target_type.pipeline_query.which_pipeline_type =
        google_firestore_v1_Target_PipelineQueryTarget_structured_pipeline_tag;
    result.target_type.pipeline_query.structured_pipeline =
        EncodeRealtimePipeline(target_or_pipeline.pipeline());
  } else if (target_or_pipeline.target().IsDocumentQuery()) {
    result.which_target_type = google_firestore_v1_Target_documents_tag;
    result.target_type.documents =
        EncodeDocumentsTarget(target_or_pipeline.target());
  } else {  // query target
    result.which_target_type = google_firestore_v1_Target_query_tag;
    result.target_type.query = EncodeQueryTarget(target_or_pipeline.target());
  }

  result.target_id = target_data.target_id();
  if (!target_data.resume_token().empty()) {
    result.which_resume_type = google_firestore_v1_Target_resume_token_tag;
    result.resume_type.resume_token =
        nanopb::CopyBytesArray(target_data.resume_token().get());

    if (target_data.expected_count().has_value()) {
      result.has_expected_count = true;
      result.expected_count.value = target_data.expected_count().value();
    }
  } else if (target_data.snapshot_version().CompareTo(
                 SnapshotVersion::None()) == ComparisonResult::Descending) {
    result.which_resume_type = google_firestore_v1_Target_read_time_tag;
    result.resume_type.read_time =
        EncodeVersion(target_data.snapshot_version());

    if (target_data.expected_count().has_value()) {
      result.has_expected_count = true;
      result.expected_count.value = target_data.expected_count().value();
    }
  }

  return result;
}

google_firestore_v1_Target_DocumentsTarget Serializer::EncodeDocumentsTarget(
    const core::Target& target) const {
  google_firestore_v1_Target_DocumentsTarget result{};

  result.documents_count = 1;
  result.documents = MakeArray<pb_bytes_array_t*>(result.documents_count);
  result.documents[0] = EncodeQueryPath(target.path());

  return result;
}

Target Serializer::DecodeDocumentsTarget(
    ReadContext* context,
    const google_firestore_v1_Target_DocumentsTarget& proto) const {
  if (proto.documents_count != 1) {
    context->Fail(
        StringFormat("DocumentsTarget contained other than 1 document %s",
                     proto.documents_count));
    return {};
  }

  ResourcePath path =
      DecodeQueryPath(context, DecodeString(proto.documents[0]));
  return Query(std::move(path)).ToTarget();
}

google_firestore_v1_Target_QueryTarget Serializer::EncodeQueryTarget(
    const core::Target& target) const {
  google_firestore_v1_Target_QueryTarget result{};
  result.which_query_type =
      google_firestore_v1_Target_QueryTarget_structured_query_tag;

  pb_size_t from_count = 1;
  result.structured_query.from_count = from_count;
  result.structured_query.from =
      MakeArray<google_firestore_v1_StructuredQuery_CollectionSelector>(
          from_count);
  google_firestore_v1_StructuredQuery_CollectionSelector& from =
      result.structured_query.from[0];

  // Dissect the path into parent, collection_id and optional key filter.
  const ResourcePath& path = target.path();
  if (target.collection_group()) {
    HARD_ASSERT(
        path.size() % 2 == 0,
        "Collection group queries should be within a document path or root.");
    result.parent = EncodeQueryPath(path);

    from.collection_id = EncodeString(*target.collection_group());
    from.all_descendants = true;

  } else {
    HARD_ASSERT(path.size() % 2 != 0,
                "Document queries with filters are not supported.");
    result.parent = EncodeQueryPath(path.PopLast());
    from.collection_id = EncodeString(path.last_segment());
  }

  // Encode the filters.
  const auto& filter_list = target.filters();
  if (!filter_list.empty()) {
    result.structured_query.where = EncodeFilters(filter_list);
  }

  const auto& orders = target.order_bys();
  if (!orders.empty()) {
    result.structured_query.order_by_count = CheckedSize(orders.size());
    result.structured_query.order_by = EncodeOrderBys(orders);
  }

  if (target.limit() != Target::kNoLimit) {
    result.structured_query.has_limit = true;
    result.structured_query.limit.value = target.limit();
  }

  if (target.start_at()) {
    result.structured_query.start_at =
        EncodeCursor(target.start_at()->position(),
                     /* before= */ target.start_at()->inclusive());
  }

  if (target.end_at()) {
    result.structured_query.end_at = EncodeCursor(
        target.end_at()->position(), /*before*/ !target.end_at()->inclusive());
  }

  return result;
}

Target Serializer::DecodeStructuredQuery(
    ReadContext* context,
    pb_bytes_array_t* parent,
    google_firestore_v1_StructuredQuery& query) const {
  ResourcePath path = DecodeQueryPath(context, DecodeString(parent));

  CollectionGroupId collection_group;
  size_t from_count = query.from_count;
  if (from_count > 0) {
    if (from_count != 1) {
      context->Fail(
          "StructuredQuery.from with more than one collection is not "
          "supported.");
      return {};
    }

    google_firestore_v1_StructuredQuery_CollectionSelector& from =
        query.from[0];
    auto collection_id = DecodeString(from.collection_id);
    if (from.all_descendants) {
      collection_group = std::make_shared<const std::string>(collection_id);
    } else {
      path = path.Append(collection_id);
    }
  }

  std::vector<Filter> filter_by;
  if (query.where.which_filter_type != 0) {
    filter_by = DecodeFilters(context, query.where);
  }

  std::vector<OrderBy> order_by;
  if (query.order_by_count > 0) {
    order_by = DecodeOrderBys(context, query.order_by, query.order_by_count);
  }

  int32_t limit = Target::kNoLimit;
  if (query.has_limit) {
    limit = query.limit.value;
  }

  std::optional<Bound> start_at;
  if (query.start_at.values_count > 0) {
    bool inclusive = query.start_at.before;
    start_at = Bound::FromValue(DecodeCursorValue(query.start_at), inclusive);
  }

  std::optional<Bound> end_at;
  if (query.end_at.values_count > 0) {
    bool inclusive = !query.end_at.before;
    end_at = Bound::FromValue(DecodeCursorValue(query.end_at), inclusive);
  }

  return Target(std::move(path), std::move(collection_group),
                std::move(filter_by), std::move(order_by), limit,
                std::move(start_at), std::move(end_at));
}

Target Serializer::DecodeQueryTarget(
    ReadContext* context, google_firestore_v1_Target_QueryTarget& query) const {
  // The QueryTarget oneof only has a single valid value.
  if (query.which_query_type !=
      google_firestore_v1_Target_QueryTarget_structured_query_tag) {
    context->Fail(
        StringFormat("Unknown query_type: %s", query.which_query_type));
    return {};
  }

  return DecodeStructuredQuery(context, query.parent, query.structured_query);
}

google_firestore_v1_StructuredQuery_Filter Serializer::EncodeFilters(
    const std::vector<Filter>& filter_list) const {
  return EncodeCompositeFilter(CompositeFilter::Create(
      std::vector<Filter>(filter_list), CompositeFilter::Operator::And));
}

std::vector<Filter> Serializer::DecodeFilters(
    ReadContext* context,
    google_firestore_v1_StructuredQuery_Filter& proto) const {
  Filter decoded_filter = DecodeFilter(context, proto).ValueOrDie();

  // Instead of a singletonList containing AND(F1, F2, ...), we can return
  // a list containing F1, F2, ...
  if (decoded_filter.IsACompositeFilter()) {
    CompositeFilter composite_filter(decoded_filter);
    if (composite_filter.IsFlatConjunction()) {
      return composite_filter.filters();
    }
  }

  return {decoded_filter};
}

StatusOr<Filter> Serializer::DecodeFilter(
    ReadContext* context,
    google_firestore_v1_StructuredQuery_Filter& proto) const {
  switch (proto.which_filter_type) {
    case google_firestore_v1_StructuredQuery_Filter_composite_filter_tag:
      return DecodeCompositeFilter(context, proto.composite_filter);

    case google_firestore_v1_StructuredQuery_Filter_unary_filter_tag:
      return DecodeUnaryFilter(context, proto.unary_filter);

    case google_firestore_v1_StructuredQuery_Filter_field_filter_tag:
      return DecodeFieldFilter(context, proto.field_filter);

    default:
      std::string description = StringFormat(
          "Unrecognized Filter.which_filter_type %s", proto.which_filter_type);
      context->Fail(description);
      return util::Status(Error::kErrorDataLoss, description);
  }
}

google_firestore_v1_StructuredQuery_Filter Serializer::EncodeFilter(
    const Filter& filter) const {
  if (filter.IsAFieldFilter()) {
    const FieldFilter field_filter(filter);
    return EncodeUnaryOrFieldFilter(field_filter);
  } else if (filter.IsACompositeFilter()) {
    const CompositeFilter composite_filter(filter);
    return EncodeCompositeFilter(composite_filter);
  } else {
    HARD_FAIL("Unrecognized filter type %s", filter.ToString());
  }
}

google_firestore_v1_StructuredQuery_Filter Serializer::EncodeUnaryOrFieldFilter(
    const FieldFilter& filter) const {
  google_firestore_v1_StructuredQuery_Filter result{};

  bool is_unary = (filter.op() == FieldFilter::Operator::Equal ||
                   filter.op() == FieldFilter::Operator::NotEqual) &&
                  (IsNaNValue(filter.value()) || IsNullValue(filter.value()));
  if (is_unary) {
    result.which_filter_type =
        google_firestore_v1_StructuredQuery_Filter_unary_filter_tag;
    result.unary_filter.which_operand_type =
        google_firestore_v1_StructuredQuery_UnaryFilter_field_tag;
    result.unary_filter.field.field_path = EncodeFieldPath(filter.field());

    bool is_equality = filter.op() == FieldFilter::Operator::Equal;
    if (IsNaNValue(filter.value())) {
      result.unary_filter.op =
          is_equality
              ? google_firestore_v1_StructuredQuery_UnaryFilter_Operator_IS_NAN
              : google_firestore_v1_StructuredQuery_UnaryFilter_Operator_IS_NOT_NAN;  // NOLINT

    } else if (IsNullValue(filter.value())) {
      result.unary_filter.op =
          is_equality
              ? google_firestore_v1_StructuredQuery_UnaryFilter_Operator_IS_NULL
              : google_firestore_v1_StructuredQuery_UnaryFilter_Operator_IS_NOT_NULL;  // NOLINT

    } else {
      HARD_FAIL("Expected a unary filter");
    }

    return result;
  }

  result.which_filter_type =
      google_firestore_v1_StructuredQuery_Filter_field_filter_tag;

  result.field_filter.field.field_path = EncodeFieldPath(filter.field());
  result.field_filter.op = EncodeFieldFilterOperator(filter.op());
  // TODO(mrschmidt): Figure out how to remove this copy
  result.field_filter.value = *DeepClone(filter.value()).release();

  return result;
}

google_firestore_v1_StructuredQuery_Filter Serializer::EncodeCompositeFilter(
    const core::CompositeFilter& filter) const {
  // If there's only one filter in the composite filter, use it directly.
  if (filter.filters().size() == 1U) {
    return EncodeFilter(filter.filters()[0]);
  }

  google_firestore_v1_StructuredQuery_Filter result{};
  result.which_filter_type =
      google_firestore_v1_StructuredQuery_Filter_composite_filter_tag;
  google_firestore_v1_StructuredQuery_CompositeFilter& composite =
      result.composite_filter;
  composite.op = EncodeCompositeFilterOperator(filter.op());

  SetRepeatedField(&composite.filters, &composite.filters_count,
                   filter.filters(),
                   [&](const Filter& f) { return EncodeFilter(f); });

  return result;
}

Filter Serializer::DecodeFieldFilter(
    ReadContext* context,
    google_firestore_v1_StructuredQuery_FieldFilter& field_filter) const {
  FieldPath field_path =
      DecodeFieldPath(context, field_filter.field.field_path);
  FieldFilter::Operator op =
      DecodeFieldFilterOperator(context, field_filter.op);
  Filter result = FieldFilter::Create(std::move(field_path), op,
                                      MakeSharedMessage(field_filter.value));
  field_filter.value = {};  // Release field ownership
  return result;
}

Filter Serializer::DecodeUnaryFilter(
    ReadContext* context,
    const google_firestore_v1_StructuredQuery_UnaryFilter& unary) const {
  HARD_ASSERT(unary.which_operand_type ==
                  google_firestore_v1_StructuredQuery_UnaryFilter_field_tag,
              "Unexpected UnaryFilter.which_operand_type: %s",
              unary.which_operand_type);

  FieldPath field = DecodeFieldPath(context, unary.field.field_path);

  switch (unary.op) {
    case google_firestore_v1_StructuredQuery_UnaryFilter_Operator_IS_NULL:
      return FieldFilter::Create(field, FieldFilter::Operator::Equal,
                                 DeepClone(NullValue()));

    case google_firestore_v1_StructuredQuery_UnaryFilter_Operator_IS_NAN:
      return FieldFilter::Create(field, FieldFilter::Operator::Equal,
                                 DeepClone(NaNValue()));

    case google_firestore_v1_StructuredQuery_UnaryFilter_Operator_IS_NOT_NULL:
      return FieldFilter::Create(field, FieldFilter::Operator::NotEqual,
                                 DeepClone(NullValue()));

    case google_firestore_v1_StructuredQuery_UnaryFilter_Operator_IS_NOT_NAN:
      return FieldFilter::Create(field, FieldFilter::Operator::NotEqual,
                                 DeepClone(NaNValue()));

    default:
      context->Fail(StringFormat("Unrecognized UnaryFilter.op %s", unary.op));
      return InvalidFilter();
  }
}

core::Filter Serializer::DecodeCompositeFilter(
    ReadContext* context,
    const google_firestore_v1_StructuredQuery_CompositeFilter& composite)
    const {
  std::vector<core::Filter> filters;
  for (pb_size_t i = 0; i != composite.filters_count; ++i) {
    auto& filter = composite.filters[i];
    filters.push_back(DecodeFilter(context, filter).ValueOrDie());
  }

  return CompositeFilter::Create(
      std::move(filters), DecodeCompositeFilterOperator(context, composite.op));
}

google_firestore_v1_StructuredQuery_FieldFilter_Operator
Serializer::EncodeFieldFilterOperator(FieldFilter::Operator op) const {
  switch (op) {
    case FieldFilter::Operator::LessThan:
      return google_firestore_v1_StructuredQuery_FieldFilter_Operator_LESS_THAN;

    case FieldFilter::Operator::LessThanOrEqual:
      return google_firestore_v1_StructuredQuery_FieldFilter_Operator_LESS_THAN_OR_EQUAL;  // NOLINT

    case FieldFilter::Operator::GreaterThan:
      return google_firestore_v1_StructuredQuery_FieldFilter_Operator_GREATER_THAN;  // NOLINT

    case FieldFilter::Operator::GreaterThanOrEqual:
      return google_firestore_v1_StructuredQuery_FieldFilter_Operator_GREATER_THAN_OR_EQUAL;  // NOLINT

    case FieldFilter::Operator::Equal:
      return google_firestore_v1_StructuredQuery_FieldFilter_Operator_EQUAL;

    case FieldFilter::Operator::NotEqual:
      return google_firestore_v1_StructuredQuery_FieldFilter_Operator_NOT_EQUAL;

    case FieldFilter::Operator::ArrayContains:
      return google_firestore_v1_StructuredQuery_FieldFilter_Operator_ARRAY_CONTAINS;  // NOLINT

    case FieldFilter::Operator::In:
      return google_firestore_v1_StructuredQuery_FieldFilter_Operator_IN;

    case FieldFilter::Operator::ArrayContainsAny:
      return google_firestore_v1_StructuredQuery_FieldFilter_Operator_ARRAY_CONTAINS_ANY;  // NOLINT

    case FieldFilter::Operator::NotIn:
      return google_firestore_v1_StructuredQuery_FieldFilter_Operator_NOT_IN;  // NOLINT

    default:
      HARD_FAIL("Unhandled FieldFilter::Operator: %s", op);
  }
}

google_firestore_v1_StructuredQuery_CompositeFilter_Operator
Serializer::EncodeCompositeFilterOperator(CompositeFilter::Operator op) const {
  switch (op) {
    case CompositeFilter::Operator::And:
      return google_firestore_v1_StructuredQuery_CompositeFilter_Operator_AND;

    case CompositeFilter::Operator::Or:
      return google_firestore_v1_StructuredQuery_CompositeFilter_Operator_OR;

    default:
      HARD_FAIL("Unhandled CompositeFilter::Operator: %s", op);
  }
}

FieldFilter::Operator Serializer::DecodeFieldFilterOperator(
    ReadContext* context,
    google_firestore_v1_StructuredQuery_FieldFilter_Operator op) const {
  switch (op) {
    case google_firestore_v1_StructuredQuery_FieldFilter_Operator_LESS_THAN:
      return FieldFilter::Operator::LessThan;

    case google_firestore_v1_StructuredQuery_FieldFilter_Operator_LESS_THAN_OR_EQUAL:  // NOLINT
      return FieldFilter::Operator::LessThanOrEqual;

    case google_firestore_v1_StructuredQuery_FieldFilter_Operator_GREATER_THAN:
      return FieldFilter::Operator::GreaterThan;

    case google_firestore_v1_StructuredQuery_FieldFilter_Operator_GREATER_THAN_OR_EQUAL:  // NOLINT
      return FieldFilter::Operator::GreaterThanOrEqual;

    case google_firestore_v1_StructuredQuery_FieldFilter_Operator_EQUAL:
      return FieldFilter::Operator::Equal;

    case google_firestore_v1_StructuredQuery_FieldFilter_Operator_NOT_EQUAL:
      return FieldFilter::Operator::NotEqual;

    case google_firestore_v1_StructuredQuery_FieldFilter_Operator_ARRAY_CONTAINS:  // NOLINT
      return FieldFilter::Operator::ArrayContains;

    case google_firestore_v1_StructuredQuery_FieldFilter_Operator_IN:
      return FieldFilter::Operator::In;

    case google_firestore_v1_StructuredQuery_FieldFilter_Operator_ARRAY_CONTAINS_ANY:  // NOLINT
      return FieldFilter::Operator::ArrayContainsAny;

    case google_firestore_v1_StructuredQuery_FieldFilter_Operator_NOT_IN:  // NOLINT
      return FieldFilter::Operator::NotIn;

    default:
      context->Fail(StringFormat("Unhandled FieldFilter.op: %s", op));
      return FieldFilter::Operator{};
  }
}

CompositeFilter::Operator Serializer::DecodeCompositeFilterOperator(
    ReadContext* context,
    google_firestore_v1_StructuredQuery_CompositeFilter_Operator op) const {
  switch (op) {
    case google_firestore_v1_StructuredQuery_CompositeFilter_Operator_AND:
      return CompositeFilter::Operator::And;

    case google_firestore_v1_StructuredQuery_CompositeFilter_Operator_OR:
      return CompositeFilter::Operator::Or;

    default:
      context->Fail(StringFormat("Unhandled CompositeFilter.op: %s", op));
      return CompositeFilter::Operator{};
  }
}

google_firestore_v1_StructuredQuery_Order* Serializer::EncodeOrderBys(
    const std::vector<OrderBy>& orders) const {
  auto* result = MakeArray<google_firestore_v1_StructuredQuery_Order>(
      CheckedSize(orders.size()));

  int i = 0;
  for (const OrderBy& order : orders) {
    auto& encoded_order = result[i];

    encoded_order.field.field_path = EncodeFieldPath(order.field());
    auto dir = order.ascending()
                   ? google_firestore_v1_StructuredQuery_Direction_ASCENDING
                   : google_firestore_v1_StructuredQuery_Direction_DESCENDING;
    encoded_order.direction = dir;

    ++i;
  }

  return result;
}

std::vector<OrderBy> Serializer::DecodeOrderBys(
    ReadContext* context,
    google_firestore_v1_StructuredQuery_Order* order_bys,
    pb_size_t size) const {
  std::vector<OrderBy> result;
  result.reserve(size);

  for (pb_size_t i = 0; i != size; ++i) {
    result.push_back(DecodeOrderBy(context, order_bys[i]));
  }

  return result;
}

OrderBy Serializer::DecodeOrderBy(
    ReadContext* context,
    const google_firestore_v1_StructuredQuery_Order& order_by) const {
  auto field_path = DecodeFieldPath(context, order_by.field.field_path);

  Direction direction;
  switch (order_by.direction) {
    case google_firestore_v1_StructuredQuery_Direction_ASCENDING:
      direction = Direction::Ascending;
      break;

    case google_firestore_v1_StructuredQuery_Direction_DESCENDING:
      direction = Direction::Descending;
      break;

    default:
      context->Fail(StringFormat(
          "Unrecognized google_firestore_v1_StructuredQuery_Direction %s",
          order_by.direction));
      return OrderBy{};
  }

  return OrderBy(std::move(field_path), direction);
}

google_firestore_v1_Cursor Serializer::EncodeCursor(
    const nanopb::SharedMessage<google_firestore_v1_ArrayValue>& bound,
    bool before) const {
  google_firestore_v1_Cursor result{};
  result.before = before;
  SetRepeatedField(
      &result.values, &result.values_count,
      absl::Span<google_firestore_v1_Value>(bound->values, bound->values_count),
      [](const google_firestore_v1_Value& value) {
        return *DeepClone(value).release();
      });
  return result;
}

nanopb::SharedMessage<google_firestore_v1_ArrayValue>
Serializer::DecodeCursorValue(google_firestore_v1_Cursor& cursor) const {
  SharedMessage<google_firestore_v1_ArrayValue> index_components{{}};
  SetRepeatedField(&index_components->values, &index_components->values_count,
                   absl::Span<google_firestore_v1_Value>(cursor.values,
                                                         cursor.values_count));
  // Prevent double-freeing of the cursors's fields. The fields are now owned by
  // the bound.
  ReleaseFieldOwnership(cursor.values, cursor.values_count);

  return index_components;
}

namespace {
template <typename T>
google_firestore_v1_StructuredPipeline EncodeStages(
    const std::vector<std::shared_ptr<T>>& stage_list) {
  google_firestore_v1_StructuredPipeline result;

  result.pipeline = google_firestore_v1_Pipeline{};
  nanopb::SetRepeatedField(
      &result.pipeline.stages, &result.pipeline.stages_count, stage_list,
      [](const std::shared_ptr<api::Stage>& arg) { return arg->to_proto(); });

  result.options_count = 0;
  result.options = nullptr;

  return result;
}
}  // namespace

google_firestore_v1_StructuredPipeline Serializer::EncodePipeline(
    const api::Pipeline& pipeline) const {
  return EncodeStages(pipeline.stages());
}

google_firestore_v1_StructuredPipeline Serializer::EncodeRealtimePipeline(
    const api::RealtimePipeline& pipeline) const {
  return EncodeStages(pipeline.rewritten_stages());
}

/* static */
pb_bytes_array_t* Serializer::EncodeFieldPath(const FieldPath& field_path) {
  return EncodeString(field_path.CanonicalString());
}

/* static */
FieldPath Serializer::DecodeFieldPath(ReadContext* context,
                                      const pb_bytes_array_t* field_path) {
  absl::string_view str = MakeStringView(field_path);
  StatusOr<FieldPath> decoded_path = FieldPath::FromServerFormatView(str);
  if (!decoded_path.ok()) {
    context->set_status(decoded_path.status());
    return InvalidFieldPath();
  }
  return decoded_path.ConsumeValueOrDie();
}

google_protobuf_Timestamp Serializer::EncodeVersion(
    const SnapshotVersion& version) {
  return EncodeTimestamp(version.timestamp());
}

google_protobuf_Timestamp Serializer::EncodeTimestamp(
    const Timestamp& timestamp_value) {
  google_protobuf_Timestamp result{};
  result.seconds = timestamp_value.seconds();
  result.nanos = timestamp_value.nanoseconds();
  return result;
}

SnapshotVersion Serializer::DecodeVersion(
    ReadContext* context, const google_protobuf_Timestamp& proto) {
  return SnapshotVersion{DecodeTimestamp(context, proto)};
}

Timestamp Serializer::DecodeTimestamp(
    ReadContext* context, const google_protobuf_Timestamp& timestamp_proto) {
  auto decoded = TimestampInternal::FromUntrustedSecondsAndNanos(
      timestamp_proto.seconds, timestamp_proto.nanos);

  if (!decoded.ok()) {
    context->Fail(
        "Failed to decode into valid protobuf Timestamp with error '%s'",
        decoded.status().error_message());
    return {};
  }
  return decoded.ConsumeValueOrDie();
}

MutationResult Serializer::DecodeMutationResult(
    ReadContext* context,
    google_firestore_v1_WriteResult& write_result,
    const SnapshotVersion& commit_version) const {
  // NOTE: Deletes don't have an update_time, use commit_version instead.
  SnapshotVersion version =
      write_result.has_update_time
          ? DecodeVersion(context, write_result.update_time)
          : commit_version;

  Message<google_firestore_v1_ArrayValue> transform_results;
  SetRepeatedField(&transform_results->values, &transform_results->values_count,
                   absl::Span<google_firestore_v1_Value>(
                       write_result.transform_results,
                       write_result.transform_results_count));
  // Prevent double-freeing of the transform result. The fields are now owned by
  // the mutation result.
  ReleaseFieldOwnership(write_result.transform_results,
                        write_result.transform_results_count);
  return MutationResult(version, std::move(transform_results));
}

std::vector<google_firestore_v1_ListenRequest_LabelsEntry>
Serializer::EncodeListenRequestLabels(const TargetData& target_data) const {
  std::vector<google_firestore_v1_ListenRequest_LabelsEntry> result;
  auto value = EncodeLabel(target_data.purpose());
  if (value.empty()) {
    return result;
  }

  result.push_back({/* key */ EncodeString("goog-listen-tags"),
                    /* value */ EncodeString(value)});

  return result;
}

std::string Serializer::EncodeLabel(QueryPurpose purpose) const {
  switch (purpose) {
    case QueryPurpose::Listen:
      return "";
    case QueryPurpose::ExistenceFilterMismatch:
      return "existence-filter-mismatch";
    case QueryPurpose::ExistenceFilterMismatchBloom:
      return "existence-filter-mismatch-bloom";
    case QueryPurpose::LimboResolution:
      return "limbo-document";
  }
  UNREACHABLE();
}

std::unique_ptr<WatchChange> Serializer::DecodeWatchChange(
    ReadContext* context,
    google_firestore_v1_ListenResponse& watch_change) const {
  switch (watch_change.which_response_type) {
    case google_firestore_v1_ListenResponse_target_change_tag:
      return DecodeTargetChange(context, watch_change.target_change);

    case google_firestore_v1_ListenResponse_document_change_tag:
      return DecodeDocumentChange(context, watch_change.document_change);

    case google_firestore_v1_ListenResponse_document_delete_tag:
      return DecodeDocumentDelete(context, watch_change.document_delete);

    case google_firestore_v1_ListenResponse_document_remove_tag:
      return DecodeDocumentRemove(context, watch_change.document_remove);

    case google_firestore_v1_ListenResponse_filter_tag:
      return DecodeExistenceFilterWatchChange(context, watch_change.filter);
  }

  // Occasionally Watch will send response_type == 0 (which isn't a valid tag in
  // the enumeration). This has only been observed in tests running against the
  // emulator on Forge. Failing here causes the stream to restart with no ill
  // effects.
  context->Fail(StringFormat("Unknown WatchChange.response_type: %s",
                             watch_change.which_response_type));
  return {};
}

SnapshotVersion Serializer::DecodeVersionFromListenResponse(
    ReadContext* context,
    const google_firestore_v1_ListenResponse& listen_response) const {
  // We have only reached a consistent snapshot for the entire stream if there
  // is a read_time set and it applies to all targets (i.e. the list of targets
  // is empty). The backend is guaranteed to send such responses.
  if (listen_response.which_response_type !=
      google_firestore_v1_ListenResponse_target_change_tag) {
    return SnapshotVersion::None();
  }
  if (listen_response.target_change.target_ids_count != 0) {
    return SnapshotVersion::None();
  }

  return DecodeVersion(context, listen_response.target_change.read_time);
}

std::unique_ptr<WatchChange> Serializer::DecodeTargetChange(
    ReadContext* context,
    const google_firestore_v1_TargetChange& change) const {
  WatchTargetChangeState state =
      DecodeTargetChangeState(context, change.target_change_type);
  std::vector<TargetId> target_ids(change.target_ids,
                                   change.target_ids + change.target_ids_count);
  ByteString resume_token(change.resume_token);

  util::Status cause;
  if (change.has_cause) {
    cause = util::Status{static_cast<Error>(change.cause.code),
                         DecodeString(change.cause.message)};
  }

  return absl::make_unique<WatchTargetChange>(
      state, std::move(target_ids), std::move(resume_token), std::move(cause));
}

WatchTargetChangeState Serializer::DecodeTargetChangeState(
    ReadContext*,
    const google_firestore_v1_TargetChange_TargetChangeType state) {
  switch (state) {
    case google_firestore_v1_TargetChange_TargetChangeType_NO_CHANGE:
      return WatchTargetChangeState::NoChange;
    case google_firestore_v1_TargetChange_TargetChangeType_ADD:
      return WatchTargetChangeState::Added;
    case google_firestore_v1_TargetChange_TargetChangeType_REMOVE:
      return WatchTargetChangeState::Removed;
    case google_firestore_v1_TargetChange_TargetChangeType_CURRENT:
      return WatchTargetChangeState::Current;
    case google_firestore_v1_TargetChange_TargetChangeType_RESET:
      return WatchTargetChangeState::Reset;
  }
  UNREACHABLE();
}

std::unique_ptr<WatchChange> Serializer::DecodeDocumentChange(
    ReadContext* context, google_firestore_v1_DocumentChange& change) const {
  ObjectValue value = ObjectValue::FromFieldsEntry(
      change.document.fields, change.document.fields_count);
  DocumentKey key = DecodeKey(context, change.document.name);

  HARD_ASSERT(change.document.has_update_time,
              "Got a document change with no snapshot version");
  SnapshotVersion version = DecodeVersion(context, change.document.update_time);

  // TODO(b/142956770): other platforms memoize `change.document` inside the
  // `Document`. This currently cannot be implemented efficiently because it
  // would require a reference-counted ownership model for the proto (copying it
  // would defeat the purpose). Note, however, that even without this
  // optimization C++ implementation is on par with the preceding Objective-C
  // implementation.
  MutableDocument document =
      MutableDocument::FoundDocument(key, version, std::move(value));

  std::vector<TargetId> updated_target_ids(
      change.target_ids, change.target_ids + change.target_ids_count);
  std::vector<TargetId> removed_target_ids(
      change.removed_target_ids,
      change.removed_target_ids + change.removed_target_ids_count);

  return absl::make_unique<DocumentWatchChange>(
      std::move(updated_target_ids), std::move(removed_target_ids),
      std::move(key), std::move(document));
}

std::unique_ptr<WatchChange> Serializer::DecodeDocumentDelete(
    ReadContext* context,
    const google_firestore_v1_DocumentDelete& change) const {
  DocumentKey key = DecodeKey(context, change.document);
  // Note that version might be unset in which case we use
  // SnapshotVersion::None().
  SnapshotVersion version = change.has_read_time
                                ? DecodeVersion(context, change.read_time)
                                : SnapshotVersion::None();
  MutableDocument document = MutableDocument::NoDocument(key, version);

  std::vector<TargetId> removed_target_ids(
      change.removed_target_ids,
      change.removed_target_ids + change.removed_target_ids_count);

  return absl::make_unique<DocumentWatchChange>(
      std::vector<TargetId>{}, std::move(removed_target_ids), std::move(key),
      std::move(document));
}

std::unique_ptr<WatchChange> Serializer::DecodeDocumentRemove(
    ReadContext* context,
    const google_firestore_v1_DocumentRemove& change) const {
  DocumentKey key = DecodeKey(context, change.document);
  std::vector<TargetId> removed_target_ids(
      change.removed_target_ids,
      change.removed_target_ids + change.removed_target_ids_count);

  return absl::make_unique<DocumentWatchChange>(std::vector<TargetId>{},
                                                std::move(removed_target_ids),
                                                std::move(key), std::nullopt);
}

std::unique_ptr<WatchChange> Serializer::DecodeExistenceFilterWatchChange(
    ReadContext*, const google_firestore_v1_ExistenceFilter& filter) const {
  return absl::make_unique<ExistenceFilterWatchChange>(
      DecodeExistenceFilter(filter), filter.target_id);
}

ExistenceFilter Serializer::DecodeExistenceFilter(
    const google_firestore_v1_ExistenceFilter& filter) const {
  if (!filter.has_unchanged_names) {
    return {filter.count, std::nullopt};
  }

  int32_t hash_count = filter.unchanged_names.hash_count;
  int32_t padding = 0;
  ByteString bitmap;
  if (filter.unchanged_names.has_bits) {
    padding = filter.unchanged_names.bits.padding;
    // TODO(b/274668697) Steal the bytes using ByteString::Take() instead of
    //  copying them. To do this, the `filter` argument will need to be
    //  non-const, which will affect the caller(s), and their caller(s), etc.
    bitmap = ByteString(filter.unchanged_names.bits.bitmap);
  }
  return {filter.count,
          BloomFilterParameters{std::move(bitmap), padding, hash_count}};
}

bool Serializer::IsLocalResourceName(const ResourcePath& path) const {
  // A local document resource name is
  // `projects/{p}/databases/{d}/documents/...`, so it needs the `documents`
  // segment in addition to the project and database. Requiring it here keeps
  // callers that strip the five-segment prefix with `PopFirst(5)` from
  // asserting on a shorter name such as `projects/{p}/databases/{d}`.
  return IsValidResourceName(path) && path.size() >= 5 &&
         path[1] == database_id_.project_id() &&
         path[3] == database_id_.database_id() && path[4] == "documents";
}

bool Serializer::IsLocalDocumentKey(absl::string_view path) const {
  auto maybe_resource = ResourcePath::FromStringStatus(path);
  if (!maybe_resource.ok()) {
    return false;
  }
  const auto& resource = maybe_resource.ValueOrDie();
  return IsLocalResourceName(resource) && resource.size() > 5 &&
         (resource.size() - 5) % 2 == 0;
}

api::PipelineSnapshot Serializer::DecodePipelineResponse(
    util::ReadContext* context,
    const nanopb::Message<google_firestore_v1_ExecutePipelineResponse>& message)
    const {
  auto execution_time = DecodeVersion(context, message->execution_time);

  std::vector<api::PipelineResult> results;
  results.reserve(message->results_count);

  for (pb_size_t i = 0; i < message->results_count; ++i) {
    std::optional<DocumentKey> key;
    if (message->results[i].name != nullptr) {
      key = DecodeKey(context, message->results[i].name);
    }

    auto create_time = DecodeVersion(context, message->results[i].create_time);
    auto update_time = DecodeVersion(context, message->results[i].update_time);

    auto value = ObjectValue::FromFieldsEntry(message->results[i].fields,
                                              message->results[i].fields_count);
    results.push_back({std::move(key),
                       std::make_shared<ObjectValue>(std::move(value)),
                       NotNoneVersionOrNullOpt(create_time),
                       NotNoneVersionOrNullOpt(update_time),
                       NotNoneVersionOrNullOpt(execution_time)});
  }

  return api::PipelineSnapshot(std::move(results), execution_time);
}

std::optional<core::TargetOrPipeline> Serializer::DecodePipelineTarget(
    util::ReadContext* context,
    const google_firestore_v1_Target_PipelineQueryTarget& proto) const {
  if (!context->status().ok()) {
    return std::nullopt;
  }

  if (proto.which_pipeline_type !=
      google_firestore_v1_Target_PipelineQueryTarget_structured_pipeline_tag) {
    context->Fail(
        StringFormat("Unknown pipeline_type in PipelineQueryTarget: %d",
                     proto.which_pipeline_type));
    return std::nullopt;
  }

  const auto& pipeline_proto = proto.structured_pipeline.pipeline;
  std::vector<std::shared_ptr<api::EvaluableStage>> decoded_stages;
  decoded_stages.reserve(pipeline_proto.stages_count);

  for (pb_size_t i = 0; i < pipeline_proto.stages_count; ++i) {
    auto stage_ptr = DecodeStage(context, pipeline_proto.stages[i]);
    if (!context->status().ok()) {
      return std::nullopt;
    }
    decoded_stages.push_back(std::move(stage_ptr));
  }

  return core::TargetOrPipeline(api::RealtimePipeline(
      std::move(decoded_stages), std::make_unique<remote::Serializer>(*this)));
}

std::unique_ptr<api::EvaluableStage> Serializer::DecodeStage(
    util::ReadContext* context,
    const google_firestore_v1_Pipeline_Stage& proto_stage)
    const {  // Corrected proto type
  if (!context->status().ok()) return nullptr;

  std::string stage_name = DecodeString(proto_stage.name);

  // Access args from google_firestore_v1_Pipeline_Stage
  const pb_size_t args_count = proto_stage.args_count;
  const google_firestore_v1_Value* current_args = proto_stage.args;

  if (stage_name == "collection") {
    if (args_count >= 1 && current_args[0].which_value_type ==
                               google_firestore_v1_Value_reference_value_tag) {
      return std::make_unique<api::CollectionSource>(
          DecodeString(current_args[0].reference_value));
    }
    context->Fail("Invalid 'collection' stage: missing or invalid arguments");
    return nullptr;
  } else if (stage_name == "collection_group") {
    if (args_count >= 1 && current_args[0].which_value_type ==
                               google_firestore_v1_Value_string_value_tag) {
      return std::make_unique<api::CollectionGroupSource>(
          DecodeString(current_args[0].string_value));
    }
    context->Fail(
        "Invalid 'collection_group' stage: missing or invalid arguments");
    return nullptr;
  } else if (stage_name == "documents") {
    std::vector<std::string> document_paths;
    // args_count can be 0 for an empty DocumentsSource.
    // nanopb guarantees that if args_count > 0, args will not be null.
    document_paths.reserve(args_count);
    for (pb_size_t i = 0; i < args_count; ++i) {
      if (current_args[i].which_value_type ==
          google_firestore_v1_Value_reference_value_tag) {
        document_paths.push_back(DecodeString(current_args[i].reference_value));
      } else {
        context->Fail(StringFormat(
            "Invalid argument type for 'documents' stage at index %zu: "
            "expected string_value, got %d",
            i, current_args[i].which_value_type));
        return nullptr;
      }
    }
    return std::make_unique<api::DocumentsSource>(std::move(document_paths));
  } else if (stage_name == "where") {
    if (args_count >= 1) {
      auto expr = DecodeExpression(context, current_args[0]);
      if (!context->status().ok()) return nullptr;
      return std::make_unique<api::Where>(std::move(expr));
    }
    context->Fail("Invalid 'where' stage: missing or invalid arguments");
    return nullptr;
  } else if (stage_name == "limit") {
    if (args_count >= 1) {
      const auto& limit_arg = current_args[0];
      if (limit_arg.which_value_type ==
          google_firestore_v1_Value_integer_value_tag) {
        return std::make_unique<api::LimitStage>(limit_arg.integer_value);
      }
    }
    context->Fail("Invalid 'limit' stage: missing or invalid arguments");
    return nullptr;
  } else if (stage_name == "sort") {
    if (args_count > 0) {
      std::vector<api::Ordering> orderings;
      orderings.reserve(args_count);
      for (pb_size_t i = 0; i < args_count; ++i) {
        auto ordering = DecodeOrdering(context, current_args[i]);
        if (!context->status().ok()) return nullptr;
        orderings.push_back(ordering);
      }
      return std::make_unique<api::SortStage>(
          std::move(orderings));  // Corrected class name
    }
    context->Fail("Invalid 'sort' stage: missing arguments");
    return nullptr;
  }

  context->Fail(StringFormat("Unsupported stage type: %s", stage_name));
  return nullptr;
}

std::unique_ptr<api::Expr> Serializer::DecodeExpression(
    util::ReadContext* context,
    const google_firestore_v1_Value& proto_value) const {
  if (!context->status().ok()) return nullptr;

  switch (proto_value.which_value_type) {
    case google_firestore_v1_Value_field_reference_value_tag: {
      // This could be a document name, OR if used for field paths in
      // expressions:
      StatusOr<FieldPath> path = FieldPath::FromDotSeparatedString(
          DecodeString(proto_value.reference_value));
      if (path.ok()) {
        return std::make_unique<api::Field>(path.ConsumeValueOrDie());
      }
      context->Fail("Unable to parse field from proto");
      return nullptr;
    }

    case google_firestore_v1_Value_function_value_tag:
      return std::make_unique<api::FunctionExpr>(DecodeFunctionExpression(
          context,
          proto_value
              .function_value));  // Pass proto_value.function_value directly

    default:
      // All other types are constants
      // DeepClone to avoid double-free
      return std::make_unique<api::Constant>(
          SharedMessage<google_firestore_v1_Value>(DeepClone(proto_value)));
  }
}

api::FunctionExpr Serializer::DecodeFunctionExpression(
    util::ReadContext* context,
    const google_firestore_v1_Function& proto_function) const {
  if (!context->status().ok()) return api::FunctionExpr("", {});

  std::string func_name = DecodeString(proto_function.name);
  std::vector<std::shared_ptr<api::Expr>> decoded_args;
  decoded_args.reserve(proto_function.args_count);

  for (pb_size_t i = 0; i < proto_function.args_count; ++i) {
    auto arg_expr = DecodeExpression(context, proto_function.args[i]);
    if (!context->status().ok()) return api::FunctionExpr("", {});
    decoded_args.push_back(std::move(arg_expr));
  }
  return api::FunctionExpr(std::move(func_name), std::move(decoded_args));
}

api::Ordering Serializer::DecodeOrdering(
    util::ReadContext* context,
    const google_firestore_v1_Value& proto_value) const {
  if (!context->status().ok()) {
    return api::Ordering(nullptr, api::Ordering::Direction::ASCENDING);
  }

  if (proto_value.which_value_type != google_firestore_v1_Value_map_value_tag) {
    context->Fail("Invalid proto_value type for Ordering, expected map_value.");
    return api::Ordering(nullptr, api::Ordering::Direction::ASCENDING);
  }

  std::shared_ptr<api::Expr> decoded_expr = nullptr;
  std::optional<api::Ordering::Direction> decoded_direction;

  const auto& map_value = proto_value.map_value;
  for (pb_size_t i = 0; i < map_value.fields_count; ++i) {
    const auto& field = map_value.fields[i];
    std::string key = DecodeString(field.key);

    if (key == "expression") {
      if (decoded_expr) {
        context->Fail("Duplicate 'expression' field in Ordering proto.");
        return api::Ordering(nullptr, api::Ordering::Direction::ASCENDING);
      }
      decoded_expr = DecodeExpression(context, field.value);
      if (!context->status().ok()) {
        // Error already set by DecodeExpression
        return api::Ordering(nullptr, api::Ordering::Direction::ASCENDING);
      }
    } else if (key == "direction") {
      if (decoded_direction) {
        context->Fail("Duplicate 'direction' field in Ordering proto.");
        return api::Ordering(nullptr, api::Ordering::Direction::ASCENDING);
      }
      if (field.value.which_value_type !=
          google_firestore_v1_Value_string_value_tag) {
        context->Fail(
            "Invalid type for 'direction' field in Ordering proto, expected "
            "string_value.");
        return api::Ordering(nullptr, api::Ordering::Direction::ASCENDING);
      }
      std::string direction_str = DecodeString(field.value.string_value);
      if (direction_str == "ascending") {
        decoded_direction = api::Ordering::Direction::ASCENDING;
      } else if (direction_str == "descending") {
        decoded_direction = api::Ordering::Direction::DESCENDING;
      } else {
        context->Fail(StringFormat(
            "Invalid string value '%s' for 'direction' field in Ordering "
            "proto.",
            direction_str));
        return api::Ordering(nullptr, api::Ordering::Direction::ASCENDING);
      }
    } else {
      // Unknown fields are ignored by protobuf spec, but we can be stricter
      // if needed. For now, ignore.
    }
  }

  if (!decoded_expr) {
    context->Fail("Missing 'expression' field in Ordering proto.");
    return api::Ordering(nullptr, api::Ordering::Direction::ASCENDING);
  }

  if (!decoded_direction) {
    context->Fail("Missing 'direction' field in Ordering proto.");
    return api::Ordering(nullptr, api::Ordering::Direction::ASCENDING);
  }

  return api::Ordering(std::move(decoded_expr), decoded_direction.value());
}

}  // namespace remote
}  // namespace firestore
}  // namespace firebase
