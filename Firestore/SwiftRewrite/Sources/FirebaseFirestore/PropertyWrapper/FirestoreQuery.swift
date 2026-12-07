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

#if canImport(SwiftUI) && canImport(FirebaseCore)
  import SwiftUI

  /// The strategy to use when an error occurs during mapping Firestore documents
  /// to the target type of `FirestoreQuery`.
  public enum DecodingFailureStrategy: Sendable {
    /// Ignore any errors that occur when mapping Firestore documents.
    case ignore

    /// Raise an error when mapping a Firestore document fails.
    case raise
  }

  /// A SwiftUI property wrapper that listens to a Firestore collection and decodes matching
  /// documents into an array or `Result`.
  @available(macOS 11.0, *)
  @propertyWrapper
  public struct FirestoreQuery<T>: DynamicProperty {
    @StateObject private var firestoreQueryObservable: FirestoreQueryObservable<T>

    /// The query's configurable properties.
    public struct Configuration {
      /// The query's collection path.
      public var path: String

      /// The query's predicates.
      public var predicates: [QueryPredicate]

      /// The strategy to use in case there was a problem during the decoding phase.
      public var decodingFailureStrategy: DecodingFailureStrategy = .raise

      /// If any errors occurred, they will be exposed here as well.
      public var error: Error?

      /// The type of animation to apply when updating the view. If this is omitted then no
      /// animations are fired.
      public var animation: Animation?
    }

    /// The results of the query.
    @MainActor @preconcurrency public var wrappedValue: T {
      firestoreQueryObservable.items
    }

    /// A binding to the request's mutable configuration properties.
    @MainActor @preconcurrency public var projectedValue: Configuration {
      get {
        firestoreQueryObservable.configuration
      }
      nonmutating set {
        firestoreQueryObservable.objectWillChange.send()
        firestoreQueryObservable.configuration = newValue
      }
    }

    /// Creates a `FirestoreQuery` listening to `collectionPath` and exposing decoded documents as
    /// `[U]`.
    @MainActor @preconcurrency
    public init<U: Decodable>(collectionPath: String,
                              predicates: [QueryPredicate] = [],
                              decodingFailureStrategy: DecodingFailureStrategy = .raise,
                              animation: Animation? = nil) where T == [U] {
      let configuration = Configuration(
        path: collectionPath,
        predicates: predicates,
        decodingFailureStrategy: decodingFailureStrategy,
        animation: animation
      )
      _firestoreQueryObservable =
        StateObject(wrappedValue: FirestoreQueryObservable<T>(configuration: configuration))
    }

    /// Creates a `FirestoreQuery` listening to `collectionPath` and exposing decoded documents as
    /// `Result<[U], Error>`.
    @MainActor @preconcurrency
    public init<U: Decodable>(collectionPath: String,
                              predicates: [QueryPredicate] = [],
                              decodingFailureStrategy: DecodingFailureStrategy = .raise,
                              animation: Animation? = nil) where T == Result<[U], Error> {
      let configuration = Configuration(
        path: collectionPath,
        predicates: predicates,
        decodingFailureStrategy: decodingFailureStrategy,
        animation: animation
      )
      _firestoreQueryObservable =
        StateObject(wrappedValue: FirestoreQueryObservable<T>(configuration: configuration))
    }
  }
#endif
