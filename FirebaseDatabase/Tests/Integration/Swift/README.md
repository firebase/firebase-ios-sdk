# Realtime Database Swift integration tests

The `DatabaseIntegration` Swift Package Manager test target runs these tests
against the [Realtime Database emulator](https://firebase.google.com/docs/emulator-suite/connect_rtdb).
They cover the same behavior as the Objective-C integration tests in
`FirebaseDatabase/Tests/Integration/*.m`, which run through CocoaPods.

## Running the tests

1. Start the emulator, which listens on `127.0.0.1:9000`:

   ```
   scripts/run_database_emulator.sh start
   ```

2. Put the SPM test schemes in place, then run the tests on a simulator:

   ```
   mkdir -p .swiftpm/xcode/xcshareddata/xcschemes
   cp scripts/spm_test_schemes/DatabaseIntegration.xcscheme .swiftpm/xcode/xcshareddata/xcschemes/
   xcodebuild test -scheme DatabaseIntegration \
     -destination 'platform=iOS Simulator,name=iPhone 17'
   ```

   Or run `scripts/build.sh DatabaseIntegration iOS spm`, as CI does.

3. Stop the emulator with `scripts/run_database_emulator.sh stop`.

To use an emulator at another address, set `FIREBASE_DATABASE_EMULATOR_HOST`
to `host:port`. The performance tests are skipped unless
`DATABASE_RUN_PERF_TESTS` is set. With `xcodebuild`, pass these variables to
the test process with a `TEST_RUNNER_` prefix, such as
`TEST_RUNNER_FIREBASE_DATABASE_EMULATOR_HOST`.

## Writing tests

- Subclass `DatabaseTestCase`. It provides databases, references, and helpers
  that wait for events, writes, and connection changes.
- `randomNode()`, `randomNodePair()`, and `randomNodeTriple()` return
  references to a new random location from one, two, or three clients. The
  clients' databases are shared across tests, so leave them online.
  `goOffline(_:)` brings the database back online when the test ends.
- `makeDatabase(persistence:url:configure:)` returns a database of its own,
  which is deleted when the test ends. Use it for tests that change settings
  or connection state.
- `TestDevice` simulates an app with persistence that restarts.
- The SDK rejects invalid arguments by raising Objective-C exceptions, which
  Swift can't catch. Use `assertThrowsException` and `assertNoException`.
- `DatabaseIntegrationSupport` (in `../SwiftSupport`) is an Objective-C target
  with hooks into SDK internals. Prefer the public API, and add a hook only
  when a test checks behavior that the public API can't observe. Import new
  headers in its umbrella header, `Public/DatabaseIntegrationSupport.h`.
- Wait for the server to acknowledge a write before reading it from another
  client, and don't assume that writes from two clients reach the server in a
  particular order. Most of the flakiness in the Objective-C tests came from
  those two assumptions.
