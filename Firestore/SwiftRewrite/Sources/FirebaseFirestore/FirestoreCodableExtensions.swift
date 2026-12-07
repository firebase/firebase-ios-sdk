internal import FirestoreCore
import Foundation

// MARK: - Codable Convenience APIs on DocumentReference, CollectionReference, DocumentSnapshot, WriteBatch, Transaction

public extension DocumentReference {
  /// Encodes `value` and writes it to the document referred to by this `DocumentReference`,
  /// overwriting any existing document data.
  func setData<T: Encodable>(from value: T,
                             encoder: Firestore.Encoder = Firestore.Encoder(),
                             completion: ((Error?) -> Void)? = nil) throws {
    let parsed = try encoder.encodeToParsedData(
      value,
      databaseID: firestore.databaseID,
      allowDelete: false,
      collectMask: false
    )
    enqueueMutation(
      .set(key: key, data: parsed.data, precondition: .none, transforms: parsed.transforms),
      completion: completion
    )
  }

  /// Encodes `value` and writes it to the document referred to by this `DocumentReference`,
  /// optionally merging fields into any existing document when `merge` is `true`.
  func setData<T: Encodable>(from value: T,
                             merge: Bool,
                             encoder: Firestore.Encoder = Firestore.Encoder(),
                             completion: ((Error?) -> Void)? = nil) throws {
    if !merge {
      try setData(from: value, encoder: encoder, completion: completion)
      return
    }
    let parsed = try encoder.encodeToParsedData(
      value,
      databaseID: firestore.databaseID,
      allowDelete: true,
      collectMask: true
    )
    enqueueMutation(
      .patch(
        key: key,
        data: parsed.data,
        mask: parsed.fieldMask ?? [],
        precondition: .none,
        transforms: parsed.transforms
      ),
      completion: completion
    )
  }

  /// Encodes `value` and merges only the specified `mergeFields` into the document referred to by
  /// this `DocumentReference`.
  func setData<T: Encodable>(from value: T,
                             mergeFields: [Any],
                             encoder: Firestore.Encoder = Firestore.Encoder(),
                             completion: ((Error?) -> Void)? = nil) throws {
    let encoded = try encoder.encode(value)
    setData(encoded, mergeFields: mergeFields, completion: completion)
  }

  /// Reads the document referred to by this `DocumentReference` and decodes its contents as `type`,
  /// invoking `completion` with the decoded result.
  func getDocument<T: Decodable>(as type: T.Type,
                                 with serverTimestampBehavior: ServerTimestampBehavior = .none,
                                 decoder: Firestore.Decoder = .init(),
                                 source: FirestoreSource = .default,
                                 completion: @escaping (Result<T, Error>) -> Void) {
    getDocument(source: source) { snapshot, error in
      guard let snapshot else {
        completion(
          .failure(
            error
              ?? FirestoreErrorCode.unknown.makeNSError(description: "Unknown getDocument error.")
          )
        )
        return
      }
      let result = Result {
        try snapshot.data(as: T.self, with: serverTimestampBehavior, decoder: decoder)
      }
      completion(result)
    }
  }

  /// Asynchronously reads the document referred to by this `DocumentReference` and decodes its
  /// contents as `type`.
  func getDocument<T: Decodable>(as type: T.Type,
                                 with serverTimestampBehavior: ServerTimestampBehavior = .none,
                                 decoder: Firestore.Decoder = .init(),
                                 source: FirestoreSource = .default) async throws -> T {
    let snap = try await getDocument(source: source)
    return try snap.data(as: type, with: serverTimestampBehavior, decoder: decoder)
  }
}

public extension CollectionReference {
  /// Adds a new document with an auto-generated ID to this collection by encoding `value`.
  @discardableResult
  func addDocument<T: Encodable>(from value: T,
                                 encoder: Firestore.Encoder = Firestore.Encoder(),
                                 completion: ((Error?) -> Void)? = nil) throws
    -> DocumentReference {
    let ref = document()
    try ref.setData(from: value, encoder: encoder, completion: completion)
    return ref
  }
}

public extension DocumentSnapshot {
  /// Decodes the fields of this `DocumentSnapshot` into an instance of `type`.
  /// When the document does not exist, optional types decode to `nil` while non-optional types
  /// throw `DecodingError.valueNotFound`.
  func data<T: Decodable>(as type: T.Type,
                          with serverTimestampBehavior: ServerTimestampBehavior = .none,
                          decoder: Firestore.Decoder = Firestore.Decoder()) throws -> T {
    let rootValue: FirestoreValue =
      if let doc = document, doc.isFoundDocument {
        .map(doc.data.fields)
      } else {
        .null
      }
    return try decoder.decode(
      type,
      fromValue: rootValue,
      firestore: firestore,
      documentReference: reference,
      serverTimestampBehavior: serverTimestampBehavior
    )
  }
}

public extension WriteBatch {
  /// Encodes `value` and adds a write operation overwriting `doc` to this batch.
  @discardableResult
  func setData<T: Encodable>(from value: T,
                             forDocument doc: DocumentReference,
                             encoder: Firestore.Encoder = Firestore
                               .Encoder()) throws -> WriteBatch {
    validateDocument(doc)
    let parsed = try encoder.encodeToParsedData(
      value,
      databaseID: firestore.databaseID,
      allowDelete: false,
      collectMask: false
    )
    appendParsedMutation(
      .set(key: doc.key, data: parsed.data, precondition: .none, transforms: parsed.transforms)
    )
    return self
  }

  /// Encodes `value` and adds a write operation to `doc`, optionally merging fields when `merge`
  /// is `true`.
  @discardableResult
  func setData<T: Encodable>(from value: T,
                             forDocument doc: DocumentReference,
                             merge: Bool,
                             encoder: Firestore.Encoder = Firestore
                               .Encoder()) throws -> WriteBatch {
    if !merge {
      return try setData(from: value, forDocument: doc, encoder: encoder)
    }
    validateDocument(doc)
    let parsed = try encoder.encodeToParsedData(
      value,
      databaseID: firestore.databaseID,
      allowDelete: true,
      collectMask: true
    )
    appendParsedMutation(
      .patch(
        key: doc.key,
        data: parsed.data,
        mask: parsed.fieldMask ?? [],
        precondition: .none,
        transforms: parsed.transforms
      )
    )
    return self
  }

  /// Encodes `value` and merges only the specified `mergeFields` into `doc` as part of this batch.
  @discardableResult
  func setData<T: Encodable>(from value: T,
                             forDocument doc: DocumentReference,
                             mergeFields: [Any],
                             encoder: Firestore.Encoder = Firestore
                               .Encoder()) throws -> WriteBatch {
    let encoded = try encoder.encode(value)
    return setData(encoded, forDocument: doc, mergeFields: mergeFields)
  }
}

public extension Transaction {
  /// Encodes `value` and writes it to `doc` within this transaction, overwriting any existing data.
  @discardableResult
  func setData<T: Encodable>(from value: T,
                             forDocument doc: DocumentReference,
                             encoder: Firestore.Encoder = Firestore
                               .Encoder()) throws -> Transaction {
    validateDocument(doc)
    let parsed = try encoder.encodeToParsedData(
      value,
      databaseID: firestore.databaseID,
      allowDelete: false,
      collectMask: false
    )
    recordSet(
      key: doc.key,
      data: parsed.data,
      mergeMask: nil,
      transforms: parsed.transforms
    )
    return self
  }

  /// Encodes `value` and writes it to `doc` within this transaction, optionally merging fields
  /// when `merge` is `true`.
  @discardableResult
  func setData<T: Encodable>(from value: T,
                             forDocument doc: DocumentReference,
                             merge: Bool,
                             encoder: Firestore.Encoder = Firestore
                               .Encoder()) throws -> Transaction {
    if !merge {
      return try setData(from: value, forDocument: doc, encoder: encoder)
    }
    validateDocument(doc)
    let parsed = try encoder.encodeToParsedData(
      value,
      databaseID: firestore.databaseID,
      allowDelete: true,
      collectMask: true
    )
    recordSet(
      key: doc.key,
      data: parsed.data,
      mergeMask: parsed.fieldMask ?? [],
      transforms: parsed.transforms
    )
    return self
  }

  /// Encodes `value` and merges only the specified `mergeFields` into `doc` within this
  /// transaction.
  @discardableResult
  func setData<T: Encodable>(from value: T,
                             forDocument doc: DocumentReference,
                             mergeFields: [Any],
                             encoder: Firestore.Encoder = Firestore
                               .Encoder()) throws -> Transaction {
    let encoded = try encoder.encode(value)
    return setData(encoded, forDocument: doc, mergeFields: mergeFields)
  }
}
