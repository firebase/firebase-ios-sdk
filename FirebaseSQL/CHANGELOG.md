# Unreleased
- [feature] Initial release of Firebase SQL through Swift Package Manager.
  Read and write data in Cloud SQL for PostgreSQL through the PostgREST API.
  Requests include the app's Firebase Authentication and Firebase App Check
  tokens when available. Service configuration rejects blank identifiers and
  defaults to port 443 for HTTPS or 80 for HTTP.

- [fixed] Fixed `FirebaseSQLError.details` to return `nil` instead of HTTP
  status text when the server provides no error details.
