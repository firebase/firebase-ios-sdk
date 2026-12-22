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

// TODO: Remove `@preconcurrency` when these Objective-C types are `Sendable`.
@preconcurrency import FirebaseAppCheckInterop
@preconcurrency import FirebaseAuthInterop
@preconcurrency import FirebaseCore
import Foundation

// Avoids exposing internal FirebaseCore APIs to Swift users.
internal import FirebaseCoreExtension
private import FirebaseCoreInternal

/// The entry point of Firebase SQL: sends PostgREST requests to the Cloud SQL for PostgreSQL
/// database of a Firebase SQL service.
///
/// Get an instance with ``sql(app:config:)``: `SQL.sql(config:)` for the default `FirebaseApp`, or
/// `SQL.sql(app:config:)` for another app. To send custom headers with every request, create the
/// instance with ``initialize(app:config:settings:)`` first, once, when the app starts.
///
/// Start each request with ``from(_:)`` for a table or a view, or with
/// ``rpc(_:params:head:get:count:encoder:)``
/// for a PostgreSQL function, add filters and modifiers, and call `execute()`. Each call of the
/// builders adds one part of the PostgREST request, so filters, modifiers, and errors behave as the
/// [PostgREST API reference](https://docs.postgrest.org/en/stable/references/api.html) describes.
///
/// Every request carries the tokens of the ``app``:
/// - The Firebase Authentication ID token of the signed-in user, in the `x-firebase-auth-token`
///   header. Without a signed-in user, the request is sent without a token, and the server decides
///   what a signed-out user can do. When the token of the signed-in user can't be retrieved, the
///   request is not sent, and `execute()` throws the error of Firebase Authentication.
/// - The Firebase App Check token, in the `X-Firebase-AppCheck` header, when the app uses App
///   Check.
///
/// When the server rejects a token with a `401`, the SDK refreshes the tokens and sends the request
/// once more, even a write: the server doesn't run a request whose token it rejects. When the token
/// of the signed-in user can't be refreshed, `execute()` throws the error of Firebase
/// Authentication instead, and the next request refreshes the token again before it is sent.
///
/// An instance can be used from any task or thread. To cancel a request, cancel the task that
/// calls `execute()`. The SDK doesn't limit how many requests run at the same time: many writes at
/// once can use up the connections of the database of the service, which then rejects some of them,
/// for example with `PGRST000` and the status `503`. Send many rows in one `insert(_:)` of an array
/// instead, or limit how many requests the app runs at once.
///
/// ```swift
/// import FirebaseCore
/// import FirebaseSQL
///
/// struct Todo: Codable, Sendable {
///   let id: Int
///   let title: String
///   let done: Bool
/// }
///
/// let sql = SQL.sql(config: ServiceConfig(serviceID: "my-service", location: "us-central1"))
///
/// do {
///   let todos: [Todo] = try await sql.from("todos")
///     .select()
///     .eq("done", value: false)
///     .execute()
///     .value
/// } catch let error as FirebaseSQLError {
///   print("The server rejected the request: \(error.code ?? "") \(error.message)")
/// }
/// ```
public final class SQL: Sendable {
  // MARK: - Getting an instance

  /// Returns the instance of `app` for `config`, and creates it on the first call. Without `app`,
  /// it's the instance of the default `FirebaseApp`.
  ///
  /// The instances are cached by app, by ``restURL``, and by ``schemaName``: a call with a config
  /// that gives the same URL and the same schema returns the same instance, with the settings that
  /// it was created with. The host of the config is compared ignoring case. To use another schema,
  /// get another instance with a config that names it.
  ///
  /// A new instance has the default settings, `SQLSettings()`, without custom headers. To create it
  /// with other settings, call ``initialize(app:config:settings:)`` first, for example when the app
  /// starts.
  ///
  /// Each app has its own instances. The project ID of the service is the one in the options of
  /// the app, which come from the `GoogleService-Info.plist` file for the default app, and the
  /// requests carry the tokens of the app.
  ///
  /// ```swift
  /// let sql = SQL.sql(config: ServiceConfig(serviceID: "my-service", location: "us-central1"))
  ///
  /// let otherApp = FirebaseApp.app(name: "other")!
  /// let otherSQL = SQL.sql(app: otherApp, config: ServiceConfig(
  ///   serviceID: "my-service",
  ///   location: "us-central1"
  /// ))
  /// ```
  ///
  /// - Important: Without `app`, `FirebaseApp.configure()` must be called first. A missing default
  ///   app, a deleted app, an app without a project ID in its options, and an invalid config, such
  ///   as an empty ``ServiceConfig/serviceID``, are programming errors that stop the app.
  ///
  /// - Parameters:
  ///   - app: The app whose project ID and tokens the instance uses, or `nil`, the default, for the
  ///     default app.
  ///   - config: The service, and how to reach it.
  /// - Returns: The cached instance for `app` and `config`, or a new instance.
  public static func sql(app: FirebaseApp? = nil, config: ServiceConfig) -> SQL {
    let target = InstanceTarget(app: app, config: config)
    let registry = InstanceRegistry.shared
    if let existing = registry.existing(target.key, app: target.app) {
      return existing
    }
    let interop = target.interop()
    return registry.instance(target.key, app: target.app) {
      target.makeInstance(settings: SQLSettings(), interop: interop)
    }
  }

  /// Creates the instance of `app` for `config` with `settings`, and returns it. Without `app`,
  /// it's the instance of the default `FirebaseApp`.
  ///
  /// Call it once, when the app starts, after `FirebaseApp.configure()`: for example in the
  /// `init()` of the `App` of a SwiftUI app, or in `application(_:didFinishLaunchingWithOptions:)`.
  /// Then get the instance with ``sql(app:config:)`` everywhere else: it returns this instance,
  /// with these settings, and doesn't throw.
  ///
  /// The instances are cached as ``sql(app:config:)`` describes, and their settings never change.
  /// When the instance already exists, this method returns it if its settings are equal to
  /// `settings`, so that it can run again safely, and throws otherwise. An instance that
  /// ``sql(app:config:)`` created has the settings `SQLSettings()`. To change the settings of an
  /// instance, call ``terminate()`` on it, and then this method again.
  ///
  /// ```swift
  /// let config = ServiceConfig(serviceID: "my-service", location: "us-central1")
  /// let settings = SQLSettings(headers: ["X-App-Client": "ios"])
  ///
  /// @main
  /// struct TodoApp: App {
  ///   init() {
  ///     FirebaseApp.configure()
  ///     do {
  ///       try SQL.initialize(config: config, settings: settings)
  ///     } catch {
  ///       // For example, another part of the app created the instance first. Debug builds stop
  ///       // here; release builds go on with the instance as it is.
  ///       assertionFailure("Firebase SQL: \(error)")
  ///     }
  ///   }
  ///
  ///   var body: some Scene {
  ///     WindowGroup { TodoList() }
  ///   }
  /// }
  ///
  /// // Anywhere else, for example in a view: the instance with the header X-App-Client: ios.
  /// let sql = SQL.sql(config: config)
  /// ```
  ///
  /// - Important: Like ``sql(app:config:)``, a missing default app, a deleted app, an app without a
  ///   project ID in its options, and an invalid config are programming errors that stop the app.
  ///
  /// - Parameters:
  ///   - app: The app whose project ID and tokens the instance uses, or `nil`, the default, for the
  ///     default app.
  ///   - config: The service, and how to reach it.
  ///   - settings: The settings of the instance: its custom headers.
  /// - Returns: The new instance, or the cached instance when its settings are equal to `settings`.
  /// - Throws: A ``FirebaseSQLError`` in the ``FirebaseSQLErrorCategory/client`` category, which is
  ///   also logged: with the code `ALREADY_INITIALIZED` when the instance already exists with
  ///   other settings, with the code `RESERVED_HEADER` for a header that the SDK reserves, or with
  ///   the code `INVALID_ARGUMENT` for a header name that HTTP doesn't allow, or a value with a
  ///   line break or a null character. It then creates no instance.
  @discardableResult
  public static func initialize(app: FirebaseApp? = nil, config: ServiceConfig,
                                settings: SQLSettings) throws -> SQL {
    let target = InstanceTarget(app: app, config: config)
    do {
      // In the order of the names, so that the same headers always give the same error.
      for (name, value) in settings.headers.sorted(by: { $0.key < $1.key }) {
        if let error = HTTPHeaders.validationError(name: name, value: value,
                                                   source: "SQLSettings.headers") {
          throw error
        }
      }
      let registry = InstanceRegistry.shared
      if let existing = registry.existing(target.key, app: target.app) {
        try existing.checkSettings(settings)
        return existing
      }
      let interop = target.interop()
      return try registry.instance(target.key, app: target.app, settings: settings) {
        target.makeInstance(settings: settings, interop: interop)
      }
    } catch let error as FirebaseSQLError {
      SQLLog.warning(.initializeFailed, "SQL.initialize(app:config:settings:) threw \(error)")
      throw error
    }
  }

  // MARK: - Properties

  /// The `FirebaseApp` of this instance, whose project ID and tokens the requests use.
  public let app: FirebaseApp

  /// The URL of the PostgREST API of the service, which the URL of every request starts with.
  ///
  /// It comes from the ``ServiceConfig`` and from the project ID of the ``app``, with the host in
  /// lowercase. With the default host, port, and SSL, it is
  /// `https://firebasedataconnect.googleapis.com/v1/` followed by
  /// `projects/<projectID>/locations/<location>/services/<serviceID>/postgrest`.
  public let restURL: URL

  /// The PostgreSQL schema of the requests, or `nil` for the default schema of the service: the
  /// ``ServiceConfig/schemaName`` of the config.
  public let schemaName: String?

  /// The settings that this instance was created with, which never change.
  let settings: SQLSettings

  // MARK: - Requests

  /// Starts a request on the table or view named `table`.
  ///
  /// Choose the operation on the returned ``QueryBuilder``: ``QueryBuilder/select(_:head:count:)``
  /// to read rows, or one of its writes. Then add filters and modifiers, and call `execute()`.
  ///
  /// The table must be in the schema of this instance (see ``ServiceConfig/schemaName``). Its
  /// name is case-sensitive, and PostgreSQL stores unquoted names in lowercase. The name is sent as
  /// one segment of the URL path, so it can contain any character, such as a space or a `/`.
  ///
  /// PostgREST: `/<table>`, for example `GET /todos?select=*`.
  ///
  /// ```swift
  /// let todos: [Todo] = try await sql.from("todos").select().execute().value
  /// ```
  ///
  /// - Parameter table: The name of the table or view. An empty name, `.`, and `..` are rejected:
  ///   `execute()` throws a ``FirebaseSQLError`` with the code `INVALID_ARGUMENT`.
  /// - Returns: A ``QueryBuilder`` for `table`.
  public func from(_ table: String) -> QueryBuilder {
    QueryBuilder(sql: self, table: table)
  }

  /// Calls the PostgreSQL function named `function` with the arguments in `params`, encoded to a
  /// JSON object.
  ///
  /// By default, the function is called with a `POST` request whose body is the JSON object of the
  /// arguments. A function that returns one value answers with its JSON value; a function that
  /// returns rows, with `returns setof` or `returns table`, can be filtered, ordered, and paginated
  /// like a table, with the methods of the returned ``FilterBuilder``.
  ///
  /// With `get` or `head`, each argument is sent as a query parameter with its name instead: an
  /// argument that is `null` is left out, so that the function uses the default value of the
  /// parameter, an array is sent as an array literal, such as `{1,2}`, and an object as its JSON
  /// text. PostgREST runs GET and HEAD requests in a read-only transaction, so a function that
  /// changes data must be called with POST. GET and HEAD calls are retried after a transient
  /// failure; POST calls are not.
  ///
  /// PostgREST: `POST /rpc/<function>`, or `GET` or `HEAD /rpc/<function>?<argument>=<value>`.
  ///
  /// ```swift
  /// struct Numbers: Encodable {
  ///   let a: Int
  ///   let b: Int
  /// }
  ///
  /// // POST /rpc/add_numbers with the body {"a":2,"b":3}
  /// let sum: Int = try await sql.rpc("add_numbers", params: Numbers(a: 2, b: 3)).execute().value
  ///
  /// // GET /rpc/todos_due_before?day=2026-12-01&limit=5, and count every row.
  /// let result: OperationResult<[Todo]> = try await sql.rpc(
  ///   "todos_due_before",
  ///   params: ["day": "2026-12-01"],
  ///   get: true,
  ///   count: .exact
  /// )
  /// .limit(5)
  /// .execute()
  /// ```
  ///
  /// - Parameters:
  ///   - function: The name of the function, which must be in the schema of this instance. It is
  ///     case-sensitive, and is sent as one segment of the URL path.
  ///   - params: A value that encodes to a JSON object, whose keys are the names of the arguments.
  ///   - head: Whether to send a `HEAD` request, whose response has no body, to get only the
  ///     ``OperationResult/count``. It wins over `get`. `false` by default.
  ///   - get: Whether to send a `GET` request, for a function that doesn't change data. `false` by
  ///     default.
  ///   - count: The algorithm with which PostgREST counts the rows that the function returns, or
  ///     `nil`, the default, to count nothing.
  ///   - encoder: The encoder of `params`, or `nil` for `JSONEncoder.firebaseSQL()`.
  /// - Returns: A ``FilterBuilder`` for the result of the function.
  /// - Throws: The `EncodingError` of the encoder, or a ``FirebaseSQLError`` with the code
  ///   `INVALID_ARGUMENT` when `params` doesn't encode to a JSON object.
  public func rpc(_ function: String,
                  params: some Encodable,
                  head: Bool = false,
                  get: Bool = false,
                  count: CountOption? = nil,
                  encoder: JSONEncoder? = nil) throws -> FilterBuilder {
    let body = try SQLJSONCoding.encode(params, encoder: encoder)
    let state = try Self.functionCall(function, arguments: body, head: head, get: get,
                                      count: count)
    return FilterBuilder(sql: self, state: state)
  }

  /// Calls the PostgreSQL function named `function` with arguments of different types, such as
  /// `["day": "2026-12-01", "limit": 5]`.
  ///
  /// See ``rpc(_:params:head:get:count:encoder:)`` for the parameters.
  public func rpc(_ function: String,
                  params: [String: any Encodable],
                  head: Bool = false,
                  get: Bool = false,
                  count: CountOption? = nil,
                  encoder: JSONEncoder? = nil) throws -> FilterBuilder {
    try rpc(function, params: params.mapValues(AnyEncodableValue.init), head: head, get: get,
            count: count, encoder: encoder)
  }

  /// Calls the PostgreSQL function named `function` without arguments: a `POST` request with the
  /// body `{}`, or a `GET` or `HEAD` request without query parameters.
  ///
  /// See ``rpc(_:params:head:get:count:encoder:)`` for the parameters.
  ///
  /// ```swift
  /// let open: Int = try await sql.rpc("count_open_todos").execute().value
  /// ```
  public func rpc(_ function: String,
                  head: Bool = false,
                  get: Bool = false,
                  count: CountOption? = nil) -> FilterBuilder {
    let state = Self.functionCall(function, head: head, get: get, count: count)
    return FilterBuilder(sql: self, state: state)
  }

  // MARK: - Lifecycle

  /// Terminates this instance: cancels its requests in flight, removes it from the cache, and
  /// returns when the cancelled requests have ended.
  ///
  /// After this call, `execute()` throws a ``FirebaseSQLError`` with the code `TERMINATED` on
  /// every builder of this instance, including the builders created earlier, and so does a request
  /// in flight that the call stops. ``sql(app:config:)`` and ``initialize(app:config:settings:)``
  /// with the same config then create another instance, which works normally, with the settings of
  /// that call. Calling `terminate()` again has no effect. Deleting the ``app`` terminates its
  /// instances at once, without waiting for their requests in flight to end.
  ///
  /// ```swift
  /// // Change the headers of an instance that is in use.
  /// await sql.terminate()
  /// let newSQL = try SQL.initialize(
  ///   app: sql.app,
  ///   config: config,
  ///   settings: SQLSettings(headers: ["X-Request-Source": "sync"])
  /// )
  /// ```
  public func terminate() async {
    InstanceRegistry.shared.remove(self)
    await executor.terminate()
  }

  // MARK: - Internal

  /// The class with which FirebaseCore finds Firebase SQL, to add it to the user agent of the
  /// requests of Firebase.
  @objc(FIRSQLComponent) class SQLComponent: NSObject {
    @objc static func sdkVersion() -> String {
      FirebaseVersion()
    }
  }

  let executor: RequestExecutor

  init(app: FirebaseApp,
       config: ServiceConfig,
       serviceURL: URL,
       settings: SQLSettings = SQLSettings(),
       auth: AuthInterop?,
       appCheck: AppCheckInterop?,
       transport: any HTTPTransport,
       retryDelay: @escaping RequestExecutor.RetryDelay = RequestExecutor.defaultRetryDelay) {
    self.app = app
    restURL = serviceURL
    schemaName = config.schemaName
    self.settings = settings
    executor = RequestExecutor(
      serviceURL: serviceURL,
      schemaName: config.schemaName,
      appID: app.options.googleAppID,
      isDataCollectionEnabled: { app.isDataCollectionDefaultEnabled },
      tokenProvider: TokenProvider(auth: auth, appCheck: appCheck),
      transport: transport,
      instanceHeaders: HTTPHeaders(settings.headers),
      retryDelay: retryDelay
    )
  }

  /// Throws an `ALREADY_INITIALIZED` error when `settings` differ from the settings of this
  /// instance. The message names the headers that differ, but not their values, which can be
  /// secrets.
  func checkSettings(_ settings: SQLSettings) throws {
    guard settings != self.settings else { return }
    let names = Set(settings.headers.keys).union(self.settings.headers.keys)
      .filter { settings.headers[$0] != self.settings.headers[$0] }
      .sorted()
    throw FirebaseSQLError.client(
      FirebaseSQLError.Code.alreadyInitialized,
      "An SQL instance for this app and config already exists with other settings; these " +
        "headers differ: \(names.joined(separator: ", ")). Pass the same settings, call " +
        "SQL.sql(app:config:) to get the instance as it is, or call terminate() on the " +
        "instance first to create it again with these settings."
    )
  }

  /// Terminates this instance like ``terminate()``, but at once, without waiting for its requests
  /// in flight to end, when its app is deleted. The caller removes it from the cache.
  func terminateWithoutWaiting() {
    executor.terminateWithoutWaiting()
  }

  /// Returns the message of the programming error of getting an instance of `app` after it was
  /// deleted, or `nil` when `app` was not deleted.
  ///
  /// FirebaseCore forgets a deleted app: `FirebaseApp.app(name:)` then returns `nil` for its name,
  /// or the app that `FirebaseApp.configure(name:options:)` configured again with that name. An app
  /// that FirebaseCore never knew, which only tests can create, counts as deleted too.
  static func deletedAppMessage(_ app: FirebaseApp) -> String? {
    guard FirebaseApp.app(name: app.name) !== app else { return nil }
    return "The Firebase app named \"\(app.name)\" was deleted."
  }

  /// Sends a request, and returns its response without decoding it.
  func execute(_ state: RequestState) async throws -> OperationResult<Void> {
    let response = try await executor.execute(state)
    return OperationResult(response, value: ())
  }

  /// Sends a request, and decodes the body of its response into `T`.
  func execute<T: Decodable>(_ state: RequestState, as type: T.Type,
                             decoder: JSONDecoder?) async throws -> OperationResult<T> {
    let response = try await executor.execute(state)
    if response.data.isEmpty {
      throw DecodingError.dataCorrupted(DecodingError.Context(
        codingPath: [],
        debugDescription: "The response has no body to decode as \(T.self). A write returns " +
          "rows only when select() follows it, for example insert(...).select(), and a request " +
          "with head: true never returns rows: read OperationResult.count instead."
      ))
    }
    let value = try (decoder ?? SQLJSONCoding.makeDecoder()).decode(T.self, from: response.data)
    return OperationResult(response, value: value)
  }

  /// Returns why `name` can't be one segment of the URL path, or `nil` when it can.
  static func pathSegmentError(_ name: String, kind: String) -> String? {
    guard name.isEmpty || name == "." || name == ".." else { return nil }
    return "The \(kind) name must not be empty, \".\", or \"..\", but is \"\(name)\"."
  }

  /// Returns the state of a call of `function` without arguments.
  private static func functionCall(_ function: String, head: Bool, get: Bool,
                                   count: CountOption?) -> RequestState {
    var state = RequestState(pathSegments: ["rpc", function], isFunctionCall: true)
    if let message = pathSegmentError(function, kind: "function") {
      state.reject(message)
    }
    state.count = count
    state.method = head ? .head : (get ? .get : .post)
    if state.method == .post {
      // A call without arguments sends an empty JSON object.
      state.body = Data("{}".utf8)
    }
    return state
  }

  /// Returns the state of a call of `function` with the JSON object `arguments`, or without
  /// arguments when they are `null`.
  private static func functionCall(_ function: String, arguments: Data, head: Bool, get: Bool,
                                   count: CountOption?) throws -> RequestState {
    var state = functionCall(function, head: head, get: get, count: count)
    // PostgREST calls the function with the keys of an object as its arguments. The encoder wrote
    // valid JSON, so its first byte tells an object from the other values.
    switch JSONText.firstByte(of: arguments) {
    case UInt8(ascii: "{"):
      break
    case UInt8(ascii: "n"):
      // `null`: the function is called without arguments.
      return state
    case let first:
      throw FirebaseSQLError.invalidArgument(
        "The arguments of a function must be an object, like a struct or a dictionary, but are " +
          "\(first == UInt8(ascii: "[") ? "an array" : "a single value")."
      )
    }
    if state.method == .post {
      state.body = arguments
      return state
    }
    // Each argument is formatted from the text that the encoder wrote, so that numbers keep their
    // digits. The last of the members with the same name wins, as with `JSONSerialization`.
    guard case let .object(members) = JSONText.value(of: arguments) else {
      throw FirebaseSQLError.invalidArgument(
        "The arguments of a function must be an object, like a struct or a dictionary."
      )
    }
    var values: [String: JSONText.Value] = [:]
    for member in members {
      values[member.name] = member.value
    }
    for name in values.keys.sorted() {
      if let value = PostgrestSyntax.functionArgument(values[name]!) {
        state.appendParameter(name, value)
      }
    }
    return state
  }
}

/// The app and the config of a call that gets an instance, once checked: the app exists and has a
/// project ID, and the config names a valid service. Anything else is a programming error that
/// stops the app.
private struct InstanceTarget {
  let app: FirebaseApp
  let config: ServiceConfig
  let serviceURL: URL
  let key: InstanceRegistry.Key

  init(app: FirebaseApp?, config: ServiceConfig) {
    guard let app = app ?? FirebaseApp.app() else {
      fatalError("`FirebaseApp.configure()` needs to be called before using Firebase SQL.")
    }
    if let message = SQL.deletedAppMessage(app) {
      fatalError(message)
    }
    guard let projectID = app.options.projectID, !projectID.isEmpty else {
      fatalError("The Firebase app named \"\(app.name)\" has no project ID in its options.")
    }
    switch config.serviceURL(projectID: projectID) {
    case let .success(url): serviceURL = url
    case let .failure(error): fatalError(error.message)
    }
    self.app = app
    self.config = config
    key = InstanceRegistry.Key(app: app, restURL: serviceURL, schemaName: config.schemaName)
    InstanceRegistry.shared.observeAppDeletions()
  }

  /// The Firebase Authentication and Firebase App Check of the app, which a new instance uses.
  /// They are looked up before the lock of the cache is taken.
  func interop() -> (auth: AuthInterop?, appCheck: AppCheckInterop?) {
    (
      ComponentType<AuthInterop>.instance(for: AuthInterop.self, in: app.container),
      ComponentType<AppCheckInterop>.instance(for: AppCheckInterop.self, in: app.container)
    )
  }

  /// Returns a new instance with `settings`, which sends its requests with `URLSession`.
  func makeInstance(settings: SQLSettings,
                    interop: (auth: AuthInterop?, appCheck: AppCheckInterop?)) -> SQL {
    SQL(
      app: app,
      config: config,
      serviceURL: serviceURL,
      settings: settings,
      auth: interop.auth,
      appCheck: interop.appCheck,
      transport: URLSessionTransport.shared
    )
  }
}

/// The instances of every app, by their URL and their schema.
final class InstanceRegistry: Sendable {
  static let shared = InstanceRegistry()

  /// What identifies an instance: its app, its ``SQL/restURL``, and its ``SQL/schemaName``. The
  /// host is in lowercase in the URL, so hosts that differ only in case give the same key; the IDs
  /// of the service are case-sensitive.
  struct Key: Hashable {
    let appName: String
    let restURL: URL
    let schemaName: String?

    init(app: FirebaseApp, restURL: URL, schemaName: String?) {
      appName = app.name
      self.restURL = restURL
      self.schemaName = schemaName
    }
  }

  private struct State {
    var instances: [Key: SQL] = [:]
    var observer: (any NSObjectProtocol)?
  }

  private let state = UnfairLock(State())

  /// Returns the cached instance of `app` for `key`, or `nil` if none is cached.
  func existing(_ key: Key, app: FirebaseApp) -> SQL? {
    state.withLock { state in
      guard let instance = state.instances[key], instance.app === app else { return nil }
      return instance
    }
  }

  /// Returns the instance of `app` for `key`, or the instance that `create` returns, which it
  /// caches.
  func instance(_ key: Key, app: FirebaseApp, create: () -> SQL) -> SQL {
    state.withLock { state in
      // An app that was deleted and configured again with the same name gets new instances.
      if let instance = state.instances[key], instance.app === app {
        return instance
      }
      let instance = create()
      state.instances[key] = instance
      return instance
    }
  }

  /// Returns the instance of `app` for `key` when its settings are equal to `settings`, or the
  /// instance that `create` returns, which it caches. It checks and creates in one step, so that
  /// two calls with different settings at the same time get one instance and one error.
  ///
  /// - Throws: An `ALREADY_INITIALIZED` error when the cached instance has other settings.
  func instance(_ key: Key, app: FirebaseApp, settings: SQLSettings,
                create: () -> SQL) throws -> SQL {
    try state.withLock { state in
      if let instance = state.instances[key], instance.app === app {
        try instance.checkSettings(settings)
        return instance
      }
      let instance = create()
      state.instances[key] = instance
      return instance
    }
  }

  /// Removes `instance`, so that ``instance(_:app:create:)`` creates another one.
  func remove(_ instance: SQL) {
    state.withLock { state in
      if let key = state.instances.first(where: { $0.value === instance })?.key {
        state.instances.removeValue(forKey: key)
      }
    }
  }

  /// Terminates the instances of an app when it is deleted.
  func observeAppDeletions() {
    state.withLock { state in
      guard state.observer == nil else { return }
      state.observer = NotificationCenter.default.addObserver(
        forName: .firAppDelete,
        object: nil,
        queue: nil
      ) { [weak self] notification in
        guard let appName = notification.userInfo?[kFIRAppNameKey] as? String else { return }
        self?.terminateInstances(appName: appName)
      }
    }
  }

  private func terminateInstances(appName: String) {
    let instances = state.withLock { state in
      let keys = state.instances.keys.filter { $0.appName == appName }
      return keys.compactMap { state.instances.removeValue(forKey: $0) }
    }
    // At once, so that the instances refuse every call as soon as the app is deleted.
    for instance in instances {
      instance.terminateWithoutWaiting()
    }
  }
}
