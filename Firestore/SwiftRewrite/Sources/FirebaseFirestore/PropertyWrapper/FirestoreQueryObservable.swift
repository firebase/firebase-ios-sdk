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
  import Foundation
  import SwiftUI

  /// Thread-safe holder for the active `ListenerRegistration` so `nonisolated deinit` can safely
  /// detach the listener under Swift 6 `@MainActor` isolation.
  // SAFETY: All reads and mutations of `registration` are serialized by `lock`.
  private final class LockedListenerBox: @unchecked Sendable {
    private let lock = NSLock()
    private var registration: (any ListenerRegistration)?

    func replace(with newRegistration: (any ListenerRegistration)?) {
      let previous: (any ListenerRegistration)? = {
        lock.lock()
        defer { lock.unlock() }
        let old = registration
        registration = newRegistration
        return old
      }()
      previous?.remove()
    }
  }

  @available(macOS 11.0, *)
  @MainActor
  class FirestoreQueryObservable<T>: ObservableObject {
    @Published var items: T

    private let firestore = Firestore.firestore()
    private let listenerBox = LockedListenerBox()
    private var listenerGeneration: UInt64 = 0
    private var snapshotHandler: ((QuerySnapshot?, Error?) -> Void)?

    var shouldUpdateListener = true
    var configuration: FirestoreQuery<T>.Configuration {
      didSet {
        // Prevent never-ending update cycles when projecting decoding or query errors.
        guard shouldUpdateListener else { return }

        removeListener()
        setupListener()
      }
    }

    init<U: Decodable>(configuration: FirestoreQuery<T>.Configuration) where T == [U] {
      items = []
      self.configuration = configuration
      snapshotHandler = makeSnapshotHandler(
        elementType: U.self,
        makeSuccess: { $0 },
        makeFailure: { _ in [] }
      )
      setupListener()
    }

    init<U: Decodable>(configuration: FirestoreQuery<T>.Configuration)
      where T == Result<[U], Error> {
      items = .success([])
      self.configuration = configuration
      snapshotHandler = makeSnapshotHandler(
        elementType: U.self,
        makeSuccess: { .success($0) },
        makeFailure: { .failure($0) }
      )
      setupListener()
    }

    deinit {
      listenerBox.replace(with: nil)
    }

    private func makeSnapshotHandler<U: Decodable>(elementType: U.Type,
                                                   makeSuccess: @escaping ([U]) -> T,
                                                   makeFailure: @escaping (Error) -> T)
      -> (QuerySnapshot?,
          Error?)
      -> Void {
      return { [weak self] querySnapshot, error in
        guard let self else { return }
        if let error {
          self.animated {
            self.projectError(error)
            self.items = makeFailure(error)
          }
          return
        }

        guard let documents = querySnapshot?.documents else {
          self.animated {
            self.projectError(nil)
            self.items = makeSuccess([])
          }
          return
        }

        var lastDecodingError: Error?
        let decodedDocuments: [U] = documents.compactMap { queryDocumentSnapshot in
          do {
            return try queryDocumentSnapshot.data(as: elementType)
          } catch {
            lastDecodingError = error
            return nil
          }
        }

        self.animated {
          self.projectError(lastDecodingError)
          if let lastDecodingError, self.configuration.decodingFailureStrategy == .raise {
            self.items = makeFailure(lastDecodingError)
          } else {
            self.items = makeSuccess(decodedDocuments)
          }
        }
      }
    }

    private func setupListener() {
      listenerGeneration &+= 1
      let generation = listenerGeneration
      var query: Query = firestore.collection(configuration.path)

      for predicate in configuration.predicates {
        switch predicate {
        case let .isEqualTo(field, value):
          query = query.whereField(field, isEqualTo: value)
        case let .isIn(field, values):
          query = query.whereField(field, in: values)
        case let .isNotIn(field, values):
          query = query.whereField(field, notIn: values)
        case let .arrayContains(field, value):
          query = query.whereField(field, arrayContains: value)
        case let .arrayContainsAny(field, values):
          query = query.whereField(field, arrayContainsAny: values)
        case let .isLessThan(field, value):
          query = query.whereField(field, isLessThan: value)
        case let .isGreaterThan(field, value):
          query = query.whereField(field, isGreaterThan: value)
        case let .isLessThanOrEqualTo(field, value):
          query = query.whereField(field, isLessThanOrEqualTo: value)
        case let .isGreaterThanOrEqualTo(field, value):
          query = query.whereField(field, isGreaterThanOrEqualTo: value)
        case let .orderBy(field, value):
          query = query.order(by: field, descending: value)
        case let .limitTo(field):
          query = query.limit(to: field)
        case let .limitToLast(field):
          query = query.limit(toLast: field)
        }
      }

      let registration = query.addSnapshotListener { [weak self] querySnapshot, error in
        let deliver: @MainActor @Sendable () -> Void = {
          guard let self, self.listenerGeneration == generation else { return }
          self.snapshotHandler?(querySnapshot, error)
        }
        if Thread.isMainThread {
          MainActor.assumeIsolated(deliver)
        } else {
          DispatchQueue.main.async {
            MainActor.assumeIsolated(deliver)
          }
        }
      }
      listenerBox.replace(with: registration)
    }

    private func projectError(_ error: Error?) {
      shouldUpdateListener = false
      configuration.error = error
      shouldUpdateListener = true
    }

    private func removeListener() {
      listenerGeneration &+= 1
      listenerBox.replace(with: nil)
    }

    private func animated(_ body: () -> Void) {
      if let animation = configuration.animation {
        withAnimation(animation) {
          body()
        }
      } else {
        body()
      }
    }
  }
#endif
