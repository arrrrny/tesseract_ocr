Before Tesseract can recognize a single glyph, it must be pointed at a directory of `.traineddata` files that actually exists, actually holds the requested languages, and actually carries bytes. This page documents the **Dart-side preflight layer** that guarantees those three conditions *before* the request ever crosses the method channel — the asset-bundle copy path, the caller-supplied directory resolver, the isolate-level memoization that keeps the copy cheap, and the taxonomy of actionable `PlatformException`s that replace the native engine's opaque `TESSDATA_NOT_FOUND`. The guiding principle is stated at the top of the asset module: a tessdata directory that is missing a declared file, or holds a truncated one, makes Tesseract initialize on nothing and return garbage while the path still looks valid — the device-only symptom of issue #52. Every failure in this layer is therefore treated as a build/packaging mistake the app author can fix, and each one fails loudly with a remediation recipe rather than a raw "Unable to load asset".

Sources: [tessdata_assets.dart](lib/src/tessdata_assets.dart#L5-L13), [tesseract_ocr.dart](lib/tesseract_ocr.dart#L31-L42)

## The Two Resolution Paths and the Platform Split

Resolution is not one algorithm but a **conditional dispatch** over two inputs: whether the caller supplied `OCRConfig.tessDataPath`, and whether the runtime is Web. The `io_helper` library is a conditional export that selects a real filesystem implementation on native platforms (`dart.library.io`) and a pass-through stub on Web, so the same call site in `_recognize` resolves correctly everywhere without a `kIsWeb` branch scattered through the logic.

```mermaid
flowchart TD
    A["_recognize() with OCRConfig"] --> B{"engine == vision?"}
    B -- yes --> Z["tessDataPath = null<br/>(no tessdata needed)"]
    B -- no --> C{"tessDataPath supplied?"}
    C -- "yes (override)" --> D{"_isWeb?"}
    D -- yes --> E["pass override through untouched<br/>(langPath for Tesseract.js)"]
    D -- no --> F["resolveTessDataDirectory()<br/>preflight the device directory"]
    C -- "no (default)" --> G{"_isWeb?"}
    G -- yes --> H["tessDataPath = null<br/>(worker uses default asset path)"]
    G -- no --> I["loadTessDataToAppDocuments()<br/>copy bundle → app documents"]
    F --> J["args['tessData'] → MethodChannel"]
    E --> J
    I --> J
    H --> J
    Z --> J
```

The dispatch lives entirely inside `_recognize`, which is the single recognition path shared by `extractText`, `extractHocr`, and `extractTextFromBytes`. When no override is present on a native platform, the plugin copies the bundled tessdata set into the app's documents directory and returns that path; when an override *is* present, the override replaces the asset copy entirely and is validated in place. On Web there is no filesystem to validate, so the override travels untouched as the `langPath` the Tesseract.js worker fetches from, and the default case leaves `tessData` null for the worker to resolve.

Sources: [tesseract_ocr.dart](lib/tesseract_ocr.dart#L104-L179), [io_helper.dart](lib/src/io_helper.dart#L1-L2), [io_helper_stub.dart](lib/src/io_helper_stub.dart#L10-L17)

The following table summarizes which resolver runs per platform and input combination. Note that the Vision engine short-circuits the entire block — it consumes no tessdata at all.

| Platform | No `tessDataPath` (default) | `tessDataPath` supplied (override) | Vision engine |
|---|---|---|---|
| iOS / macOS / Android / Linux / Windows | `loadTessDataToAppDocuments` → copy bundle to documents | `resolveTessDataDirectory` → validate device dir | `tessData = null` |
| Web | `tessData = null` (worker default asset path) | override passed through as `langPath` | `UnsupportedError` (no Vision on Web) |

Sources: [tesseract_ocr.dart](lib/tesseract_ocr.dart#L141-L163), [io_helper_stub.dart](lib/src/io_helper_stub.dart#L3-L17)

## Asset Bundle Preflight: Config Parsing and File-Name Validation

The bundle path begins with `tessdata_config.json`, a tiny manifest whose `files` array declares every traineddata the app ships. `TessDataAssets.parseFileNames` is the gatekeeper: it decodes the JSON, asserts the top-level value is an object, asserts `files` is a non-empty list, and then validates each entry through `_validateFileName`. The file-name validator is a **path-traversal guard** — it rejects empty names, `.`, anything containing `..`, `/`, or `\` — so a manifest can never direct the copy to read or write outside the tessdata directory. A non-string entry (e.g. `123`) is rejected with the offending value echoed into the message.

```mermaid
flowchart LR
    A["rootBundle.loadString(config)"] --> B{"valid JSON?"}
    B -- no --> E1["invalidConfigCode"]
    B -- yes --> C{"is Map?"}
    C -- no --> E1
    C -- yes --> D{"files is non-empty List?"}
    D -- no --> E1
    D -- yes --> F["per entry: _validateFileName"]
    F --> G{"flat name?<br/>no .. / \\ . empty"}
    G -- no --> E1
    G -- yes --> H["List<String> fileNames"]
```

Every branch that fails throws a `PlatformException` with code `tessdata-config-invalid` (`invalidConfigCode`), and the message always names the config asset and shows the exact `pubspec.yaml` `assets:` stanza plus a sample `{"files": ["eng.traineddata"]}` — the fix is embedded in the error. The example bundle demonstrates the expected on-disk layout: a `tessdata_config.json` at the asset root and a sibling `tessdata/` directory holding the declared files.

Sources: [tessdata_assets.dart](lib/src/tessdata_assets.dart#L103-L141), [tessdata_assets.dart](lib/src/tessdata_assets.dart#L196-L238), [tessdata_config.json](example/assets/tessdata_config.json#L1-L9)

## Byte-Level Validation and the Copy Decision

Once the manifest is parsed, `_resolveTessData` reads each declared file's bytes from the bundle via `_loadAssetBytes`, which calls `rootBundle.load` (the binary read) and then `validateAssetBytes`. A zero-length read throws `tessdata-asset-invalid` (`invalidAssetCode`) — the asset-path analogue of the truncated-download refusal on the device path. The error-detail discrimination in `_loadAssetBytes` is subtle and deliberate: a `FlutterError` whose diagnostics contain "Unable to load" is reported as *not carried by the bundle*, while any other failure (a decode error, an out-of-memory read, a bundle from the wrong build) is reported as *could not be read* — because a crash report's first sentence should not claim a missing asset for every failure mode.

The copy itself is governed by `TessDataAssets.needsCopy`, a pure function with two regimes. When the asset bytes are in hand (`assetBytes` is a `Uint8List`), the decision is a **full byte comparison**: absent destination, length mismatch, or any differing byte triggers a rewrite — which means a same-length file from an older build is refreshed, something a length-only test could never detect. When the bytes are not yet loaded (`knownLength` path), the decision degrades to a plain length comparison against the destination, which an earlier run that died mid-write (or wrote an empty placeholder) cannot defeat.

| `assetBytes` | `destinationBytes` | Result | Rationale |
|---|---|---|---|
| `Uint8List` | `null` | copy | destination absent |
| `Uint8List` | different length | copy | truncated or stale |
| `Uint8List` | same length, differing byte | copy | same-length older build |
| `Uint8List` | identical | skip | already correct |
| `null` (knownLength) | `null` | copy | destination absent |
| `null` (knownLength) | length ≠ knownLength | copy | size mismatch |
| `null` (knownLength) | length == knownLength | skip | length-only match |

Sources: [tessdata_assets.dart](lib/src/tessdata_assets.dart#L143-L194), [io_helper_io.dart](lib/src/io_helper_io.dart#L208-L231)

## Isolate Memoization and Mid-Session Repair

Asset bytes are immutable for the life of a process, but `CachingAssetBundle` caches `loadString` and **not** `load` — the binary read. Without a cache, every `extractText` call would re-read and re-decompress each declared `.traineddata` (≈4 MB for `eng`, ≈10 MB for `osd`, tens of MB for a multi-language set) on the UI isolate, per page of a scan loop. The `_ResolvedTessData` holder memoizes both the declared file names (in config order) and the bytes read for each, and `_resolveTessData` returns the cached instance whenever the freshly parsed `fileNames` still match. A `@visibleForTesting` `debugResetTessDataCache` lets a test start from a cold isolate.

Crucially, memoization does **not** freeze the copy decision. `loadTessDataToAppDocuments` re-checks `needsCopy` against the cached bytes on *every* call using the destination's actual bytes — never `exists()`/`existsSync()` — so a `.traineddata` deleted or damaged mid-session is still repaired. The test suite pins both halves of this contract: the asset is read exactly once across repeated calls, yet a file deleted or truncated after the first copy is restored to the correct bytes on the next call.

Sources: [io_helper_io.dart](lib/src/io_helper_io.dart#L104-L194), [tessdata_asset_loading_test.dart](test/tessdata_asset_loading_test.dart#L229-L281)

## Caller-Supplied Directory Resolution

When a download-on-demand flow points recognition at a directory already on the device, `resolveTessDataDirectory` validates it instead of the bundle. The directory comes in either layout — the `.traineddata` files sit directly in it, or it is a parent carrying the `tessdata/` subdirectory the asset copy produces — and both resolve to the directory that actually holds the files. The resolver computes the wanted set from the language string (`eng+deu` → `eng.traineddata`, `deu.traineddata`), then probes each candidate layout in turn.

```mermaid
flowchart TD
    A["resolveTessDataDirectory(path, language)"] --> B["wanted = languageParts → .traineddata names"]
    B --> C{"path trimmed non-empty?"}
    C -- no --> F["pathException (missing wanted)"]
    C -- yes --> D["for candidate in [path, path/tessdata]"]
    D --> E["_trainedDataFiles(candidate)"]
    E --> F1{"returns null?"}
    F1 -- yes --> D
    F1 -- no --> G{"all wanted present?"}
    G -- no --> D
    G -- yes --> H{"any present with 0 bytes?"}
    H -- yes --> I["collect emptyFiles, continue"]
    H -- no --> J["return candidate"]
    I --> D
    D --> K{"emptyFiles non-empty?"}
    K -- yes --> L["emptyFilesException"]
    K -- no --> F
```

The directory lister `_trainedDataFiles` is engineered around a single design rule: a missing directory and a directory without the file are the same actionable outcome, so a `null` return means "no such directory" and is never raised as an error. Entries are judged by what they *point at*, not how they list — the listing uses `followLinks: false` so a broken symlink is one skipped entry rather than a fatal error, while `FileStat.stat` resolves a valid symlink to the file it targets, so an extracted pack that uses symlinks still counts as present. A path that is a file, a blank path, or a directory that does not exist all collapse to the same `tessdata-path-invalid` rejection.

Sources: [io_helper_io.dart](lib/src/io_helper_io.dart#L11-L102), [tessdata_path_test.dart](test/tessdata_path_test.dart#L47-L193)

The **empty-vs-missing distinction** is the resolver's most important nuance. A truncated download sits under its own file name, so the actionable answer is "empty, re-download", not "missing, declare an asset". The resolver accumulates zero-byte files across both candidate layouts and, if any were seen, throws `emptyFilesException` (delete and re-fetch) rather than `pathException` (the file is absent). A good copy in the `tessdata/` subdirectory is still preferred over an empty direct-layout file, because the completeness-and-emptiness check runs per candidate and returns the first fully-populated one.

Sources: [io_helper_io.dart](lib/src/io_helper_io.dart#L35-L67), [tessdata_assets.dart](lib/src/tessdata_assets.dart#L81-L101), [tessdata_path_test.dart](test/tessdata_path_test.dart#L195-L234)

## Error Taxonomy: Three Codes, Three Remediation Recipes

All preflight failures surface as `PlatformException` with one of three codes, each mapped to a distinct root cause and a distinct fix. The codes are intentionally disjoint so a caller (and a crash report) can route the failure correctly: a bundle problem is fixed in `pubspec.yaml`, a device-directory problem is fixed by placing files on the device.

| Code | Constant | Raised when | Actionable fix embedded in message |
|---|---|---|---|
| `tessdata-config-invalid` | `invalidConfigCode` | config absent, not JSON, not an object, `files` not a non-empty list, or an invalid/escaping file name | declare config + files under `flutter: assets:`; show sample manifest |
| `tessdata-asset-invalid` | `invalidAssetCode` | a declared `.traineddata` is absent from the bundle, unreadable, or 0 bytes | declare every traineddata under `assets:`; rebuild with `flutter clean && flutter pub get` |
| `tessdata-path-invalid` | `invalidPathCode` | a caller-supplied directory holds no traineddata for the language, or holds a 0-byte one | download the missing/again files into the directory (or its `tessdata/` subdir), or drop the override |

Sources: [tessdata_assets.dart](lib/src/tessdata_assets.dart#L16-L34), [tessdata_assets.dart](lib/src/tessdata_assets.dart#L57-L101), [tessdata_assets.dart](lib/src/tessdata_assets.dart#L212-L238)

Beyond the tessdata codes, the recognition entry points raise two guard exceptions that are *not* tessdata failures but share the fail-early philosophy: an empty `imagePath`/`bytes` raises `ArgumentError.value`, and an hOCR request against `OCREngine.vision` raises `UnsupportedError`. The OSD path adds `OSD_NO_RESULT` when the native detector returns nothing. These are documented here only to complete the preflight picture; engine selection itself is covered in [Recognition Pipeline and Engine Selection](2-recognition-pipeline-and-engine-selection-tesseractocr-and-ocrconfig).

Sources: [tesseract_ocr.dart](lib/tesseract_ocr.dart#L61-L71), [tesseract_ocr.dart](lib/tesseract_ocr.dart#L112-L117), [tesseract_ocr.dart](lib/tesseract_ocr.dart#L260-L265)

## Why Fail-Loud Beats Fail-Silent

The architectural thesis of this layer is that **silent degradation is the enemy**. A native `TESSDATA_NOT_FOUND` sends the caller back to declaring Flutter assets — which is exactly the step the download-on-demand flow exists to skip — and a silently-empty tessdata directory produces garbage text while the path still looks valid. By validating the manifest, the bytes, and the device directory *before* the channel call, the plugin converts every packaging and download mistake into a self-describing exception whose message contains the exact file, the exact directory, and the exact `pubspec.yaml`/download command that fixes it. The test suite enforces this contract from both directions: `tessdata_asset_loading_test.dart` drives the full `extractText` path with a mocked asset bundle to prove each failure code and each repair, while `tessdata_asset_loading_test.dart`'s `TessDataAssets` group unit-tests `parseFileNames` and `needsCopy` in isolation.

Sources: [tessdata_assets.dart](lib/src/tessdata_assets.dart#L5-L13), [tessdata_asset_loading_test.dart](test/tessdata_asset_loading_test.dart#L11-L14), [tessdata_asset_loading_test.dart](test/tessdata_asset_loading_test.dart#L336-L493)

## Next Steps

- To understand how the resolved `tessData` path and `language` flow into engine selection and the method-channel contract, continue to [Recognition Pipeline and Engine Selection (`TesseractOcr` & `OCRConfig`)](2-recognition-pipeline-and-engine-selection-tesseractocr-and-ocrconfig).
- To see how the Web override becomes a Tesseract.js `langPath` and how the worker fetches traineddata, read [Web Platform Bridge and Tesseract.js Worker Lifecycle](5-web-platform-bridge-and-tesseract-js-worker-lifecycle).
- For the full catalogue of error codes across every platform (including native-side codes) and a troubleshooting matrix, see [Error Code Reference and Cross-Platform Troubleshooting Matrix](10-error-code-reference-and-cross-platform-troubleshooting-matrix).