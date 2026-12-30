# Swift type generation (`typegen`)

This directory contains the OpenAPI 3.1.0 upgrade and Swift code generation
pipeline used to generate the data models in
`GeminiLanguageModel/Sources/_GeminiGenerateContentWire`:

| Directory | Contents |
| :--- | :--- |
| `Shared/` | Generated types used by more than one RPC surface (e.g. `Shared.Content`, `Shared.Part`, `Shared.GenerationConfig`). |
| `GenerateContent/` | Generated types used only by `GenerateContent`, `StreamGenerateContent`, and `CountTokens` (e.g. `GenerateContent.Request`). |
| `TemplateGenerateContent/` | Generated types used only by the `TemplateGenerateContent` RPCs (e.g. `TemplateGenerateContent.Request`). |
| `BidiGenerateContent/` | Generated types used only by `BidiGenerateContent` (e.g. `BidiGenerateContent.ClientMessage`, `BidiGenerateContent.ServerMessage`). |
| `Core/` | Hand-written cross-API support primitives: `Buildable`, `Core.WireBackend` (plus `CodingUserInfoKey.geminiWireBackend`), `TimeSpan` (for `format: google-duration` properties), and `GoogleCloudAPIError` at the top level, plus `Core.JSONValue` and `Core.JSONObject` in the `Core` namespace (because `FirebaseAILogic` declares public types with the same names). |
| `Manual/` | Hand-written GenerateContent-specific overrides implementing `manualOverrideSchemas` (`Shared.ResponseFormatConfig` and `Shared.Schema`) and backend-specific helpers (`GenerateContent.CountTokensRequest.init(request:for:)`). |

Each generated directory is also a Swift namespace (for example,
`Shared.Content` and `GenerateContent.Request`), and file names are prefixed
with it (for example, `Shared/Shared+Content.swift`, `Core/Core+JSONValue.swift`,
and `Manual/Manual+ResponseFormatConfig.swift`) so they stay unique in flat
build systems such as CocoaPods (for example, alongside `FirebaseAI`'s
`JSONValue.swift`). All types are `@_spi(GeminiWireTypes) public`; import them
with `@_spi(GeminiWireTypes) import _GeminiGenerateContentWire`. The generator
never writes to or prunes `Core/` or `Manual/`.

---

## Architecture and code generation workflow

```mermaid
graph TD
    A["firebasevertexai_public_openapi3_0_v1beta.json"] -->|Upgraded by| B("upgrade_spec.py")
    E["firebasevertexai-overrides.yaml"] -->|Merged by| B
    B -->|Produces| F["firebasevertexai-openapi.yaml"]
    F -->|Parsed by| C("generate_types.py")
    E -->|Configures| C
    D["Jinja2 Swift Templates"] -->|Rendered by| C
    C -->|Generates Swift Models| G["Sources/_GeminiGenerateContentWire/{Shared,GenerateContent,TemplateGenerateContent,BidiGenerateContent}"]
```

## Setup

From `GeminiLanguageModel/scripts/typegen`:

```bash
python3 -m venv .venv
source .venv/bin/activate
pip install -r requirements.txt
```

---

## 1. Upgrading the specification (`upgrade_spec.py`)

Before generating types, convert the checked-in OpenAPI 3.0 Discovery
specification to OpenAPI 3.1.0 and apply manual overrides:

```bash
python upgrade_spec.py
```

By default, `upgrade_spec.py` loads the checked-in
`discovery_documents/firebasevertexai_public_openapi3_0_v1beta.json` without
making any network requests, normalizes schema references and enum metadata
extensions, extracts shared standalone enums (such as `HarmCategory`,
`Modality`, and `DataType`), infers required fields, merges manual overrides
from `firebasevertexai-overrides.yaml`, and writes
`discovery_documents/firebasevertexai-openapi.yaml` (gitignored).

Pass `--input-file` to convert an alternate local OpenAPI 3.0 or Google
Discovery Document JSON file. For **upstream comparison only**, pass `--fetch`
to download and convert the latest live Google REST Discovery Document (saved to
the gitignored `discovery_documents/firebasevertexai_discovery_v1beta.json`; the
script refuses to overwrite the checked-in OpenAPI 3.0 spec):

```bash
python upgrade_spec.py --fetch
```

Do not commit Swift models regenerated with `--fetch`: the live REST Discovery
Document formats doc descriptions differently and omits some OpenAPI 3.0
metadata (such as `BidiGenerateContent` descriptions and `google-duration`
formats). See [discovery_documents/README.md](discovery_documents/README.md) for
details on the checked-in OpenAPI 3.0 spec.

---

## 2. Generating Swift types (`generate_types.py`)

Use [generate_types.py](generate_types.py) to parse the upgraded OpenAPI 3.1.0
specification and write Swift types directly into the directories under
`GeminiLanguageModel/Sources/_GeminiGenerateContentWire`:

```bash
python generate_types.py
```

### Command-line arguments reference

| Argument | Default | Description |
| :--- | :--- | :--- |
| `--openapi-spec` | `discovery_documents/firebasevertexai-openapi.yaml` | Upgraded spec YAML path. |
| `--overrides-file` | `discovery_documents/firebasevertexai-overrides.yaml` | YAML overrides file path. |
| `--output-dir` | `../../Sources/_GeminiGenerateContentWire` | Output directory (the layout root when `generatorConfig.output` is set). |
| `--roots` | `generatorConfig.output` surface roots, else `["GenerateContentRequest", ...]` | Roots to resolve (cannot be combined with `generatorConfig.output`). |
| `--access-level` | `package` | Swift access control: `public`, `package`, or `internal`. |
| `--strip-prefix` | all `generatorConfig.backends` | Backend prefixes to strip and merge (pass with no values to disable). |
| `--namespace` | `""` | Swift root namespace. |
| `--shared-models-target` | `""` | Shared models target. |
| `--templates-dir` | `templates` | Jinja2 templates folder. |
| `--doc-wrap-width` | `100` | Maximum column width for DocC comments. |
| `--verbose` | `false` | Enable verbose output. |

The overrides file is required: the generator exits with an error if it is
missing, rather than generating a much smaller type set and pruning existing
output. Each `--strip-prefix` value must be listed in
`generatorConfig.backends`. If no backends are configured, the generator exits
with an error unless `--strip-prefix` is passed with no values. Backends are
always merged Developer API (`gl-developer`) first, regardless of argument or
config order.

### Multi-directory output layout (`generatorConfig.output`)

`generatorConfig.output` partitions generated types by the RPC surfaces that use
them (see `firebasevertexai-overrides.yaml` for the configured surfaces):

```yaml
generatorConfig:
  output:
    sharedDirectory: Shared
    surfaces:
      - name: GenerateContent
        roots: [GenerateContentRequest, GenerateContentResponse]
      - name: TemplateGenerateContent
        roots: [TemplateGenerateContentRequest]
      - name: BidiGenerateContent
        roots: [BidiGenerateContentClientMessage, BidiGenerateContentServerMessage]
```

Placement runs on the unpruned OpenAPI schema graph across all configured
surfaces (including surfaces with `generate: false`), so pruning unused
properties or enabling deferred surfaces never moves surviving files. A schema
reachable from exactly one surface's roots is written to
`<output-dir>/<surface name>/`
(when `generate` is `true`); a schema reachable from several surfaces is
written to `<output-dir>/<sharedDirectory>/`. Nested types stay with their
enclosing type, and each file name is prefixed with its directory name (dropping
a redundant leading directory prefix, e.g. `GenerateContent/GenerateContent+Request.swift`).
Stale files are pruned only from generated directories, so sibling directories
such as `Core/` and `Manual/` are never touched. Without an `output` block, all
types are written directly to `--output-dir` without file name prefixes.

#### Namespaces (`output.namespaces`)

With `namespaces: true`, each output directory is also a Swift namespace: a
caseless enum declared in a generated `<directory>/<directory>.swift` file.
Every generated type is nested in its directory's namespace, and references to
it are fully qualified (for example, `Shared.Content`). A leading directory name
is dropped from type names when the rest starts with an uppercase letter, so
`GenerateContentRequest` becomes `GenerateContent.Request` (in
`GenerateContent/GenerateContent+Request.swift`). Two schemas that would get the
same name are an error. `backendFieldAliases`, `excludedProperties`,
`nestedTypeRenames`, `oneOfs`, `propertyTypeOverrides`, and `typeOverrides`
stay keyed by the unqualified schema names.
`manualOverrideSchemas` are not automatically qualified; qualify them explicitly
in `renameMappings` or `typeOverrides` if they are nested in a namespace (for
example, `Shared.ResponseFormatConfig`). `--namespace` can't be combined with
`namespaces: true`.

### Access control and JSON types

| Key | Default | Description |
| :--- | :--- | :--- |
| `generatorConfig.spiGroup` | none | When set, generated declarations are `public`, and top-level declarations (namespace enums, or types without a namespace) are marked `@_spi(<group>)`. Nested types inherit the SPI group (when combined with `--namespace`, the hand-written root namespace enum must also be marked `@_spi(<group>)`). Overrides `--access-level`. |
| `generatorConfig.jsonValueType` | `JSONValue` | Swift type for arbitrary JSON values (e.g. `Core.JSONValue`). |
| `generatorConfig.jsonObjectType` | `JSONObject` (or `[String: <jsonValueType>]`) | Swift type for JSON objects (maps of `jsonValueType`). |

### Code layout

`generate_types.py` is a thin entry point. The implementation lives in the
[`swift_typegen`](swift_typegen) package:

| Module | Responsibility |
| :--- | :--- |
| `cli.py` | Argument parsing; builds `PipelineOptions`. |
| `pipeline.py` | Orchestration: load → per-backend preprocess → merge → cycle check → process → write. |
| `config.py` | `GeneratorConfig`, loaded from the overrides YAML `generatorConfig` block (including `backends` prefixes/tags and `preservedFiles`). |
| `merge.py` | Backend prefix stripping, schema renaming, and cross-backend schema merging. |
| `graph.py` | `$ref` traversal, reachability from roots, and cycle detection. |
| `processor.py` | `SchemaProcessor`: OpenAPI schemas → `SwiftType` models. |
| `models.py` | `SwiftType`, `SwiftProperty`, `SwiftEnumCase`. |
| `naming.py` | Swift identifier casing, acronyms, and keyword escaping. |
| `docc.py` | DocC comment extraction, cleanup, and wrapping. |
| `render.py` | Jinja2 rendering to `(filename, source)` with no file I/O. |
| `output.py` | Writing files, `swift-format` / `swift format`, and pruning stale outputs. |

---

## 3. Running unit tests

From `GeminiLanguageModel/scripts/typegen/`:

```bash
python -m unittest discover -s tests -t .
```

Or from anywhere in the repository:

```bash
python -m unittest discover \
  -s GeminiLanguageModel/scripts/typegen/tests \
  -t GeminiLanguageModel/scripts/typegen
```

---

## 4. Formatting

Python sources are formatted with [pyink](https://github.com/google/pyink)
using the settings in [pyproject.toml](pyproject.toml). From
`GeminiLanguageModel/scripts/typegen/`:

```bash
pip install pyink
pyink .
```
