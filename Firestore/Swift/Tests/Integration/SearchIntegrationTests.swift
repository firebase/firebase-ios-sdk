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

import FirebaseFirestore
import Foundation
import XCTest

final class SearchIntegrationTests: FSTIntegrationTestCase {
  let COLLECTION_NAME = "TextSearchIntegrationTests"

  let restaurantData: [String: [String: Any]] = [
    "sunnySideUp": [
      "name": "The Sunny Side Up",
      "description": "A cozy neighborhood diner serving classic breakfast favorites all day long, from fluffy pancakes to savory omelets.",
      "location": GeoPoint(latitude: 39.7541, longitude: -105.0002),
      "menu": "<h3>Breakfast Classics</h3><ul><li>Denver Omelet - $12</li><li>Buttermilk Pancakes - $10</li><li>Steak and Eggs - $16</li></ul><h3>Sides</h3><ul><li>Hash Browns - $4</li><li>Thick-cut Bacon - $5</li><li>Drip Coffee - $2</li></ul>",
      "average_price_per_person": 15,
    ],
    "goldenWaffle": [
      "name": "The Golden Waffle",
      "description": "Specializing exclusively in Belgian-style waffles. Open daily from 6:00 AM to 11:00 AM.",
      "location": GeoPoint(latitude: 39.7183, longitude: -104.9621),
      "menu": "<h3>Signature Waffles</h3><ul><li>Strawberry Delight - $11</li><li>Chicken and Waffles - $14</li><li>Chocolate Chip Crunch - $10</li></ul><h3>Drinks</h3><ul><li>Fresh OJ - $4</li><li>Artisan Coffee - $3</li></ul>",
      "average_price_per_person": 13,
    ],
    "lotusBlossomThai": [
      "name": "Lotus Blossom Thai",
      "description": "Authentic Thai cuisine featuring hand-crushed spices and traditional family recipes from the Chiang Mai region.",
      "location": GeoPoint(latitude: 39.7315, longitude: -104.9847),
      "menu": "<h3>Appetizers</h3><ul><li>Spring Rolls - $7</li><li>Chicken Satay - $9</li></ul><h3>Main Course</h3><ul><li>Pad Thai - $15</li><li>Green Curry - $16</li><li>Drunken Noodles - $15</li></ul>",
      "average_price_per_person": 22,
    ],
    "mileHighCatch": [
      "name": "Mile High Catch",
      "description": "Freshly sourced seafood offering a wide variety of Pacific fish and Atlantic shellfish in an upscale atmosphere.",
      "location": GeoPoint(latitude: 39.7401, longitude: -104.9903),
      "menu": "<h3>From the Raw Bar</h3><ul><li>Oysters (Half Dozen) - $18</li><li>Lobster Cocktail - $22</li></ul><h3>Entrees</h3><ul><li>Pan-Seared Salmon - $28</li><li>King Crab Legs - $45</li><li>Fish and Chips - $19</li></ul>",
      "average_price_per_person": 45,
    ],
    "peakBurgers": [
      "name": "Peak Burgers",
      "description": "Casual burger joint focused on locally sourced Colorado beef and hand-cut fries.",
      "location": GeoPoint(latitude: 39.7622, longitude: -105.0125),
      "menu": "<h3>Burgers</h3><ul><li>The Peak Double - $12</li><li>Bison Burger - $15</li><li>Veggie Stack - $11</li></ul><h3>Sides</h3><ul><li>Truffle Fries - $6</li><li>Onion Rings - $5</li></ul>",
      "average_price_per_person": 18,
    ],
    "solTacos": [
      "name": "El Sol Tacos",
      "description": "A vibrant street-side taco stand serving up quick, delicious, and traditional Mexican street food.",
      "location": GeoPoint(latitude: 39.6952, longitude: -105.0274),
      "menu": "<h3>Tacos ($3.50 each)</h3><ul><li>Al Pastor</li><li>Carne Asada</li><li>Pollo Asado</li><li>Nopales (Cactus)</li></ul><h3>Beverages</h3><ul><li>Horchata - $4</li><li>Mexican Coke - $3</li></ul>",
      "average_price_per_person": 12,
    ],
    "eastsideTacos": [
      "name": "Eastside Cantina",
      "description": "Authentic street tacos and hand-shaken margaritas on the vibrant east side of the city.",
      "location": GeoPoint(latitude: 39.735, longitude: -104.885),
      "menu": "<h3>Tacos</h3><ul><li>Carnitas Tacos - $4</li><li>Barbacoa Tacos - $4.50</li><li>Shrimp Tacos - $5</li></ul><h3>Drinks</h3><ul><li>House Margarita - $9</li><li>Jarritos - $3</li></ul>",
      "average_price_per_person": 18,
    ],
    "eastsideChicken": [
      "name": "Eastside Chicken",
      "description": "Fried chicken to go - next to Eastside Cantina.",
      "location": GeoPoint(latitude: 39.735, longitude: -104.885),
      "menu": "<h3>Fried Chicken</h3><ul><li>Drumstick - $4</li><li>Wings - $1</li><li>Sandwich - $9</li></ul><h3>Drinks</h3><ul><li>House Margarita - $9</li><li>Jarritos - $3</li></ul>",
      "average_price_per_person": 12,
    ],
  ]

  override func setUp() async throws {
    try await super.setUp()

    throw XCTSkip("TODO: Search is stubbed pending Firestore Emulator support.")

    // Skip tests if the backend edition is not supported or if not nightly
    if FSTIntegrationTestCase.targetBackend() != .nightly || FSTIntegrationTestCase
      .backendEdition() == .standard {
      throw XCTSkip("Skipping search tests because backend is not compatible.")
    }

    setUpTestDocs()
  }

  func setUpTestDocs() {
    writeAllDocuments(restaurantData, toCollection: collectionRef())
  }

  override func collectionRef() -> CollectionReference {
    return db.collection("SearchIntegrationTests")
  }

  /*
   func testAllSearchFeatures() async throws {
     throw XCTSkip("Skipping search tests because backend is not compatible.")
     let firestore = db
     let queryLocation = GeoPoint(latitude: 0, longitude: 0)
     let pipeline = firestore.pipeline().collection(COLLECTION_NAME)
       .search(
         query: Field("description").matches("breakfast") &&
           Field("location").geoDistance(queryLocation).lessThan(1000) &&
           Field("avgPrice").between(10, 20),
         languageCode: "us-EN",
         retrievalDepth: 1000,
         sort: [
           Field("location").geoDistance(queryLocation).ascending(),
         ],
         offset: 0,
         limit: 50,
         select: [
           Field("title"),
           Field("menu"),
           Field("description"),
           Field("location").geoDistance(queryLocation).as("distance"),
         ],
         addFields: [
           Score().as("searchScore"),
         ],
         queryEnhancement: .disabled
       )

     let snapshot = try await (pipeline.execute())
     XCTAssertEqual(snapshot.results.count, 1)
     XCTAssertEqual(snapshot.results[0].id, "goldenWaffle")
   }
   */

  func testSearchFullDocument() async throws {
    let firestore = db
    let pipeline = firestore.pipeline().collection(COLLECTION_NAME)
      .search(query: DocumentMatches("waffles"))

    let snapshot = try await (pipeline.execute())
    XCTAssertEqual(snapshot.results.count, 1)
    XCTAssertEqual(snapshot.results[0].id, "goldenWaffle")
  }

  /*
   func testSearchSpecificField() async throws {
     throw XCTSkip("Skipping search tests because backend is not compatible.")
     let firestore = db
     let pipeline = firestore.pipeline().collection(COLLECTION_NAME)
       .search(query: Field("menu").matches("waffles"))

     let snapshot = try await (pipeline.execute())
     XCTAssertEqual(snapshot.results.count, 1)
     XCTAssertEqual(snapshot.results[0].id, "goldenWaffle")
   }
   */

  func testGeoNearQuery() async throws {
    let firestore = db
    let pipeline = firestore.pipeline().collection(COLLECTION_NAME)
      .search(query: Field("location")
        .geoDistance(GeoPoint(latitude: 39.6985, longitude: -105.024))
        .lessThanOrEqual(1000))

    let snapshot = try await (pipeline.execute())
    XCTAssertEqual(snapshot.results.count, 1)
    XCTAssertEqual(snapshot.results[0].id, "solTacos")
  }

  /*
   func testConjunctionOfTextSearchPredicates() async throws {
     let firestore = db
     let pipeline = firestore.pipeline().collection(COLLECTION_NAME)
       .search(query: Field("menu").matches("waffles") && Field("description").matches("diner"))

     let snapshot = try await (pipeline.execute())
     let docIDs = snapshot.results.map { $0.id ?? "" }.sorted()
     XCTAssertEqual(docIDs, ["goldenWaffle", "sunnySideUp"])
   }
   */

  /*
   func testConjunctionOfTextSearchAndGeoNear() async throws {
     let firestore = db
     let pipeline = firestore.pipeline().collection(COLLECTION_NAME)
       .search(query: Field("menu").matches("tacos") &&
         Field("location")
         .geoDistance(GeoPoint(latitude: 39.6985, longitude: -105.024))
         .lessThan(10000))

     let snapshot = try await (pipeline.execute())
     XCTAssertEqual(snapshot.results.count, 1)
     XCTAssertEqual(snapshot.results[0].id, "solTacos")
   }
   */

  func testNegateMatch() async throws {
    let firestore = db
    let pipeline = firestore.pipeline().collection(COLLECTION_NAME)
      .search(query: DocumentMatches("coffee -waffles"))
    let snapshot = try await (pipeline.execute())
    let docIDs = snapshot.results.map { $0.id ?? "" }.sorted()
    XCTAssertEqual(
      docIDs,
      [
        "sunnySideUp",
      ]
    )
  }

  func testRQuerySearchTheDocumentWithConjunctionAndDisjunction() async throws {
    throw XCTSkip("Skipping search tests because backend is not compatible.")
    let firestore = db
    let pipeline = firestore.pipeline().collection(COLLECTION_NAME)
      .search(query: DocumentMatches("(waffles OR pancakes) AND coffee"))

    let snapshot = try await (pipeline.execute())
    let docIDs = snapshot.results.map { $0.id ?? "" }.sorted()
    XCTAssertEqual(docIDs, ["goldenWaffle", "sunnySideUp"])
  }

  func testRQueryAsQueryParam() async throws {
    let firestore = db
    let pipeline = firestore.pipeline().collection(COLLECTION_NAME)
      .search(query: "chicken wings")

    let snapshot = try await (pipeline.execute())
    let docIDs = snapshot.results.map { $0.id ?? "" }.sorted()
    XCTAssertEqual(docIDs, ["eastsideChicken"])
  }

  func testRQuerySupportsFieldPaths() async throws {
    throw XCTSkip("Skipping search tests because backend is not compatible.")
    let firestore = db
    let pipeline = firestore.pipeline().collection(COLLECTION_NAME)
      .search(query: "menu:(waffles OR pancakes) AND description:\"breakfast all day\"")

    let snapshot = try await (pipeline.execute())
    XCTAssertEqual(snapshot.results.count, 1)
    XCTAssertEqual(snapshot.results[0].id, "sunnySideUp")
  }

  func testConjunctionOfRQueryAndExpression() async throws {
    throw XCTSkip("Skipping search tests because backend is not compatible.")
    let firestore = db
    let pipeline = firestore.pipeline().collection(COLLECTION_NAME)
      .search(query: DocumentMatches("tacos") && Field("average_price_per_person").between(8, 15))

    let snapshot = try await (pipeline.execute())
    XCTAssertEqual(snapshot.results.count, 1)
    XCTAssertEqual(snapshot.results[0].id, "solTacos")
  }

  func testAddScore() async throws {
    let firestore = db
    let pipeline = firestore.pipeline().collection(COLLECTION_NAME)
      .search(
        query: DocumentMatches("waffles"),
        addFields: [
          Score().as("searchScore"),
        ]
      )
      .select([Field("name"), Field("searchScore")])

    let snapshot = try await (pipeline.execute())
    XCTAssertEqual(snapshot.results.count, 1)
    let doc = snapshot.results[0]
    XCTAssertEqual(doc.get("name") as? String, "The Golden Waffle")
    XCTAssertGreaterThan(doc.get("searchScore") as? Double ?? 0, 0)
  }

  func testAddGeoDistance() async throws {
    throw XCTSkip("Skipping search tests because backend is not compatible.")
    let firestore = db
    let pipeline = firestore.pipeline().collection(COLLECTION_NAME)
      .search(
        query: DocumentMatches("waffles"),
        addFields: [
          Field("location").geoDistance(GeoPoint(latitude: 39.7183, longitude: -104.9621))
            .as("distance"),
        ]
      )
      .select([Field("name"), Field("distance")])

    let snapshot = try await (pipeline.execute())
    XCTAssertEqual(snapshot.results.count, 1)
    let doc = snapshot.results[0]
    XCTAssertEqual(doc.get("name") as? String, "The Golden Waffle")
    XCTAssertGreaterThan(doc.get("distance") as? Double ?? 0, 0)
  }

  /*
   func testAddTopicalityScoreAndSnippet() async throws {
     let firestore = db
     let pipeline = firestore.pipeline().collection(COLLECTION_NAME)
       .search(
         query: Field("menu").matches("waffles"),
         addFields: [
           Score().as("searchScore"),
           Field("menu").snippet("waffles").as("snippet"),
         ]
       )
       .select([Field("name"), Field("searchScore"), Field("snippet")])

     let snapshot = try await (pipeline.execute())
     XCTAssertEqual(snapshot.results.count, 1)
     let doc = snapshot.results[0]
     XCTAssertEqual(doc.get("name") as? String, "The Golden Waffle")
     XCTAssertGreaterThan(doc.get("searchScore") as? Double ?? 0, 0)
     XCTAssertGreaterThan((doc.get("snippet") as? String)?.count ?? 0, 0)
   }
   */

  /*
   func testSelectTopicalityScoreAndSnippet() async throws {
     let firestore = db
     let pipeline = firestore.pipeline().collection(COLLECTION_NAME)
       .search(
         query: Field("menu").matches("waffles"),
         select: [
           Field("name"),
           Field("location"),
           Score().as("searchScore"),
           Field("menu").snippet("waffles").as("snippet"),
         ]
       )

     let snapshot = try await (pipeline.execute())
     XCTAssertEqual(snapshot.results.count, 1)
     let doc = snapshot.results[0]
     XCTAssertEqual(doc.get("name") as? String, "The Golden Waffle")
     XCTAssertEqual(
       doc.get("location") as? GeoPoint,
       GeoPoint(latitude: 39.7183, longitude: -104.9621)
     )
     XCTAssertGreaterThan(doc.get("searchScore") as? Double ?? 0, 0)
     XCTAssertGreaterThan((doc.get("snippet") as? String)?.count ?? 0, 0)
     XCTAssertEqual(doc.data.keys.sorted(), ["location", "name", "searchScore", "snippet"])
   }
   */

  func testSortByScore() async throws {
    let firestore = db
    let pipeline = firestore.pipeline().collection(COLLECTION_NAME)
      .search(
        query: DocumentMatches("tacos"),
        sort: [Score().descending()]
      )

    let snapshot = try await (pipeline.execute())
    let docIDs = snapshot.results.map { $0.id }
    XCTAssertEqual(docIDs, ["eastsideTacos", "solTacos"])
  }

  func testSortByDistance() async throws {
    let firestore = db
    let pipeline = firestore.pipeline().collection(COLLECTION_NAME)
      .search(
        query: Field("location")
          .geoDistance(GeoPoint(latitude: 39.6985, longitude: -105.024))
          .lessThanOrEqual(5600),
        sort: [
          Field("location")
            .geoDistance(GeoPoint(latitude: 39.6985, longitude: -105.024))
            .ascending(),
        ]
      )

    let snapshot = try await (pipeline.execute())
    let docIDs = snapshot.results.map { $0.id }
    XCTAssertEqual(docIDs, ["solTacos", "lotusBlossomThai", "mileHighCatch"])
  }

  /*
   func testSortByMultipleOrderings() async throws {
     let firestore = db
     let pipeline = firestore.pipeline().collection(COLLECTION_NAME)
       .search(
         query: Field("menu").matches("tacos OR chicken"),
         sort: [
           Field("location")
             .geoDistance(GeoPoint(latitude: 39.6985, longitude: -105.024))
             .ascending(),
           Score().descending(),
         ]
       )

     let snapshot = try await (pipeline.execute())
     let docIDs = snapshot.results.map { $0.id }
     XCTAssertEqual(docIDs, ["solTacos", "eastsideTacos", "eastsideChicken"])
   }
   */

  func testLimitTheNumberOfDocumentsReturned() async throws {
    let firestore = db
    let pipeline = firestore.pipeline().collection(COLLECTION_NAME)
      .search(
        query: Field("location")
          .geoDistance(GeoPoint(latitude: 39.6985, longitude: -105.024))
          .lessThanOrEqual(100_000_000),
        sort: [
          Field("location")
            .geoDistance(GeoPoint(latitude: 39.6985, longitude: -105.024))
            .ascending(),
        ],
        limit: 3
      )

    let snapshot = try await (pipeline.execute())
    let docIDs = snapshot.results.map { $0.id }
    XCTAssertEqual(docIDs, ["solTacos", "lotusBlossomThai", "mileHighCatch"])
  }

  func testLimitTheNumberOfDocumentsScoredViaRetrievalDepth() async throws {
    let firestore = db
    var pipeline = firestore.pipeline().collection(COLLECTION_NAME)
      .search(
        query: DocumentMatches("taco"),
        retrievalDepth: 2,
        sort: [Score().descending()],
        addFields: [Score().as("score")]
      )

    var snapshot = try await (pipeline.execute())
    var docIDs = snapshot.results.map { $0.id ?? "" }
    XCTAssertEqual(docIDs, ["solTacos", "eastsideTacos"])

    pipeline = firestore.pipeline().collection(COLLECTION_NAME)
      .search(
        query: DocumentMatches("taco"),
        retrievalDepth: 1,
        sort: [Score().descending()]
      )

    snapshot = try await (pipeline.execute())
    docIDs = snapshot.results.map { $0.id ?? "" }
    XCTAssertEqual(docIDs, ["eastsideTacos"])
  }

  func testSkipsNDocuments() async throws {
    let firestore = db
    let pipeline = firestore.pipeline().collection(COLLECTION_NAME)
      .search(
        query: "chicken",
        offset: 2,
        limit: 2
      )

    let snapshot = try await (pipeline.execute())
    let docIDs = snapshot.results.map { $0.id ?? "" }.sorted()
    XCTAssertEqual(docIDs, ["goldenWaffle"])
  }

  /*
   func testSearchFullDocumentWithQueryExpansion() async throws {
     throw XCTSkip("Skipping search tests because backend is not compatible.")
     let firestore = db
     let pipeline = firestore.pipeline().collection(COLLECTION_NAME)
       .search(query: DocumentMatches("waffles"), queryEnhancement: .required)

     let snapshot = try await (pipeline.execute())
     let docIDs = snapshot.results.map { $0.id ?? "" }.sorted()
     XCTAssertEqual(docIDs, ["goldenWaffle", "sunnySideUp"])
   }
   */

  /*
   func testSearchSpecificFieldWithQueryExpansion() async throws {
     throw XCTSkip("Skipping search tests because backend is not compatible.")
     let firestore = db
     let pipeline = firestore.pipeline().collection(COLLECTION_NAME)
       .search(query: Field("menu").matches("waffles"), queryEnhancement: .required)

     let snapshot = try await (pipeline.execute())
     let docIDs = snapshot.results.map { $0.id ?? "" }.sorted()
     XCTAssertEqual(docIDs, ["goldenWaffle", "sunnySideUp"])
   }
   */

  /*
   func testSnippetOptions() async throws {
     throw XCTSkip("Skipping search tests because backend is not compatible.")
     let firestore = db
     let pipeline1 = firestore.pipeline().collection(COLLECTION_NAME)
       .search(
         query: Field("menu").matches("waffles"),
         addFields: [
           Field("menu").snippet("waffles", maxSnippetWidth: 10).as("snippet"),
         ]
       )

     let snapshot1 = try await (pipeline1.execute())
     XCTAssertEqual(snapshot1.results.count, 1)
     let doc1 = snapshot1.results[0]
     XCTAssertEqual(doc1.get("name") as? String, "The Golden Waffle")
     let snippet1 = doc1.get("snippet") as? String ?? ""
     XCTAssertGreaterThan(snippet1.count, 0)

     let pipeline2 = firestore.pipeline().collection(COLLECTION_NAME)
       .search(
         query: Field("menu").matches("waffles"),
         addFields: [
           Field("menu").snippet("waffles", maxSnippetWidth: 1000).as("snippet"),
         ]
       )
     let snapshot2 = try await (pipeline2.execute())
     XCTAssertEqual(snapshot2.results.count, 1)
     let doc2 = snapshot2.results[0]
     XCTAssertEqual(doc2.get("name") as? String, "The Golden Waffle")
     let snippet2 = doc2.get("snippet") as? String ?? ""
     XCTAssertGreaterThan(snippet2.count, 0)

     XCTAssertGreaterThan(snippet2.count, snippet1.count)
   }
   */

  /*
   func testSnippetOnMultipleFields() async throws {
     throw XCTSkip("Skipping search tests because backend is not compatible.")
     let firestore = db
     let pipeline1 = firestore.pipeline().collection(COLLECTION_NAME)
       .search(
         query: DocumentMatches("waffle"),
         addFields: [
           Field("menu").snippet("waffles", maxSnippetWidth: 2000).as("snippet"),
         ]
       )

     let snapshot1 = try await (pipeline1.execute())
     XCTAssertEqual(snapshot1.results.count, 1)
     let doc1 = snapshot1.results[0]
     XCTAssertEqual(doc1.get("name") as? String, "The Golden Waffle")
     let snippet1 = doc1.get("snippet") as? String ?? ""
     XCTAssertGreaterThan(snippet1.count, 0)

     let pipeline2 = firestore.pipeline().collection(COLLECTION_NAME)
       .search(
         query: DocumentMatches("waffle"),
         addFields: [
           Field("menu").stringConcat([Field("description")])
             .snippet("waffles", maxSnippetWidth: 2000).as("snippet"),
         ]
       )
     let snapshot2 = try await (pipeline2.execute())
     XCTAssertEqual(snapshot2.results.count, 1)
     let doc2 = snapshot2.results[0]
     XCTAssertEqual(doc2.get("name") as? String, "The Golden Waffle")
     let snippet2 = doc2.get("snippet") as? String ?? ""
     XCTAssertGreaterThan(snippet2.count, 0)

     XCTAssertGreaterThan(snippet2.count, snippet1.count)
   }
   */

  func testSearchLanguageCodeParam() async throws {
    let firestore = db

    // Scenario 1: Valid languageCode ("en") - should pass and return results
    let validLanguagePipeline = firestore.pipeline().collection(COLLECTION_NAME)
      .search(
        query: DocumentMatches("al pastor"),
        languageCode: "en",
        sort: [Score().descending()]
      )
    let validLanguageSnapshot = try await validLanguagePipeline.execute()
    XCTAssertEqual(validLanguageSnapshot.results.count, 1)
    XCTAssertEqual(validLanguageSnapshot.results[0].id, "solTacos")

    // Scenario 2: Invalid languageCode ("unknown") - should fail
    let invalidLanguagePipeline = firestore.pipeline().collection(COLLECTION_NAME)
      .search(
        query: DocumentMatches("waffles"),
        languageCode: "unknown"
      )
    do {
      _ = try await invalidLanguagePipeline.execute()
      XCTFail(
        "Executing pipeline with invalid language code should have thrown an error, but it succeeded."
      )
    } catch {
      // An error was thrown as expected.
    }
  }
}
