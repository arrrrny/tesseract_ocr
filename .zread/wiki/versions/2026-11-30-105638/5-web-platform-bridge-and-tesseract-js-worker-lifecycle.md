On Flutter Web there is no `libtesseract` to link against and no filesystem to copy tessdata into, so the plugin swaps its entire engine substrate: recognition runs inside **tesseract.js v6.0.1**, a WebAssembly build of Tesseract driven by a browser-side worker. This page documents the bridge that makes that substitution invisible to calling code — how `TesseractOcrWeb` registers itself, how the tesseract.js library is bootstrapped into the page, how a worker is created, parameterised, used and destroyed for every single recognition call, and how web-shaped inputs (typed arrays, `blob:`/`data:` URLs, bundled assets) are normalised before the worker ever sees them.

Sources: [tesseract_ocr_web.dart](lib/tesseract_ocr_web.dart#L11-L17), [README.md](README.md#L333-L339)

## Registration: a Channel-Level Plugin, Not a Platform-Interface Implementation

The federated architecture described in [Architectural Overview: Federated Plugin Design and Method Channel Contract](1-architectural-overview-federated-plugin-design-and-method-channel-contract) has one asymmetry on Web: `TesseractOcrWeb` does **not** extend `TesseractOcrPlatform`. It is a plain class that receives Flutter's web `Registrar`, constructs its own `MethodChannel('tesseract_ocr')` with the standard codec, and installs an instance method-call handler on it. The default `MethodChannelTesseractOcr` platform instance therefore stays in place; the web build simply answers the channel from Dart instead of from a native plugin. The consequence for callers is nil — `TesseractOcr._recognize` builds the same argument map and invokes the same method names it uses on every other platform — but the consequence for maintainers is that **the channel contract, not the platform interface, is the thing the web implementation must honour**.

Sources: [tesseract_ocr_web.dart](lib/tesseract_ocr_web.dart#L29-L37), [tesseract_ocr_platform_interface.dart](lib/tesseract_ocr_platform_interface.dart#L5-L16), [pubspec.yaml](pubspec.yaml#L44-L46)

The handler dispatches only three method names plus a platform probe. Anything else fails loudly as `Unimplemented` rather than silently returning null, which is what keeps a `MissingPluginException`-style mystery out of the web build.

| Channel method | Web handler | Notes |
|---|---|---|
| `getPlatformVersion` | inline | returns the `navigator.userAgent`, prefixed `Web (…)` |
| `extractText` | `_extract(isHocr: false)` | `data.text` from `worker.recognize` |
| `extractHocr` | `_extract(isHocr: true)` | `data.hocr` from the same call |
| `detectOrientationScript` | `_detectOrientationScript` | `worker.detect()` |
| anything else | `PlatformException(code: 'Unimplemented')` | explicit, not silent |

Sources: [tesseract_ocr_web.dart](lib/tesseract_ocr_web.dart#L39-L60)

Two guards run on the Dart side *before* the channel is reached, and they are the reason a web caller never sees a native-style failure for a misconfigured engine: `OCREngine.vision` raises `UnsupportedError` on Web for both recognition and OSD, and the web branch skips the `io_helper.fileExists` check that native platforms perform, since a `blob:` or `data:` URL has no file to stat. A custom `OCRConfig.tessDataPath` likewise travels through untouched on Web — it *is* the `langPath` the worker will fetch from, so a filesystem preflight would be meaningless.

Sources: [tesseract_ocr.dart](lib/tesseract_ocr.dart#L119-L126), [tesseract_ocr.dart](lib/tesseract_ocr.dart#L141-L163), [tesseract_ocr.dart](lib/tesseract_ocr.dart#L217-L235)

```mermaid
flowchart TD
    A["TesseractOcr.extractText / extractHocr / extractTextFromBytes"] --> B{"_isWeb?"}
    B -- no --> C["io_helper: fileExists + tessdata copy"]
    B -- yes --> D{"engine == vision?"}
    D -- yes --> E["UnsupportedError (Dart side)"]
    D -- no --> F["args: imagePath / imageBytes, tessData, language, engine, options"]
    C --> F
    F --> G["MethodChannel('tesseract_ocr')"]
    G --> H["TesseractOcrWeb.handleMethodCall"]
    H --> I["_extract or _detectOrientationScript"]
```

## Script Bootstrap: Lazy CDN Injection with a Self-Hosting Escape Hatch

tesseract.js is not a Dart dependency; it is a browser script that must exist as `window.Tesseract` before any worker can be created. `_ensureTesseractLoaded` implements a three-state bootstrap. If `window.Tesseract` is already present — the self-hosted or strict-CSP case, where the app author placed `<script src="…tesseract.min.js"></script>` in `web/index.html` ahead of `flutter_bootstrap.js` — the method returns immediately and injects nothing. If a load is already in flight, the shared `Completer<void>` is returned so concurrent callers await the same future instead of appending duplicate `<script>` tags. Otherwise a script element is created, tagged with a `data-tesseract-ocr-loader` content attribute, and appended to `document.head` (falling back to `document.documentElement`).

Sources: [tesseract_ocr_web.dart](lib/tesseract_ocr_web.dart#L415-L473), [example/web/index.html](example/web/index.html#L47-L57)

The failure path is where the design earns its keep. `onerror` nulls the static completer **and removes the offending script tag** before completing with `TESSERACT_JS_LOAD_FAILED`. Without both steps, a transient CDN failure would poison the process: the completer would stay non-null and every subsequent call would await an already-failed future, while the dead `<script>` element accumulated in the DOM. The `data-tesseract-ocr-loader` attribute exists precisely so this cleanup is observable — it is set via `setAttribute` rather than as a JS expando so that `querySelectorAll('script[data-tesseract-ocr-loader]')` matches, which is what the integration test asserts.

Sources: [tesseract_ocr_web.dart](lib/tesseract_ocr_web.dart#L436-L467), [example/integration_test/tesseract_ocr_web_test.dart](example/integration_test/tesseract_ocr_web_test.dart#L13-L31)

| Bootstrap state | Condition | Behaviour |
|---|---|---|
| already available | `window.Tesseract` present and not null/undefined | return; no tag injected |
| in flight | `_scriptLoadCompleter != null` | await the existing future |
| first use | neither above | inject `tesseract.min.js@6.0.1` from jsDelivr, `async` |
| load error | `onerror` fires | remove tag, clear completer, throw `TESSERACT_JS_LOAD_FAILED` |
| loaded but absent | `window.Tesseract` still null after load | throw `TESSERACT_JS_NOT_AVAILABLE` |

Two `@visibleForTesting` hooks make the loader drivable without a network: `debugScriptUrlOverride` swaps the URL (the regression test points it at `invalid://tesseract.min.js`), and `debugResetScriptLoader` clears the memoised completer between tests.

Sources: [tesseract_ocr_web.dart](lib/tesseract_ocr_web.dart#L19-L27), [tesseract_ocr_web.dart](lib/tesseract_ocr_web.dart#L428-L428), [example/integration_test/tesseract_ocr_web_test.dart](example/integration_test/tesseract_ocr_web_test.dart#L36-L68)

For production deployments, the jsDelivr dependency is opt-out: allowlist `https://cdn.jsdelivr.net` in your CSP, or self-host the script before the Flutter bootstrap. Both options are documented in the README's Web Setup section.

Sources: [README.md](README.md#L620-L633)

## Worker Lifecycle: One Worker per Call, Terminated in `finally`

The lifecycle is deliberately **short-lived and non-reused**. Every `_extract` and every `_detectOrientationScript` call creates a fresh worker, applies parameters, performs exactly one inference, and terminates the worker in a `finally` block. There is no worker pool, no caching keyed by language, and no idle timeout — the worker's lifetime is the method call's lifetime.

```mermaid
sequenceDiagram
    participant App
    participant Web as TesseractOcrWeb
    participant Win as window.Tesseract
    participant W as tesseract.js Worker
    App->>Web: extractText(imagePath, config)
    Web->>Web: validate args, resolve image input, verify tessdata
    Web->>Win: createWorker(language, oem, options)
    Win-->>Web: worker (JSPromise resolved)
    opt runtime options present
        Web->>W: setParameters(filtered options)
        W-->>Web: resolved
    end
    Web->>W: recognize(imageInput, {}, {text|hocr})
    W-->>Web: { data: { text | hocr } }
    Web->>W: terminate()
    Web-->>App: String
```

Sources: [tesseract_ocr_web.dart](lib/tesseract_ocr_web.dart#L133-L194)

The `finally` block is guarded twice over: it only runs when `worker != null` (a `createWorker` rejection leaves nothing to clean), and the `terminate()` call is wrapped in its own `try/catch` that swallows errors, so a cleanup failure can never mask the real recognition error. Error normalisation is equally deliberate — a `PlatformException` raised inside the block is rethrown as-is, while any other JS/Dart error is wrapped as `OCR_PROCESS_ERROR` with the original message interpolated.

Sources: [tesseract_ocr_web.dart](lib/tesseract_ocr_web.dart#L179-L193)

Worker construction options come from `TesseractWebHelper`, which splits the caller's `OCRConfig` into init-time and run-time halves. The OEM value is parsed from `tessedit_ocr_engine_mode` (default `3`, `OEM.DEFAULT`), and `legacyCore`/`legacyLang` are enabled for every mode **except** `1` (`LSTM_ONLY`) — the modes that may need the legacy engine also need the legacy language data.

| Worker option | Source | Rule |
|---|---|---|
| `langPath` | `tessData` override, else `Uri.base.resolve('assets/assets/tessdata')` | absolute `http(s)` overrides pass through; relative ones resolve against the page; trailing slash stripped |
| `gzip` | `options['gzip']` | `false` unless explicitly `true`/`"true"` — Flutter's asset server serves raw files |
| `legacyCore` / `legacyLang` | `tessedit_ocr_engine_mode` | `true` for OEM 0, 2, 3; `false` for OEM 1 |
| 2nd `createWorker` arg | OEM integer | parsed, default `3` |

Sources: [web_helper.dart](lib/src/web_helper.dart#L15-L49), [tesseract_ocr_web.dart](lib/tesseract_ocr_web.dart#L133-L149)

Only the leftover keys reach `setParameters`. `filterRuntimeOptions` removes `language`, `engine`, `tessDataPath`, `gzip` and `tessedit_ocr_engine_mode` — all consumed at construction time — drops null values, and stringifies the rest. So `tessedit_pageseg_mode` and `preserve_interword_spaces` are applied per call, while the OEM is fixed at worker creation.

Sources: [web_helper.dart](lib/src/web_helper.dart#L51-L72), [tesseract_ocr_web.dart](lib/tesseract_ocr_web.dart#L152-L158)

The output shape is selected by a single flag rather than two code paths: `{'text': !isHocr, 'hocr': isHocr}` is passed as the third `recognize` argument, and the result is read back from `result.data.text` or `result.data.hocr` accordingly, defaulting to `''` when absent.

Sources: [tesseract_ocr_web.dart](lib/tesseract_ocr_web.dart#L160-L178)

## Input Normalisation: Bytes, URLs, and Bundled Assets

Web accepts three input shapes, and the bridge resolves them in a fixed order. In-memory bytes short-circuit everything: `TesseractWebHelper.resolveImageBytes` accepts a `Uint8List`, a `ByteBuffer` or a `ByteData` — every typed-data shape a codec might deliver — and hands the `Uint8Array` straight to tesseract.js, with no asset read, no temporary file and no URL resolution. Otherwise an `imagePath` is required, and `_resolveImageInput` treats `blob:`, `data:` and `http(s)://` strings as direct web inputs passed through verbatim; anything else is attempted as a Flutter asset via `rootBundle.load`, and only if that read fails does it fall back to resolving the string against the page URL.

Sources: [web_helper.dart](lib/src/web_helper.dart#L74-L100), [tesseract_ocr_web.dart](lib/tesseract_ocr_web.dart#L83-L92), [tesseract_ocr_web.dart](lib/tesseract_ocr_web.dart#L117-L121), [tesseract_ocr_web.dart](lib/tesseract_ocr_web.dart#L370-L385)

That page-URL fallback is intentionally **not** shared with OSD. `_resolveOsdImageInput` rejects a path that is neither a bundled asset nor a direct web input with `INVALID_IMAGE_INPUT`, because a typo'd asset path would otherwise be fetched relative to the page, usually returning a 404 page — and OSD, whose entire purpose is deciding whether an image is acceptable, would report a baffling decode failure instead of a bad argument.

Sources: [tesseract_ocr_web.dart](lib/tesseract_ocr_web.dart#L387-L413)

| Input form | OCR (`_resolveImageInput`) | OSD (`_resolveOsdImageInput`) |
|---|---|---|
| `Uint8List` / `ByteBuffer` / `ByteData` | passed as `Uint8Array` | not supported (path required) |
| `blob:` / `data:` / `http(s)://` | passed through as string | passed through as string |
| bundled asset path | `rootBundle.load` → bytes | `rootBundle.load` → bytes |
| anything else | resolved against `Uri.base` | `INVALID_IMAGE_INPUT` |

Sources: [tesseract_ocr_web.dart](lib/tesseract_ocr_web.dart#L370-L413), [test/tesseract_ocr_test.dart](test/tesseract_ocr_test.dart#L339-L357)

## Language Data: Bundled Verification and the Override Bypass

When no `tessData` override is present, `_verifyBundledTrainedData` reads `assets/tessdata_config.json`, splits the language string on `+`, and confirms every `<part>.traineddata` appears in the manifest's `files` array — throwing `TESSDATA_NOT_FOUND` with the missing names and the exact bundle-and-declare remedy. This is the web analogue of the native preflight in [Traineddata Asset Resolution, Preflight Validation, and Error Handling](4-traineddata-asset-resolution-preflight-validation-and-error-handling), reduced to a manifest check because the browser has no writable directory to validate.

Sources: [tesseract_ocr_web.dart](lib/tesseract_ocr_web.dart#L334-L368)

Crucially, the check is **skipped whenever a `tessData` override is supplied**, in both the OCR and the OSD path. A custom `langPath` — for example a jsDelivr `@tesseract.js-data` URL — carries its own traineddata, so gating it on the bundled manifest would wrongly reject a perfectly valid self-hosted configuration. The integration suite pins this: an unbundled language plus an unreachable override URL must fail with something *other* than `TESSDATA_NOT_FOUND`.

Sources: [tesseract_ocr_web.dart](lib/tesseract_ocr_web.dart#L101-L107), [tesseract_ocr_web.dart](lib/tesseract_ocr_web.dart#L234-L239), [example/integration_test/tesseract_ocr_web_test.dart](example/integration_test/tesseract_ocr_web_test.dart#L72-L99)

An empty or absent language defaults to `eng` for OCR and to `osd` for detection, mirroring the native engines: the OCR default carries no legacy templates, so only the `osd` model can classify orientation and script.

Sources: [tesseract_ocr_web.dart](lib/tesseract_ocr_web.dart#L94-L95), [tesseract_ocr_web.dart](lib/tesseract_ocr_web.dart#L229-L232)

## OSD over `worker.detect()`

The detection path is structurally the OCR path with three substitutions: the worker is created with OEM `1` and `legacyCore`/`legacyLang` hard-enabled (classification runs on the legacy templates) and `gzip: false`; `recognize` becomes `detect`; and the single `{data: {...}}` result is mapped onto the four keys `OsdResult.fromMap` expects. Non-finite or missing numbers coerce to `0`/`0.0` and a missing script to `''` rather than throwing, so a partial detection still yields a usable result.

Sources: [tesseract_ocr_web.dart](lib/tesseract_ocr_web.dart#L267-L316), [osd_result.dart](lib/osd_result.dart#L38-L53)

| tesseract.js `data` field | Channel key | `OsdResult` field |
|---|---|---|
| `orientation_degrees` | `orientation` | `orientationDegrees` |
| `orientation_confidence` | `orientation_conf` | `orientationConfidence` |
| `script` | `script` | `scriptName` |
| `script_confidence` | `script_conf` | `scriptConfidence` |

Sources: [tesseract_ocr_web.dart](lib/tesseract_ocr_web.dart#L307-L316), [test/osd_test.dart](test/osd_test.dart#L373-L380)

## Error Taxonomy on the Web Bridge

Every failure the bridge can produce is a `PlatformException` with a code that names its own remediation. The set is disjoint from the native `tessdata-*` codes, which never appear on Web because the bundle copy path is not executed there.

| Code | Raised when | Fix |
|---|---|---|
| `INVALID_ARGUMENTS` | channel arguments are not a map | call through `TesseractOcr`, not the raw channel |
| `UNSUPPORTED_ENGINE` | `engine == 'vision'` | use `OCREngine.tesseract` / `defaultEngine` |
| `MISSING_PARAMS` | no bytes and no `imagePath` | supply an image |
| `TESSDATA_NOT_FOUND` | bundled manifest lacks the language, or is unreadable | bundle + declare the traineddata |
| `INVALID_IMAGE_INPUT` | OSD path is neither asset nor `blob:`/`data:`/`http(s)` | bundle it or pass an absolute URL |
| `TESSERACT_JS_LOAD_FAILED` | CDN script `onerror` | self-host `tesseract.min.js`, or allowlist jsDelivr in CSP |
| `TESSERACT_JS_NOT_AVAILABLE` | `window.Tesseract` absent after load | check the script tag ordering in `web/index.html` |
| `OCR_PROCESS_ERROR` | `createWorker` / `setParameters` / `recognize` / `detect` failed | message carries the underlying cause (e.g. corrupt image, unreachable `langPath`) |

Sources: [tesseract_ocr_web.dart](lib/tesseract_ocr_web.dart#L55-L58), [tesseract_ocr_web.dart](lib/tesseract_ocr_web.dart#L66-L131), [tesseract_ocr_web.dart](lib/tesseract_ocr_web.dart#L179-L184), [tesseract_ocr_web.dart](lib/tesseract_ocr_web.dart#L317-L322), [tesseract_ocr_web.dart](lib/tesseract_ocr_web.dart#L404-L412), [tesseract_ocr_web.dart](lib/tesseract_ocr_web.dart#L458-L464)

## Verifying the Bridge

Because nothing in `flutter test` compiles a browser, the web bridge is covered by two complementary layers. Host-side unit tests exercise the pure helpers — `resolveLangPath`, `resolveOem`, `resolveGzip`, `filterRuntimeOptions`, `isDirectWebImageInput`, `resolveImageBytes` — and pin source invariants on `lib/tesseract_ocr_web.dart` (that it routes bytes through `resolveImageBytes`, that `detect()` maps to `orientation_degrees`/`script_confidence`, that `pubspec.yaml` registers `pluginClass: TesseractOcrWeb`). A real browser run then covers what only a browser can: the CDN-failure cleanup, the override bypass, actual text extraction against `testocr.png`, legacy `OCRB` data, and corrupt-input reporting.

Sources: [test/tesseract_ocr_test.dart](test/tesseract_ocr_test.dart#L60-L70), [test/tesseract_ocr_test.dart](test/tesseract_ocr_test.dart#L287-L357), [test/image_bytes_test.dart](test/image_bytes_test.dart#L208-L242), [example/integration_test/tesseract_ocr_web_test.dart](example/integration_test/tesseract_ocr_web_test.dart#L101-L197)

```bash
cd example
flutter test integration_test/tesseract_ocr_web_test.dart -d chrome
```

Sources: [README.md](README.md#L576-L580)

## Next Steps

- To see how the `tessData` override and the bundled asset set are resolved and preflighted before any engine sees them, read [Traineddata Asset Resolution, Preflight Validation, and Error Handling](4-traineddata-asset-resolution-preflight-validation-and-error-handling).
- To follow the same argument map into the native engines, continue to [Apple Platforms Engine: Shared Swift Implementation, SwiftyTesseract, and Vision Threading](6-apple-platforms-engine-shared-swift-implementation-swiftytesseract-and-vision-threading) and [Android Engine: `Tesseract4Android` Integration and Threaded `RecognitionRunner`](7-android-engine-tesseract4android-integration-and-threaded-recognitionrunner).
- For how the OEM, PSM and Tesseract variables documented here are validated and applied on each engine, see [Tuning Engine Parameters (`TesseractConfig`, `PageSegmentationMode`, and `OcrOptionSpec`)](3-tuning-engine-parameters-tesseractconfig-pagesegmentationmode-and-ocroptionspec).
- For the complete cross-platform error catalogue and a troubleshooting matrix, see [Error Code Reference and Cross-Platform Troubleshooting Matrix](10-error-code-reference-and-cross-platform-troubleshooting-matrix).