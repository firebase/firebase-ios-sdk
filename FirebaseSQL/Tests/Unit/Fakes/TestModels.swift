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

import FirebaseSQL
import Foundation

/// A row of the `todos` table of the tests.
struct Todo: Codable, Sendable, Equatable {
  let id: Int
  let title: String
  let done: Bool
}

/// A new row of the `todos` table, whose `id` the database sets.
struct NewTodo: Encodable, Sendable {
  let title: String
  let done: Bool
  var note: String? = nil
}

/// A row with a date.
struct Event: Codable, Sendable, Equatable {
  let name: String
  let startsAt: Date
}

/// A row with the bytes of a `bytea` column.
struct StoredFile: Codable, Sendable, Equatable {
  let bytes: Data
}

/// A row whose property name becomes its column name with a snake case coding strategy.
struct Chore: Codable, Sendable, Equatable {
  let isDone: Bool
}

/// An enumeration that is a filter value through its String raw value.
enum TodoStatus: String, FilterValue {
  case active
  case archived = "archived items"
}

/// An enumeration that is a filter value through its Int raw value.
enum PriorityLevel: Int, FilterValue {
  case low = 1
  case high = 3
}

/// An enumeration conforming via the `PostgrestFilterValue` compatibility alias.
enum LegacyTag: String, PostgrestFilterValue {
  case urgent
}

/// A row with an exact decimal amount.
struct PricedItem: Codable, Sendable, Equatable {
  let id: Int
  let amount: Decimal
}

/// The arguments of a function.
struct Numbers: Encodable, Sendable {
  let a: Int
  let b: Int
}
