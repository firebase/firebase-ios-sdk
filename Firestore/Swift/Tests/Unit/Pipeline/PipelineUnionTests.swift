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

import FirebaseCore
@testable import FirebaseFirestore
import Foundation
import Testing

@MainActor
private let pipelineUnionTestApp: FirebaseApp = {
  let name = "PipelineUnionTestsApp"
  if let existing = FirebaseApp.app(name: name) {
    return existing
  }
  let options = FirebaseOptions(googleAppID: "1:1234567890:ios:abcdef", gcmSenderID: "1234567890")
  options.projectID = "Firestore-Testing-Project"
  FirebaseApp.configure(name: name, options: options)
  return FirebaseApp.app(name: name)!
}()

@Suite("Pipeline Union Stage Tests")
struct PipelineUnionTests {
  @MainActor
  private func makeFirestore() -> Firestore {
    Firestore.firestore(app: pipelineUnionTestApp)
  }

  @Test("Union with Subcollection does not crash during pipeline construction")
  @MainActor
  func unionWithSubcollectionDoesNotCrash() {
    let db = makeFirestore()

    let pipeline = db.pipeline()
      .collection("books")
      .union(with: Subcollection("reviews"))

    #expect(pipeline.stages.count == 2)
    #expect(pipeline.stages[1].name == "union")
    #expect(pipeline.errorMessage == nil)

    _ = __PipelineBridge(stages: pipeline.stages.map { $0.bridge }, db: db)
  }

  @Test("Union of two Subcollection pipelines does not crash and rejects direct execute")
  @MainActor
  func subcollectionUnionWithSubcollection() async {
    let db = makeFirestore()
    let combined = Subcollection("reviews").union(with: Subcollection("comments"))

    #expect(combined.stages.count == 2)
    #expect(combined.stages[1].name == "union")
    #expect(combined.errorMessage == nil)

    let outer = db.pipeline()
      .collection("books")
      .addFields([combined.toArrayExpression().as("items")])
    #expect(outer.errorMessage == nil)
    _ = __PipelineBridge(stages: outer.stages.map { $0.bridge }, db: db)

    do {
      _ = try await combined.execute()
      Issue.record("Expected direct execution of database-less pipeline to throw")
    } catch {
      let nsError = error as NSError
      #expect(nsError.domain == "com.google.firebase.firestore")
      #expect(nsError.code == FirestoreErrorCode.invalidArgument.rawValue)
      #expect(
        error.localizedDescription.contains("This pipeline was created without a database")
      )
    }
  }

  @Test("Union with Subcollection propagates stage construction errors on execute")
  @MainActor
  func unionWithSubcollectionPropagatesError() async {
    let db = makeFirestore()
    let badSub = Subcollection("reviews")
      .select([Field("a").as("dup"), Field("b").as("dup")])
    let pipeline = db.pipeline()
      .collection("books")
      .union(with: badSub)

    do {
      _ = try await pipeline.execute()
      Issue.record("Expected duplicate alias error to throw")
    } catch {
      let nsError = error as NSError
      #expect(nsError.domain == "com.google.firebase.firestore")
      #expect(nsError.code == FirestoreErrorCode.invalidArgument.rawValue)
      #expect(
        error.localizedDescription.contains("Duplicate alias 'dup' found in selectables.")
      )
    }
  }
}
