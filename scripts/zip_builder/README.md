# Zip Builder

A Swift CLI tool for converting a `Package.swift` into a zip of `.xcframework` files, for binary publishing.

Funadamentally, this tool converts a `Package.swift` into an `.xcodeproj`, and then generates
`.xcframework` slices from the given Xcode Project. Those slices are then packaged into a zip.

The zip builder is fundamentally written to be a generic tool for anyone to use; Firebase specific
functionality is instead configured via a [config file](./docs/configuration.md).

## Quick start

A wrapper script is provided via [scripts/zip_builder.sh](/scripts/zip_builder.sh) for easier usage,
and should be ran from the root of the repository.

The script builds the tool and
runs it in the current directory, so the defaults (`.` as the package, `./zip_builder.jsonc` for the config file, and
`build/` as the work directory) point at the repo root.

```bash
# Plan, build, package, then verify: build/dist/Firebase and build/Firebase-$VERSION-latest.zip.
./scripts/zip_builder.sh release --version "13.0.0"
# Check a distribution (a folder or a zip), or compare two.
./scripts/zip_builder.sh verify build/dist/Firebase
./scripts/zip_builder.sh diff old/Firebase build/dist/Firebase
```

For larger repos (eg; Firebase), the first build could take a bit longer than usual; later builds only compile
frameworks that changed (see [Caching](#caching)).

## How it works

```mermaid
flowchart LR
  P["Package.swift + zip_builder.jsonc"] --> L["loadPackage"]
  L --> M["makePlan"]
  M --> C["customize"]
  C --> J["plan.json"]
  J --> B["buildXCFrameworks"]
  B --> Z["makeZip"]
  Z --> D["dist/Firebase + zip"]
  D --> V["verify"]
  D --> F["diff"]
```

1. **loadPackage** loads the package graph with SwiftPM.
2. **makePlan** maps each library target to a framework, straight from SwiftPM's data.
3. **customize** applies the config: merging and renaming frameworks, header visibility,
   platforms, build settings, the zip's folders.
4. **buildXCFrameworks** generates an `.xcodeproj` from the plan, archives it once per
   destination, and creates the `.xcframework`s. Unchanged frameworks come from the cache.
5. **makeZip** lays out the folders, adds extra files, writes `METADATA.md` and the license
   notices (`NOTICES`, from the licenses `makePlan` found; or the `notices` command writes them
   ahead of time, to check in and ship as an extra file), signs, and zips.

`verify` checks that a finished distribution links, imports and is complete; `diff` compares two,
including the contents of loose files: changed text files such as `NOTICES` come with a line
diff.

`plan.json` holds every decision: the stages after it only carry it out. To find out why the zip
looks the way it does, read the plan. The rules for _how_ the zip gets constructed are in
[docs/how-it-works.md](docs/how-it-works.md).

## Commands

| Command | Purpose |
|---|---|
| `plan` | Converts the `Package.swift` into a `plan.json` |
| `project` | Uses the `plan.json` to create an `.xcodeproj` file |
| `build` | Uses the `.xcodeproj` file to generate `.xcframework` files |
| `package` | Packages the `.xcframework` files into a `.zip` |
| `release` | Executes the full pipeline (plan->project->build->package), and then runs `verify` |
| `verify <distribution>` | Performs some quality checks on a packaged `.zip`, to avoid potentional issues |
| `diff <baseline> <candidate>` | Compares two packaged `.zip` files, and shows what has been added or removed |
| `notices` | Writes the license notices file (`zip.notices`) on its own, to standard output or `--output` |
| `carthage [<distribution>]` | Packages a finished, unsigned distribution for Carthage: one archive per folder, plus updated binary specs (see [Carthage](docs/how-it-works.md#carthage)) |

Shared options (for the 4 main stages, `release`, `notices` and `carthage`):

- `--package-path`: directory containing the `Package.swift` file (default `.`)
- `--config`: path to config file (default `<package-path>/zip_builder.jsonc`, else `zip_builder.json`)
- `--work-dir`: directory to store build artifacts (default `build`)
- `--product <name>`: only builds the given product, and its dependencies
- `--without-dependencies`: with `--product`, ships the product without its dependencies: they're
  still built into `<work-dir>/xcframeworks`, but not zipped (sets `products.withoutDependencies`)
- `--version <x.y.z>`: version to use in packaged zip, metadata, and anywhere else that needs a release version (takes precedence over `release.version`)
- `--linkage static|dynamic`: build the source based products as static or dynamic (takes precedence over `build.linkage`)
- `--platforms <list>`: the platforms to build, comma-separated, e.g. `ios` or `ios,catalyst` (takes precedence over `build.platforms`)
- `-q`/`--quiet`: only warnings and errors get logged
- `-v`/`--verbose`: include debug logs

Logs go to stderr; stdout only carries the `verify` and `diff` reports, and the `notices` text.

Stage options:

- `build`, `package` and `release`: `--cache-dir` (default
  `~/Library/Caches/zip-builder/frameworks`; `package` only uses it when it builds), and
  `--prune-cache` (afterwards, remove the cache entries this build didn't use, so a cache that's
  saved and restored doesn't keep growing).
- `package` and `release`: `--sign <identity>` (`-` for ad-hoc). Only unsigned `.xcframework`s
  are signed; vendors' signatures are kept. `release --sign` also makes `verify` require them.
- `verify`: `--require-signatures` (fail on unsigned `.xcframework`s instead of skipping them) and
  `--dependencies <dir>` (a directory of `.xcframework`s the distribution needs but doesn't ship,
  such as `<work-dir>/xcframeworks`, linked with every folder and searched for imports).
- `diff`: `--format text|markdown|json|github-comment`, `--title <markdown>` (a first line for
  `markdown` and `github-comment`; an error with the others), `--output <file>`, `--no-symbols`
  (skips the slow symbol comparison) and `--exit-code` (exits 1 on differences, after writing the
  report). `github-comment` is a PR comment: the title, then a match line, or the summary with the
  details collapsed. Changed text files get a unified diff: in full in `text`, as `diff` in
  `json`, and in a collapsed block of at most 300 lines each in the Markdown formats.
- `notices`: `--output <file>` (relative to the current directory; without it, the text goes to
  stdout). It fails when the config has no `zip.notices`, and writes the file whatever
  `zip.notices.atBuildTime` says. `--product` limits the notices to that product's frameworks.
- `carthage`: the distribution (a directory or a zip; default `<work-dir>/dist/<release.name>`),
  `--output <dir>` (default `<work-dir>/carthage`; writes `<dir>/<version>/`) and `--cache-dir`
  (for its extra build). It takes the shared options except `--product` and
  `--without-dependencies`; pass the `--linkage` and `--platforms` the distribution was built
  with. It needs the config's [`carthage`](docs/configuration.md#carthage) group, and fails on a
  signed distribution: run it before signing.

### Stage continuation

A stage recomputes the earlier stages it needs, unless you pass an earlier stage's output.

For example, you can call `project` directly with the `--plan` argument to pass in a previously
generated `plan.json` file. If you _don't_ pass in a plan, then the CLI will automatically generate
one for you.

- `--plan <path>`: path to a `plan.json` file (supported by `project`, `build`, `package` and
  `notices`).
- `--project <path>`: path to an `.xcodeproj` file (supported by `build` and `package`).
- `--xcframeworks <dir>`: directory of `.xcframework` files (supported by `package`).

## Common tasks

**Iterate on one product.** `--product` plans just that product and its dependencies, so builds
are much shorter. Use a product name from `Package.swift`.

```bash
./scripts/zip_builder.sh build --product FirebaseAuth
```

**Ship one product without its dependencies.** `--without-dependencies` zips only the frameworks
the product's own targets become; its dependencies are still built into `build/xcframeworks`, and
`release` verifies the zip against them. To check it again later, pass them to `verify`:

```bash
./scripts/zip_builder.sh release --product FirebaseAuth --without-dependencies
./scripts/zip_builder.sh verify build/dist/Firebase --dependencies build/xcframeworks
```

**Pause at the plan.** Plan, edit `build/plan.json`, then continue from it.

```bash
./scripts/zip_builder.sh plan
./scripts/zip_builder.sh build --plan build/plan.json
./scripts/zip_builder.sh package --plan build/plan.json --xcframeworks build/xcframeworks
```

**Debug a failed build.** The error lists the first `error:` lines of the failing archive and the
log's path; every `xcodebuild` writes to `<work-dir>/logs/archive-<destination>.log`. With `-v`,
every command the tool runs (`xcodebuild`, `codesign`, `ditto`, …) is logged before it runs, as a
shell command line you can copy and run yourself, including its working directory and log file.

**Open the project in Xcode.** `project` writes the full source project, with one scheme per
destination:

```bash
./scripts/zip_builder.sh project
open build/Firebase.xcodeproj
```

**See how a change affects the zip.** Release before and after the change into separate work
directories, then diff them. On pull requests, [CI does this](#CI) and comments the result.

```bash
./scripts/zip_builder.sh release --work-dir /tmp/before
# … make the change …
./scripts/zip_builder.sh release --work-dir /tmp/after
./scripts/zip_builder.sh diff /tmp/before/dist/Firebase /tmp/after/dist/Firebase
```

**Regenerate the license notices.** Firebase's zip ships the checked-in
`CoreOnly/licenses/NOTICES` (`zip.notices.atBuildTime` is `false`), which the daily
`infra.zip_builder_notices` workflow keeps current. To update it by hand, for example after
adding a dependency, write it again; it plans, but builds nothing. `diff` on two
releases shows any change to it line by line. For now, `zip.notices` reproduces the
CocoaPods-generated `CoreOnly/NOTICES` byte for byte (`cmp CoreOnly/NOTICES
CoreOnly/licenses/NOTICES`); item 24 of the
[modernization checklist](docs/modernization_checklist.md) drops that.

```bash
VERSION="$(sed -nE 's/^let firebaseVersion = "([^"]+)".*/\1/p' Package.swift)"
./scripts/zip_builder.sh notices --version "$VERSION" --output CoreOnly/licenses/NOTICES
```

**Force a clean build.** Pass a fresh cache, and delete the work directory to drop Xcode's derived
data too:

```bash
rm -rf build
./scripts/zip_builder.sh release --cache-dir "$(mktemp -d)"
```

**Build a dynamic zip.** `--linkage dynamic` (or `build.linkage`) makes every framework built from
source dynamic, except those in `frameworks.static`; prebuilt vendor binaries ship as they are.
The zip has the same name and folders as the static one, so use its own work directory. A dynamic
framework can't link a static prebuilt binary, so Firebase's dynamic zip needs
`FIREBASE_SOURCE_FIRESTORE=1`: it builds Firestore and its C++ dependencies (absl, grpc, grpcpp,
openssl_grpc, leveldb) from source as dynamic frameworks, as the legacy dynamic zip did. That adds
a long C++ build: on an M4 Max, about 5 minutes for iOS alone and 15 to 20 minutes for every
platform, when the cache doesn't have them yet. Without the variable, the build fails before
compiling anything: FirebaseFirestore would link the static FirebaseFirestoreInternal binary.

```bash
FIREBASE_SOURCE_FIRESTORE=1 \
  ./scripts/zip_builder.sh release --linkage dynamic --work-dir build-dynamic
```

**Package for Carthage.** After `release` (unsigned, static), `carthage` packages
`build/dist/Firebase` into `build/carthage/<version>/`: an archive per folder and each folder's
binary spec with the new version added. Its extra build compiles FirebaseCore and what it needs
again with `FIREBASE_BUILD_CARTHAGE=1`.

```bash
./scripts/zip_builder.sh release --version "13.0.0"
./scripts/zip_builder.sh carthage --version "13.0.0"
```

## Configuration at a glance

The config has eight groups, one per concern. Only `release.name` and `release.bundleIdPrefix` are
required.

| Group | What it controls |
|---|---|
| `release` | Name, version, bundle ID prefixes, the zip's file name |
| `products` | Which products ship, folder names, the base folder, per-product platforms, extra frameworks |
| `frameworks` | Aggregating, merging and renaming frameworks; public, private and hidden headers; per-framework platforms; dynamic frameworks |
| `build` | Platforms, deployment targets, architectures, preprocessor definitions, Swift versions, linkage, any build setting |
| `layout` | Privacy and resource bundles, `Info.plist` values |
| `zip` | Extra files, external artifacts, the generated license notices |
| `verify` | Modules the import check skips |
| `carthage` | The `carthage` command: archive URLs, binary specs, an extra build, extra files, an umbrella framework |

Every key, with its default and Firebase's reason for setting it, is in
[docs/configuration.md](docs/configuration.md). The tool also reads `zip_builder.json`, but prefer
`.jsonc`: the tool will parse both as `json5`, but editors and GitHub typically render `.jsonc` comments better.

## Caching

The framework cache holds one `.xcframework` per fingerprint: a hash of everything that goes into
the framework (sources, headers, settings, the Xcode version) and of its dependencies'
fingerprints. `build` and `release` link unchanged frameworks from it instead of compiling them.
It lives in `~/Library/Caches/zip-builder/frameworks` unless you pass `--cache-dir`. Fingerprints
don't cover the tool's own code, so after changing what the tool generates, use a fresh cache. CI
keeps one subdirectory per build of the tool, named by [`ci/tool_hash.sh`](ci/tool_hash.sh) after
only the code that shapes built frameworks, so most changes to the tool keep the cache. It builds
with `--prune-cache`, and only pushes to `main` save `infra.zip_diff`'s cache: pull requests
restore `main`'s and rebuild only what they change. See [The framework cache](docs/how-it-works.md#the-framework-cache).

## Output layout

The work directory after `release`:

```text
build/
├── plan.json                     every decision
├── build-project/                the project that's archived, and its Generated/ files
├── archives/<destination>.xcarchive
├── logs/archive-<destination>.log
├── DerivedData/<destination>/    kept between runs, so Xcode's compilation cache stays warm
├── created/                      newly built .xcframeworks, before they're cached
├── xcframeworks/                 every .xcframework, with its layout applied
├── downloads/                    external artifacts, when the config has any
├── dist/Firebase/                the distribution: README.md, METADATA.md, NOTICES, one folder per product
└── Firebase-<version>-latest.zip
```

`project` adds `Firebase.xcodeproj` and `Generated/`. `archives/`, `created/` and `xcframeworks/`
are recreated by every build, so a build with nothing to compile leaves no archives.

`carthage` adds `carthage-build/` (its extra build's work directory, with the same layout, and
`dist/Firebase/`, the copy it changes) and `carthage/<version>/` (one `<folder>-<hash>.zip` and
one `<folder>Binary.json` per folder).

## CI

- [`.github/workflows/infra.zip_builder.yml`](/.github/workflows/infra.zip_builder.yml): runs the tests, including the end-to-end build of the
  fixture package.
- [`.github/workflows/infra.zip_diff.yml`](/.github/workflows/infra.zip_diff.yml): for pull requests that change the zip builder (its
  sources, CI scripts or `zip_builder.jsonc`), builds the zip from the base and merge commits, and
  comments their `diff` on the pull request. Its steps are in
  [`ci/zip_diff.sh`](ci/zip_diff.sh): each zip is built with its own commit's version, and the
  `diff` step writes the comment with `--format github-comment`, which the
  [`pr_comment`](/.github/actions/pr_comment) action posts.
- [`.github/workflows/infra.zip_quickstart.yml`](/.github/workflows/infra.zip_quickstart.yml): builds the zip and runs the quickstart samples
  against it.
- [`.github/workflows/infra.zip_builder_notices.yml`](/.github/workflows/infra.zip_builder_notices.yml):
  daily, regenerates `CoreOnly/licenses/NOTICES` with `notices`, and opens a pull request when
  it changed.
- [`.github/workflows/release.zip_builder.yml`](/.github/workflows/release.zip_builder.yml): builds the
  release zip and, for the static linkage, its Carthage distribution, alongside
  [`release.zip.yml`](/.github/workflows/release.zip.yml), which builds both with the
  CocoaPods-based builder in `ReleaseTooling/`. See [Release zip](#release-zip).

### Release zip

Until the new zip replaces the CocoaPods one, a release builds both:

1. Run `release.zip.yml` from the release branch, as before. Its artifact is
   `Firebase-release-zip-zip`.
2. Run `release.zip_builder.yml` from the same branch (**Actions → release.zip_builder → Run
   workflow**). Pass step 1's run ID as `compare_run_id` to get the diff between the two zips in the
   job summary. Its artifact is `Firebase-release-zip-builder` (`linkage: dynamic` gives
   `Firebase-release-zip-builder-dynamic`).

The zip is built from the branch's `Package.swift`, with `--version` from its `firebaseVersion`.
Two checkboxes set the package's environment, and a third enables the framework cache:
- **Use the prebuilt Firestore binary** (off by default; ignored for `dynamic`). Firestore is
  otherwise built from source (`FIREBASE_SOURCE_FIRESTORE`), with absl, gRPC and BoringSSL, which
  adds their C++ build. Package.swift's prebuilt FirebaseFirestoreInternal is the one published for
  the previous release, so with it the zip ships that release's Firestore core.
- **Use latest AppCheck** (on by default) sets `FIREBASECI_USE_LATEST_GOOGLEAPPMEASUREMENT`, so
  app-check and GoogleAppMeasurement resolve from their `main` branches: their SwiftPM tags for a
  release are published after it's built. Check that their `main` matches the release's versions.
  A branch has no version, so their frameworks are labelled with the release version, and `plan`
  warns.
- **Use Cache** (off by default). Off, every framework is compiled by that run, from an empty cache
  directory. On, the run restores the newest cache saved by an earlier run of the same release
  (same version, linkage and Firestore build), else the newest one the zip CI workflows saved on
  `main` (`infra.zip_diff.yml`'s for static, `infra.zip_quickstart.yml`'s dynamic one for
  dynamic), and saves its own when it's done, even if the build failed. Caches are scoped to the
  ref a run is dispatched on, so dispatch each run of a release on its release branch, not on a
  tag, to share them. Fingerprints include the version, so `main`'s cache only helps until `main`
  is bumped to the next version, and it never has the static source build of Firestore and its C++
  dependencies; a release's second and later runs reuse everything that didn't change. Leave it off
  for the build that ships, so every binary comes from that run.

`release` runs `verify` before uploading. Like `release.zip.yml`'s artifact, it isn't signed: the release process signs it.
The static run then runs `carthage` on the same work directory and version, and uploads
`<work-dir>/carthage` (`<version>/`: the archives and the updated binary specs) as
`Firebase-release-zip-builder-carthage`; its extra build uses the same cache directory, so without
**Use Cache** it's compiled by that run too. `release.zip.yml` still builds the Carthage distribution with the
legacy tool as well. `plan.json` and the build logs, the extra build's included, are uploaded as a
`-logs` artifact. Its `NOTICES` is the branch's checked-in `CoreOnly/licenses/NOTICES`, not
generated by the run: if the daily notices pull request hasn't landed on the branch,
[regenerate it](#common-tasks) there first.

Direct dependencies are pinned to exact commits in `Package.swift`, `Package.resolved` (committed)
pins the transitive ones, and both CI and `scripts/zip_builder.sh` build with
`--force-resolved-versions`.

## Development

```bash
swift build --package-path scripts/zip_builder --build-tests --force-resolved-versions
swift test --package-path scripts/zip_builder --force-resolved-versions
# Also builds the fixture package end to end with xcodebuild (slower).
ZIP_BUILDER_E2E=1 swift test --package-path scripts/zip_builder --force-resolved-versions
mint run swiftformat scripts/zip_builder/Sources scripts/zip_builder/Tests
# Formats and lints everything you changed, as the repo's pre-commit step does.
.agents/skills/style_and_commit/scripts/pre_commit.sh
```

Before changing the tool, read [docs/how-it-works.md](docs/how-it-works.md) for the rules and
[AGENTS.md](AGENTS.md) for the source map, invariants and conventions.
