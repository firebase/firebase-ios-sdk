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

internal import FirestoreCore
import Foundation

public extension Firestore {
  /// Creates a new `PipelineSource` to build and execute a data pipeline.
  ///
  /// A pipeline is composed of a sequence of stages. Each stage processes the output from the
  /// previous one, and the final stage's output is the result of the pipeline's execution.
  ///
  /// - Returns: A `PipelineSource` to begin defining the pipeline's stages.
  @nonobjc func pipeline() -> PipelineSource {
    PipelineSource(db: self) { stages, db in
      Pipeline(stages: stages, db: db)
    }
  }
}

extension Firestore {
  func executePipeline(_ structuredPipeline: StructuredPipeline,
                       options: ExecutePipelineOptions) async throws -> PipelineExecutionResult {
    await drainPendingOperations()
    do {
      let engine = try ensureEngine()
      await awaitStartupIfNeeded()
      return try await engine.executePipeline(structuredPipeline, options: options)
    } catch {
      throw FirestoreErrorMapper.map(error)
    }
  }
}
