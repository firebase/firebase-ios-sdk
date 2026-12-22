# Firebase SQL integration tests

These tests run the SDK against a real Firebase SQL service, as the `CloudSqlEndToEndTest` of the
Android SDK does. SQL Connect has no emulator yet.

They use the service, the project, and the tables of the Android tests: the tables and functions
of `firebase-sql/src/androidTest/sql/e2e_schema.sql` in firebase-android-sdk. The tests never
change the schema; a change to it belongs in that file, which both SDKs use.

## Running the tests locally

1. **Get the plist:** the `GoogleService-Info.plist` of an iOS app in the project of the service,
   with the ID and the location of the service added:

   ```bash
   plutil -insert FIREBASE_SQL_SERVICE_ID -string '<service ID>' GoogleService-Info.plist
   plutil -insert FIREBASE_SQL_LOCATION -string '<location>' GoogleService-Info.plist
   ```

   Googlers can decrypt the copy of CI instead; code search `firebase/ios/Secrets` for the
   passphrase:

   ```bash
   scripts/decrypt_gha_secret.sh scripts/gha-encrypted/FirebaseSQL/GoogleService-Info.plist.gpg \
     FirebaseSQL/Tests/Integration/Resources/GoogleService-Info.plist '<passphrase>'
   ```

2. **Overwrite the placeholder, and keep git from committing it:**

   ```bash
   cp GoogleService-Info.plist FirebaseSQL/Tests/Integration/Resources/
   git update-index --skip-worktree FirebaseSQL/Tests/Integration/Resources/GoogleService-Info.plist
   ```

3. **Run the tests,** with Xcode 26.2 or later:

   ```bash
   scripts/setup_spm_tests.sh
   scripts/build.sh FirebaseSQLIntegration iOS spm
   ```

   Or run the `FirebaseSQLIntegration` scheme in Xcode after `scripts/setup_spm_tests.sh`. That
   script changes `Package.swift`; don't commit the change.

While the plist is the placeholder, every test skips. With the environment variable
`FIREBASE_SQL_REQUIRE_LIVE_TESTS=1` (`TEST_RUNNER_FIREBASE_SQL_REQUIRE_LIVE_TESTS=1` for
`xcodebuild`), they fail instead, as on CI.

To get the placeholder back:

```bash
git update-index --no-skip-worktree FirebaseSQL/Tests/Integration/Resources/GoogleService-Info.plist
git checkout FirebaseSQL/Tests/Integration/Resources/GoogleService-Info.plist
```

## On CI

The `spm-integration-live` job of `.github/workflows/sdk.sql.yml` decrypts
`scripts/gha-encrypted/FirebaseSQL/GoogleService-Info.plist.gpg` over the placeholder with the
`GHASecretsGPGPassphrase1` secret, and runs the tests on an iOS simulator. It runs every night, on
the pull requests from branches of this repository that change Firebase SQL, and by hand. Pull
requests from forks can't read the secret, so they skip the job.

## Writing a test

- **Keep the values private.** The project ID, the project number, the app ID, the ID of the
  service, and its location never go in the code or in the output: the logs of CI are public.
  Send requests with `executeOrFail()` or `executeAndGetError()`, which mask the private values in
  the errors, and pass any other error through `LiveService.masking(_:)` before printing it.
- **Generate every ID with `generateID()`.** `tearDown()` deletes the rows with these IDs. They are
  above 2⁴⁰, and the IDs of the Android tests are below 2³¹, so the two never write the same row,
  even when they run at the same time. An ID also tells when its run started, so that each run
  first deletes the rows that runs started more than an hour ago left behind, for example when CI
  cancelled them before `tearDown()`. For a row that is never inserted, use an ID from
  `generateID()` too, rather than a constant such as `-1`.
- **Filter by the IDs of the test,** as `idsMatching(_:_:)` and `namesMatching(_:_:)` do, since
  other runs write to the same tables.
