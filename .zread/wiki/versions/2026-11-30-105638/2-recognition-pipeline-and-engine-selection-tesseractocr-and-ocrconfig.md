Every OCR request in this plugin — whether it originates from a Flutter camera app, a web build, or a headless test — converges on a single static facade, `TesseractOcr`, and a single immutable configuration value, `OCRConfig`. This page dissects that convergence point: how a call is validated, how the target engine is chosen, how the tessdata location is resolved, and how the request is serialized onto the `tesseract_ocr` method channel for a native engine to consume. It is the Dart-side control plane that sits above all platform engines; the engines themselves are covered in the *Native Engine Implementations* chapters.

Sources: [tesseract_ocr.dart](lib/tesseract_ocr.dart#L11-L29), [ocr_engine_config.dart](lib/ocr_engine_config.dart#L84-L113)

## The Shape of the Facade

`TesseractOcr` is a purely static class — it holds no instance state and is never instantiated. It owns exactly one communication primitive, a `MethodChannel('tesseract_ocr')`, plus two compile-time path constants that name the bundled tessdata assets (`assets/tessdata_config.json` and `assets/tessdata`). The class exposes four public entry points, and every one of them is a thin, validating wrapper that funnels into a single private recognition path. This design means the plugin has **one place** where engine selection, asset resolution, and channel invocation happen, regardless of which public method the caller reached for.

Sources: [tesseract_ocr.dart](lib/tesseract_ocr.dart#L11-L17)

The four public entry points differ only in *what* they accept and *which* channel method they ultimately invoke:

| Entry point | Input | Output | Channel method | Notes |
|---|---|---|---|---|
| `extractText` | `imagePath` | plain `String` | `extractText` | Validates non-empty path |
| `extractHocr` | `imagePath` | layout-aware hOCR `String` | `extractHocr` | Rejected for Vision engine |
| `extractTextFromBytes` | `Uint8List bytes` | plain `String` | `extractText` | In-memory, no temp file |
| `detectOrientationAndScript` | `imagePath` | `OsdResult` | `detectOrientationScript` | Tesseract-only |

Sources: [tesseract_ocr.dart](lib/tesseract_ocr.dart#L37-L94), [tesseract_ocr.dart](lib/tesseract_ocr.dart#L200-L268)

The following diagram shows how the public surface narrows down to the shared `_recognize` core, and where the platform boundary is crossed. The `TesseractOcrWeb` handler is the web-only implementation of the same channel name; native platforms register their own handlers in Swift, Kotlin, C++ and Objective-C.

```mermaid
graph TD
    A["extractText(path)"] --> E["_extract(method, path)"]
    B["extractHocr(path)"] --> E
    E --> R["_recognize(...)"]
    C["extractTextFromBytes(bytes)"] --> R
    D["detectOrientationAndScript(path)"] --> O["OSD path"]
    R --> V{"validations + engine/tessdata"}
    V --> CH["MethodChannel('tesseract_ocr')"]
    O --> CH
    CH --> WEB["TesseractOcrWeb (web)"]
    CH --> NAT["Native plugin (iOS/Android/macOS/Linux/Windows)"]
```

Sources: [tesseract_ocr.dart](lib/tesseract_ocr.dart#L37-L71), [tesseract_ocr.dart](lib/tesseract_ocr.dart#L104-L179), [tesseract_ocr_web.dart](lib/tesseract_ocr_web.dart#L29-L60)

## The Unified Recognition Core

The heart of the pipeline is `_recognize`, a private static method that accepts an optional `imagePath`, an optional `imageBytes`, a `method` string, and an optional `OCRConfig`. Its contract is that **exactly one** of `imagePath` or `imageBytes` is supplied — the channel carries whichever form the call has rather than forcing a wrapper the native engines would each have to unwrap. The method executes a fixed sequence of steps, and understanding that sequence is the key to reasoning about every request the plugin makes.

Sources: [tesseract_ocr.dart](lib/tesseract_ocr.dart#L96-L110)

The `extractText`/`extractHocr` pair first passes through `_extract`, which performs one cheap guard — rejecting an empty or whitespace-only `imagePath` with an `ArgumentError` — before delegating to `_recognize`. The bytes entry point performs the analogous check on an empty `Uint8List`. This keeps the shared core free of trivial input-shape validation while guaranteeing it never sees a blank path.

Sources: [tesseract_ocr.dart](lib/tesseract_ocr.dart#L61-L94)

### Step 1 — Configuration defaulting and hOCR/Vision rejection

The first act of `_recognize` is to materialize a concrete configuration: `config ?? const OCRConfig()`. Because `OCRConfig` is a `const`-constructible value object, the default is allocation-free and carries `language: 'eng'` and `engine: OCREngine.defaultEngine`. Immediately after, the core enforces a hard capability rule: requesting `extractHocr` with `OCREngine.vision` throws `UnsupportedError`, because Apple's Vision engine produces no hOCR output. This is the earliest and most platform-agnostic guard in the pipeline.

Sources: [tesseract_ocr.dart](lib/tesseract_ocr.dart#L110-L117), [ocr_engine_config.dart](lib/ocr_engine_config.dart#L107-L113)

### Step 2 — Platform-conditional engine and file guards

Next the core branches on whether it is running on the web. The web branch rejects `OCREngine.vision` outright (Vision has no web backend, and `defaultEngine` is documented to map to Tesseract there). The non-web branch performs two checks: it verifies the image file actually exists on disk via `io_helper.fileExists`, and it rejects `OCREngine.vision` on macOS specifically. The platform detection itself is test-aware — `_isWeb` and `_isMacOS` consult `debugIsWebOverride`/`debugIsMacOSOverride` before falling back to `kIsWeb` and `defaultTargetPlatform`, which is what lets the unit suite exercise every branch without a real device.

Sources: [tesseract_ocr.dart](lib/tesseract_ocr.dart#L19-L29), [tesseract_ocr.dart](lib/tesseract_ocr.dart#L119-L139)

```mermaid
flowchart TD
    S(["_recognize called"]) --> CFG["actualConfig = config ?? const OCRConfig()"]
    CFG --> HOCR{"method == extractHocr AND engine == vision?"}
    HOCR -- yes --> X1["throw UnsupportedError"]
    HOCR -- no --> WEB{"_isWeb?"}
    WEB -- yes --> WV{"engine == vision?"}
    WV -- yes --> X2["throw UnsupportedError (web)"]
    WV -- no --> TD
    WEB -- no --> FE{"imagePath exists?"}
    FE -- no --> X3["throw ArgumentError"]
    FE -- yes --> MAC{"_isMacOS AND engine == vision?"}
    MAC -- yes --> X4["throw UnsupportedError (macOS)"]
    MAC -- no --> TD["resolve tessDataPath"]
    TD --> ARGS["build args map"]
    ARGS --> INV["invokeMethod(method, args)"]
    INV --> RET["return extracted ?? ''"]
```

Sources: [tesseract_ocr.dart](lib/tesseract_ocr.dart#L110-L179)

### Step 3 — Tessdata path resolution

Unless the engine is Vision (which needs no tessdata), the core resolves where the traineddata lives. If the caller supplied a non-empty `OCRConfig.tessDataPath`, that directory is used: on the web it travels untouched as the Tesseract.js `langPath`, and on native platforms it is validated by `io_helper.resolveTessDataDirectory`, which confirms the requested language's `.traineddata` files are present before the engine ever sees the path. If no override is given and the platform is not web, the bundled assets are copied into the app documents directory by `loadTessDataToAppDocuments`. The full lifecycle of this resolution — caching, empty-file detection, and error codes — is the subject of [Traineddata Asset Resolution, Preflight Validation, and Error Handling](4-traineddata-asset-resolution-preflight-validation-and-error-handling).

Sources: [tesseract_ocr.dart](lib/tesseract_ocr.dart#L141-L163), [io_helper_io.dart](lib/src/io_helper_io.dart#L25-L67)

### Step 4 — Argument serialization and channel invocation

The resolved values are packed into a single `Map<String, dynamic>` whose keys form the de-facto contract with every native engine. Note that `imagePath` and `imageBytes` are included conditionally (only the one that was supplied appears), while `tessData`, `language`, and `engine` are always present. The `engine` value is serialized as the enum's trailing identifier via `engine.toString().split('.').last`, producing the plain strings `"vision"`, `"tesseract"`, or `"defaultEngine"`. The channel is then invoked with the format-selecting method name, and a `null` native result is normalized to an empty string rather than propagated.

Sources: [tesseract_ocr.dart](lib/tesseract_ocr.dart#L165-L179)

| Arg key | Source | Always present? | Purpose |
|---|---|---|---|
| `imagePath` | `imagePath` param | only if supplied | Filesystem image reference |
| `imageBytes` | `imageBytes` param | only if supplied | In-memory encoded image |
| `tessData` | resolved path | yes (may be `null`) | tessdata directory / web langPath |
| `language` | `OCRConfig.language` | yes | Language code, e.g. `eng` |
| `engine` | `OCRConfig.engine` | yes | `vision` / `tesseract` / `defaultEngine` |
| `options` | `OCRConfig.options` | only if non-null | Engine variables (see tuning page) |

Sources: [tesseract_ocr.dart](lib/tesseract_ocr.dart#L165-L172), [ocr_engine_config.dart](lib/ocr_engine_config.dart#L115-L131)

## Engine Selection: `OCREngine` and `OCRConfig`

Engine selection is a three-value enum, `OCREngine`, carried inside the `OCRConfig` value object. The enum's three members encode *intent* rather than a hard platform binding — `defaultEngine` means "whatever is idiomatic for this platform," and the actual routing decision is made downstream (on the web by `TesseractOcrWeb`, and on Apple platforms by the shared Swift plugin, which routes only the literal `"vision"` string to Vision and treats everything else as Tesseract).

Sources: [ocr_engine_config.dart](lib/ocr_engine_config.dart#L7-L19), [SwiftTesseractOcrPlugin.swift](Sources/tesseract_ocr/SwiftTesseractOcrPlugin.swift#L281-L288)

`OCRConfig` is an immutable, `const`-constructible configuration with four fields. Its `toMap()` method exists for callers that want the flattened representation, but the recognition core does not use it — the core builds its own args map so that `options` stay nested under the `options` key rather than being merged to the top level. This is a subtle but important distinction: `toMap()` spreads `options` into the map, whereas `_recognize` keeps them grouped.

Sources: [ocr_engine_config.dart](lib/ocr_engine_config.dart#L84-L131), [tesseract_ocr.dart](lib/tesseract_ocr.dart#L165-L172)

| Field | Type | Default | Role |
|---|---|---|---|
| `language` | `String` | `'eng'` | Traineddata language code |
| `engine` | `OCREngine` | `OCREngine.defaultEngine` | Engine selection |
| `tessDataPath` | `String?` | `null` | Override tessdata location (Tesseract only) |
| `options` | `Map<String, dynamic>?` | `null` | Engine variables (Tesseract/Vision) |

Sources: [ocr_engine_config.dart](lib/ocr_engine_config.dart#L84-L113)

The following matrix summarizes the *Dart-side* behavior of each engine choice per platform — that is, what the shared core will accept or reject before a native engine is ever reached. "Native routing" cells are decided by the platform plugin, not the Dart layer.

| Engine | Web | iOS | macOS | Android / Linux / Windows |
|---|---|---|---|---|
| `tesseract` | Tesseract.js | Native (Tesseract) | Native (Tesseract) | Native (Tesseract) |
| `defaultEngine` | → Tesseract | Native routing | Native routing | Native routing |
| `vision` | **Rejected** (Dart) | Allowed | **Rejected** (Dart) | Native routing |

Sources: [tesseract_ocr.dart](lib/tesseract_ocr.dart#L119-L139), [tesseract_ocr_web.dart](lib/tesseract_ocr_web.dart#L73-L81), [ocr_engine_config.dart](lib/ocr_engine_config.dart#L7-L19)

## Guard Rails: Capability and Platform Enforcement

The pipeline enforces its invariants as early as possible so that a native engine is never invoked with a request it cannot satisfy. Three guard families are applied in the shared core before serialization. First, the **hOCR/Vision** rule rejects layout-aware output requests against Vision on every platform. Second, the **platform/Vision** rule rejects Vision on the web (no backend) and on macOS (Vision is iOS-only), while allowing it on iOS. Third, the **file-existence** rule rejects a non-existent `imagePath` on all non-web platforms, converting a would-be native failure into an immediate, actionable `ArgumentError`.

Sources: [tesseract_ocr.dart](lib/tesseract_ocr.dart#L112-L139)

The web handler repeats the Vision rejection as a defense-in-depth measure, translating it into a `PlatformException` with code `UNSUPPORTED_ENGINE` rather than a Dart `UnsupportedError`. This dual enforcement matters because a caller can reach the web handler through the channel directly, bypassing the static facade's guards.

Sources: [tesseract_ocr_web.dart](lib/tesseract_ocr_web.dart#L73-L81)

## The OSD Branch

Orientation and script detection is the one entry point that does **not** pass through `_recognize`. `detectOrientationAndScript` runs its own dedicated sequence: it rejects the Vision engine (OSD is a Tesseract capability), verifies file existence on non-web platforms, resolves tessdata, and — critically — defaults the language to `'osd'` rather than `'eng'` when the caller supplies no explicit language, because OSD classifies with the legacy templates of the `osd` model. It invokes `detectOrientationScript` and parses the returned map into an `OsdResult`, throwing a `PlatformException` with code `OSD_NO_RESULT` if the native side returns nothing.

Sources: [tesseract_ocr.dart](lib/tesseract_ocr.dart#L200-L268), [osd_result.dart](lib/osd_result.dart#L33-L45)

## Putting It Together: A Caller's View

The example app demonstrates the intended usage pattern: the caller selects an `OCREngine`, builds an `OCRConfig` with a language and engine, and passes it to `TesseractOcr.extractText`. The plugin then owns everything downstream — validation, tessdata resolution, engine routing, and channel transport — returning a plain `String` (or throwing a typed error the caller can catch).

Sources: [main.dart](example/lib/main.dart#L140-L166)

```dart
final ocrConfig = OCRConfig(
  language: 'eng',
  engine: _selectedEngine, // e.g. OCREngine.defaultEngine
);
final text = await TesseractOcr.extractText(
  image.path,
  config: ocrConfig,
);
```

Sources: [main.dart](example/lib/main.dart#L140-L156)

## Where to Go Next

Having understood how a request is validated, routed, and transported, the natural next steps drill into the pieces this page deliberately kept at arm's length. To master the per-engine variables that ride in `OCRConfig.options` and the page segmentation / OEM constants, continue to [Tuning Engine Parameters (`TesseractConfig`, `PageSegmentationMode`, and `OcrOptionSpec`)](3-tuning-engine-parameters-tesseractconfig-pagesegmentationmode-and-ocroptionspec). To follow the tessdata resolution branch — asset copying, preflight validation, and the `TESSDATA_NOT_FOUND` family of errors — read [Traineddata Asset Resolution, Preflight Validation, and Error Handling](4-traineddata-asset-resolution-preflight-validation-and-error-handling). For the web-only handler that consumes the same channel, see [Web Platform Bridge and Tesseract.js Worker Lifecycle](5-web-platform-bridge-and-tesseract-js-worker-lifecycle), and for the native Apple routing that interprets the `engine` string, see [Apple Platforms Engine: Shared Swift Implementation, SwiftyTesseract, and Vision Threading](6-apple-platforms-engine-shared-swift-implementation-swiftytesseract-and-vision-threading).