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

import Foundation

final class MemoryBundleCache: BundleCache {
  private var bundles: [RawUTF8Key: BundleMetadata] = [:]
  private var namedQueries: [RawUTF8Key: NamedQuery] = [:]

  func bundleMetadata(forBundleID bundleID: String) throws -> BundleMetadata? {
    bundles[RawUTF8Key(bundleID)]
  }

  func saveBundleMetadata(_ metadata: BundleMetadata) throws {
    bundles[RawUTF8Key(metadata.bundleID)] = metadata
  }

  func namedQuery(forName name: String) throws -> NamedQuery? {
    namedQueries[RawUTF8Key(name)]
  }

  func saveNamedQuery(_ query: NamedQuery) throws {
    namedQueries[RawUTF8Key(query.name)] = query
  }

  func clear() {
    bundles.removeAll(keepingCapacity: false)
    namedQueries.removeAll(keepingCapacity: false)
  }
}
