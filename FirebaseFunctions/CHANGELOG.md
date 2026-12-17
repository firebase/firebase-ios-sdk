# Unreleased
- [fixed] Fixed two Swift concurrency warnings, introduced in 13.2.0, about
  `Callable` storing a non-`Sendable` `FirebaseDataEncoder` and
  `FirebaseDataDecoder`. (#17116)
- [changed] Cloud Functions no longer depends on `GTMSessionFetcher`. Apps that
  import `GTMSessionFetcher` directly must declare it as a dependency. (#17063)
- [changed] If a callable function's URL is a custom domain, configure the
  callable with the function's final URL rather than a URL that redirects to
  it. After a redirect to a different origin, callable requests include the
  Auth, FCM, and App Check tokens for the `Functions` instance's default
  endpoint (`https://<region>-<project-id>.cloudfunctions.net`, where
  `<region>` is `us-central1` for instances created with a custom domain) and
  for `googleapis.com` and `google.com` hosts. (#17063)
- [changed] Cancelling the task that awaits `HTTPSCallable.call(_:)`,
  `Callable.call(_:)`, or `Callable.callAsFunction(_:)` now cancels the HTTP
  request, and the call throws `CancellationError`. (#6077, #17063)
- [changed] Streaming callable functions (`Callable.stream(_:)`) now use the
  same network session as other callable requests. Streams send the standard
  Firebase User-Agent and keep cookies in Firebase's own cookie storage rather
  than `HTTPCookieStorage.shared`. (#17064)
- [changed] **Breaking Change**: Callable calls (`HTTPSCallable` /
  `FIRHTTPSCallable`) now report transport `NSURLErrorDomain` failures other
  than timeouts and cancellations as `FunctionsErrorDomain` errors with code
  `FunctionsErrorCode.unavailable` (`FIRFunctionsErrorCodeUnavailable`) and the
  original error under `NSUnderlyingErrorKey`, matching streaming calls. Code
  that catches `URLError` or checks `NSURLErrorDomain` directly should now
  inspect `NSUnderlyingErrorKey` instead. Timeouts continue to report
  `FunctionsErrorCode.deadlineExceeded`
  (`FIRFunctionsErrorCodeDeadlineExceeded`), and `NSURLErrorCancelled` is still
  thrown unchanged. (#17262)

# 13.1.0
- [fixed] Fixed callable streams failing with "Unexpected format for streamed
  response." when the server sends SSE comment lines, such as the `: ping`
  heartbeat emitted during long-running streaming functions. (#16605)

# 12.19.0
- [changed] Requests directed to the local emulator over a non-loopback HTTP connection
  when tokens are present will now explicitly fail with an `unauthenticated` error
  instead of silently omitting the tokens and proceeding. (#16536)
- [added] Added a DEBUG-only `allowInsecureTokenAttachment` property on `Functions` to
  allow insecure token attachment over HTTP for physical device testing. (#16536)

# 12.17.0
- [fixed] Resolved a concurrency resource leak in Functions stream cancellation. (#16392)
- [changed] Enforced stricter transport layer security when using the emulator:
  Auth, FCM, and AppCheck tokens are no longer attached to outbound requests if
  the connection is made over HTTP to a non-loopback host. (#16395)

# 12.13.0
- [fixed] Fixed a release-build crash in `HTTPSCallable.call()` when using
  Xcode 26.4 (Swift 6.3) that was caused by a Swift regression in `async let`
  teardown. (#15974)

# 12.0.0
- [changed] **Breaking Change**: Mark `HTTPSCallable` and `HTTPSCallableOptions`
  as `final` classes for Swift clients. This was to achieve Swift 6 checked
  `Sendable` support.

# 11.12.0
- [fixed] Fix regression from 11.6.0 where `HTTPSCallable` did not invoke
  completion block on main thread (#14653).

# 11.10.0
- [added] Streaming callable functions are now supported.

# 11.9.0
- [fixed] Fixed App Check token reporting to enable differentiating outdated
  (`MISSING`) and inauthentic (`INVALID`) clients; see [Monitor App Check
  request metrics for Cloud Functions](https://firebase.google.com/docs/app-check/monitor-functions-metrics)
  for more details.

# 10.10.0
- [fixed] Fixed potential memory leak of Functions instances. (#11248)
- [added] Callable functions can now opt in to using limited-use App Check
  tokens. (#11270)

# 10.0.0
- [fixed] Remove unnecessary and unused `encoder` and `decoder` parameters from
  `public func call(_ data: Request) async throws -> Response` API. (#9891)

# 9.3.0
- [fixed] Fixed error code generation for HTTP 409 - "already exists". (#9942)

# 9.2.0
- [fixed] Fixed regressions in error code processing introduced in 9.0.0. (#9855)
- [fixed] Importing FirebaseFunctions no longer exposes internal FirebaseCore APIs. (#9884)

# 9.0.0
- [changed] The FirebaseFunctionsSwift library has been removed. All of its APIs are now included
  in the FirebaseFunctions library. Please remove references to FirebaseFunctionsSwift from Podfiles
  and Swift Package Manager configurations. `import FirebaseFunctionsSwift` should be replaced with
  `import FirebaseFunctions`.
- [changed] Backported Callable async/await APIs to iOS 13, etc. (#9483).
- [changed] The global variables `FunctionsErrorDomain` and `FunctionsErrorDetailsKey` are
  restored for Swift only.
- [added] Added a new method `httpsCallable(url:)` to create callables with URLs other than cloudfunctions.net.

# 8.15.0
- [deprecated] The global variables `FIRFunctionsErrorDomain` and `FIRFunctionsErrorDetailsKey` are
  deprecated and will be removed in v9.0.0. (#9569)

# 8.9.0
- [fixed] Add watchOS support for Swift Package Manager (#8864).

# 8.7.0
- [fixed] Add watchOS support (#8499).
- [changed] Don't set the App Check header in the case of App Check error (#8558).

# 8.3.0
- [fixed] Fixed an issue where subclassing Functions was unusable (#8265).

# 8.2.0
- [fixed] Fixed an issue where factory class methods returned a new instance on every invocation, causing emulator settings to not persist between invocations (#7783).

# 8.0.0
- [added] Added abuse reduction features. (#7928)

# 7.7.0
- [fixed] Fixed missing "http://" prefix when using Functions with the emulator. (#7537, #7538)

# 7.2.0
- [added] Made emulator connection API consistent between Auth, Database, Firestore, and Functions (#5916).

# 7.1.0
- [added] Added a constructor to set a custom domain. (#6787)

# 2.9.0
- [changed] Weak dependency on Instance ID replaced by Firebase Messaging. (#6395)

# 2.8.0
- [changed] New public header structure. (#6193)

# 2.7.0
- [changed] Functionally neutral source reorganization. (#5858)

# 2.6.0
- [fixed] Fix internal analyzer issue with error assignment (#4164).

# 2.4.0
- [added] Introduce community support for tvOS and macOS (#2506).

# 2.3.0
- [changed] Change the default timeout for callable functions to 70s (#2329).
- [added] Add a method to change the timeout for a callable (#2329).

# 2.1.0
- [added] Add a constructor to set the region.
- [added] Add a method to set a Cloud Functions emulator origin to use, for testing.

# 2.0.0
- [fixed] Remove FIR prefix on FIRFunctionsErrorCode in Swift.

# 1.0.0
- Initial public release
