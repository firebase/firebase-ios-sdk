internal import FirestoreCore
import Foundation


// MARK: - Codable Convenience APIs on DocumentReference, CollectionReference, DocumentSnapshot, WriteBatch, Transaction

extension DocumentReference {
  public func setData<T: Encodable>(
    from value: T,
    encoder: Firestore.Encoder = Firestore.Encoder(),
    completion: ((Error?) -> Void)? = nil
  ) throws {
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

  public func setData<T: Encodable>(
    from value: T,
    merge: Bool,
    encoder: Firestore.Encoder = Firestore.Encoder(),
    completion: ((Error?) -> Void)? = nil
  ) throws {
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

  public func setData<T: Encodable>(
    from value: T,
    mergeFields: [Any],
    encoder: Firestore.Encoder = Firestore.Encoder(),
    completion: ((Error?) -> Void)? = nil
  ) throws {
    let encoded = try encoder.encode(value)
    setData(encoded, mergeFields: mergeFields, completion: completion)
  }

  public func getDocument<T: Decodable>(
    as type: T.Type,
    with serverTimestampBehavior: ServerTimestampBehavior = .none,
    decoder: Firestore.Decoder = .init(),
    source: FirestoreSource = .default,
    completion: @escaping (Result<T, Error>) -> Void
  ) {
    getDocument(source: source) { snapshot, error in
      guard let snapshot else {
        completion(.failure(error ?? FirestoreErrorCode.unknown.makeNSError(description: "Unknown getDocument error.")))
        return
      }
      let result = Result {
        try snapshot.data(as: T.self, with: serverTimestampBehavior, decoder: decoder)
      }
      completion(result)
    }
  }

  public func getDocument<T: Decodable>(
    as type: T.Type,
    with serverTimestampBehavior: ServerTimestampBehavior = .none,
    decoder: Firestore.Decoder = .init(),
    source: FirestoreSource = .default
  ) async throws -> T {
    let snap = try await getDocument(source: source)
    return try snap.data(as: type, with: serverTimestampBehavior, decoder: decoder)
  }
}

extension CollectionReference {
  @discardableResult
  public func addDocument<T: Encodable>(
    from value: T,
    encoder: Firestore.Encoder = Firestore.Encoder(),
    completion: ((Error?) -> Void)? = nil
  ) throws -> DocumentReference {
    let ref = document()
    try ref.setData(from: value, encoder: encoder, completion: completion)
    return ref
  }
}

extension DocumentSnapshot {
  public func data<T: Decodable>(
    as type: T.Type,
    with serverTimestampBehavior: ServerTimestampBehavior = .none,
    decoder: Firestore.Decoder = Firestore.Decoder()
  ) throws -> T {
    guard let doc = document, doc.isFoundDocument else {
      throw DecodingError.valueNotFound(
        type,
        DecodingError.Context(
          codingPath: [],
          debugDescription: "Document \(key.canonicalString) does not exist."
        )
      )
    }
    return try decoder.decode(
      type,
      from: doc.data,
      firestore: firestore,
      documentReference: reference,
      serverTimestampBehavior: serverTimestampBehavior
    )
  }
}

extension WriteBatch {
  @discardableResult
  public func setData<T: Encodable>(
    from value: T,
    forDocument doc: DocumentReference,
    encoder: Firestore.Encoder = Firestore.Encoder()
  ) throws -> WriteBatch {
    let parsed = try encoder.encodeToParsedData(
      value,
      databaseID: doc.firestore.databaseID,
      allowDelete: false,
      collectMask: false
    )
    appendParsedMutation(
      .set(key: doc.key, data: parsed.data, precondition: .none, transforms: parsed.transforms)
    )
    return self
  }

  @discardableResult
  public func setData<T: Encodable>(
    from value: T,
    forDocument doc: DocumentReference,
    merge: Bool,
    encoder: Firestore.Encoder = Firestore.Encoder()
  ) throws -> WriteBatch {
    if !merge {
      return try setData(from: value, forDocument: doc, encoder: encoder)
    }
    let parsed = try encoder.encodeToParsedData(
      value,
      databaseID: doc.firestore.databaseID,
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

  @discardableResult
  public func setData<T: Encodable>(
    from value: T,
    forDocument doc: DocumentReference,
    mergeFields: [Any],
    encoder: Firestore.Encoder = Firestore.Encoder()
  ) throws -> WriteBatch {
    let encoded = try encoder.encode(value)
    return setData(encoded, forDocument: doc, mergeFields: mergeFields)
  }
}

extension Transaction {
  @discardableResult
  public func setData<T: Encodable>(
    from value: T,
    forDocument doc: DocumentReference,
    encoder: Firestore.Encoder = Firestore.Encoder()
  ) throws -> Transaction {
    let parsed = try encoder.encodeToParsedData(
      value,
      databaseID: doc.firestore.databaseID,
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

  @discardableResult
  public func setData<T: Encodable>(
    from value: T,
    forDocument doc: DocumentReference,
    merge: Bool,
    encoder: Firestore.Encoder = Firestore.Encoder()
  ) throws -> Transaction {
    if !merge {
      return try setData(from: value, forDocument: doc, encoder: encoder)
    }
    let parsed = try encoder.encodeToParsedData(
      value,
      databaseID: doc.firestore.databaseID,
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

  @discardableResult
  public func setData<T: Encodable>(
    from value: T,
    forDocument doc: DocumentReference,
    mergeFields: [Any],
    encoder: Firestore.Encoder = Firestore.Encoder()
  ) throws -> Transaction {
    let encoded = try encoder.encode(value)
    return setData(encoded, forDocument: doc, mergeFields: mergeFields)
  }
}
