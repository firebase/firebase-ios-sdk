# Firebase SQL Swift SDK

The Firebase SQL SDK (`FirebaseSQL`) lets an Apple app read and write the Cloud SQL for
PostgreSQL database of a Firebase SQL service through its
[PostgREST](https://docs.postgrest.org/en/stable/) API, with a fluent Swift API. Each request
carries the Firebase Authentication and Firebase App Check tokens of the app.

This README is for contributors who build and test the SDK. To write app code with the SDK, read
the documentation comments of `SQL`, `QueryBuilder`, `FilterBuilder`, and `TransformBuilder`.

## Layout

- `Sources/`: the public API: `SQL` (the entry point), `ServiceConfig`, the builders,
  `OperationResult`, `FirebaseSQLError`, `FilterValue`, `FetchOptions`, and the option types.
- `Sources/Internal/`:
  - `RequestState`: everything that the builders add to a request, and the query string and the
    headers that it produces.
  - `RequestExecutor`: the headers of the instance, the tokens, the telemetry headers, the
    retries, the refresh of rejected tokens, the checks of the response, and the termination.
  - `HTTPTransport`, `TokenProvider`, `ResponseErrorParser`, `PostgrestSyntax`, `SQLJSONCoding`,
    and `HTTPHeaders`.
- `Tests/Unit/`: unit tests, which inject a fake `HTTPTransport` and fake Auth and App Check
  interops through the internal initializer of `SQL`.

## Conventions

- The builders are immutable `Sendable` structs: each call returns a new builder, and nothing is
  sent before `execute()`. A call with an argument that the SDK rejects doesn't throw; it records
  the error, which `execute()` throws without sending the request.
- The option types (`CountOption`, `ReturningOption`, `TextSearchType`, `ExplainFormat`,
  `FilterOperator`, and `FirebaseSQLErrorCategory`) are structs with static constants, not enums,
  so that minor versions can add constants.
- Local query caching is planned for a follow-up release.

## Building and testing

Run `./scripts/setup_spm_tests.sh` once, then open `Package.swift` in Xcode and run the
`FirebaseSQLUnit` scheme, or run:

```
./scripts/build.sh FirebaseSQLUnit iOS spm
```

## Code formatting

```
./scripts/style.sh FirebaseSQL/
```
