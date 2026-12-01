Every OCR call in this plugin is shaped by three cooperating abstractions: a **vocabulary of variable names** (`TesseractConfig`), a **catalogue of page segmentation strategies** (`PageSegmentationMode`), and a **per-platform resolver** (`OcrOptionSpec`) that translates a caller's raw option map into what each native engine can actually apply. This page documents how those pieces fit together, what each knob does, and how the same option map is interpreted differently by the Tesseract, Vision, Android, Apple, and Web engines. It is the reference you reach for when the default recognition result is close but not quite right — a stray column, a mis-ordered sparse layout, a page rotated by 90°, or Vision running slower than it should.

The design intent is captured in one sentence from the source: the Dart layer sends `OCRConfig.options` **verbatim** on the method channel, but the platform engines disagree about what an option even *means*, so the mapping lives in one place instead of being re-derived in Java, Swift, and Kotlin. Understanding that single decision is the key to tuning correctly.

Sources: [ocr_options.dart](lib/src/ocr_options.dart#L3-L11), [ocr_engine_config.dart](lib/ocr_engine_config.dart#L21-L40)

## The Three Building Blocks

The tuning surface is deliberately small. `TesseractConfig` is not a configuration *object* — it is a class of `static const String` constants that name the Tesseract variables you may place into the `options` map. `PageSegmentationMode` is the same shape: a set of string constants whose values (`'0'` through `'12'`) are the numeric PSM codes Tesseract expects. The actual carrier of your choices is `OCRConfig`, whose `options` field is an untyped `Map<String, dynamic>?` that is flattened directly into the channel payload. This means tuning is open-ended: any valid Tesseract variable name works, not only the ones with a named constant.

Sources: [ocr_engine_config.dart](lib/ocr_engine_config.dart#L21-L40), [ocr_engine_config.dart](lib/ocr_engine_config.dart#L84-L132)

The diagram below shows the journey of an option from your `OCRConfig` to a native engine. The Dart layer never interprets the values itself; it forwards them, and `OcrOptionSpec` (mirrored by native code) is where the interpretation happens per platform.

```mermaid
flowchart TD
    A["OCRConfig.options<br/>Map&lt;String, dynamic&gt;"] --> B["TesseractOcr._recognize<br/>forwards options verbatim"]
    B --> C["MethodChannel 'tesseract_ocr'"]
    C --> D{"Which engine?"}
    D -->|Tesseract via Android| E["OcrOptionSpec.forAndroid<br/>+ OcrOptions.java"]
    D -->|Tesseract via Apple/Linux| F["applyTesseractVariables<br/>TessBaseAPISetVariable"]
    D -->|Tesseract via Web| G["TesseractWebHelper<br/>filterRuntimeOptions"]
    D -->|Vision on iOS| H["OcrOptionSpec.forVision<br/>VisionOcrOptions.resolve"]
    E --> I["setPageSegMode + setVariable"]
    F --> I
    G --> I
    H --> J["recognitionLevel +<br/>usesLanguageCorrection"]
```

Sources: [tesseract_ocr.dart](lib/tesseract_ocr.dart#L165-L172), [ocr_options.dart](lib/src/ocr_options.dart#L57-L94)

## `TesseractConfig`: The Variable Vocabulary

`TesseractConfig` names the handful of Tesseract variables the plugin documents explicitly, and — importantly — it also carries two **Vision-only** keys (`recognition_level` and `uses_language_correction`) that are not Tesseract variables at all. The table below lists every constant, its wire value, and where it is honored. Because the `options` map is untyped, you are free to use any of these constants *or* a raw string literal for variables the plugin does not name.

| Constant | Wire value | Applies to | Purpose |
|---|---|---|---|
| `preserveInterwordSpaces` | `preserve_interword_spaces` | Tesseract engines | Preserve spacing between words (`'1'`/`'0'`) |
| `pageSegMode` | `tessedit_pageseg_mode` | Tesseract engines | Page segmentation mode (see below) |
| `ocrEngineMode` | `tessedit_ocr_engine_mode` | Tesseract engines | OCR Engine Mode / OEM (0–3) |
| `debugFile` | `debug_file` | Tesseract engines | Path to a debug output file |
| `recognitionLevel` | `recognition_level` | **Vision (iOS) only** | `fast` or `accurate` |
| `usesLanguageCorrection` | `uses_language_correction` | **Vision (iOS) only** | `true` or `false` |

Sources: [ocr_engine_config.dart](lib/ocr_engine_config.dart#L21-L40)

Note the asymmetry that trips up newcomers: `tessedit_ocr_engine_mode` is a Tesseract variable name, but on Android and Web it is treated as a **reserved key** — consumed to configure the engine (through `setOem`/`--oem`) rather than forwarded as a variable. On Android it is stripped from the variable set; on Web it drives OEM resolution and legacy-core selection. This is why the same key behaves as a "real" variable on Apple/Linux but as a directive on Android/Web.

Sources: [ocr_options.dart](lib/src/ocr_options.dart#L34-L46), [web_helper.dart](lib/src/web_helper.dart#L36-L42)

## `PageSegmentationMode`: Choosing a Layout Strategy

The page segmentation mode (PSM) tells Tesseract what *kind* of layout to expect. It is the single most impactful tuning knob for accuracy, because the wrong assumption about layout produces systematically wrong output. `PageSegmentationMode` exposes the modes as string constants matching Tesseract's numeric codes. The table is the full catalogue, annotated with when each is the right choice.

| Constant | Code | Layout assumption | Use when |
|---|---|---|---|
| `osd` | `0` | Orientation & script detection only | Auto-rotating / script gating (pairs with OSD) |
| `autoOsd` | `1` | Automatic page segmentation with OSD | Mixed orientation pages needing auto-rotate |
| `autoOnly` | `2` | Automatic segmentation, no OSD, no OCR | Layout analysis without recognition |
| `auto` | `3` | Fully automatic, no OSD (**default**) | General documents, unknown layout |
| `singleColumn` | `4` | Single column of variable-size text | Articles, letters, single-column pages |
| `singleBlockVertText` | `5` | Single uniform block, vertically aligned | Vertical CJK text blocks |
| `singleBlock` | `6` | Single uniform block of text | One paragraph / text box crop |
| `singleLine` | `7` | Image is a single text line | Line-level crops, form fields |
| `singleWord` | `8` | Image is a single word | Word-level crops, CAPTCHAs |
| `singleChar` | `9` | Image is a single character | Single-glyph recognition |
| `sparseText` | `10` | Sparse text, no particular order | Signs, receipts, scattered labels |
| `sparseTextOsd` | `11` | Sparse text with OSD | Sparse layout needing orientation |
| `rawLine` | `12` | Single line, bypassing Tesseract hacks | Clean single-line input, minimal preprocessing |

Sources: [ocr_engine_config.dart](lib/ocr_engine_config.dart#L42-L82)

A subtlety worth internalizing: Android's `TessBaseAPI.PageSegMode` accepts codes **0 through 13**, so `OcrOptionSpec` treats `13` as valid even though `PageSegmentationMode` defines no named constant for it. Any value outside `0–13` is treated as *absent* rather than forwarded, because it would fail the native enum lookup. The resolver's accepted set is defined once and reused for validation.

Sources: [ocr_options.dart](lib/src/ocr_options.dart#L13-L32), [ocr_options.dart](lib/src/ocr_options.dart#L144-L151)

## `OCRConfig.options` and the Verbatim Contract

`OCRConfig` bundles `language`, `engine`, `tessDataPath`, and the `options` map. Its `toMap()` method builds the channel payload by writing `language` and the engine name, conditionally adding `tessDataPath`, and then **merging every option key at the top level** with `map.addAll(options!)`. The options are not nested under an `options` sub-key here — they are spread flat, which is exactly what the native `OcrOptions.from(...)` and `filterRuntimeOptions(...)` parsers expect when they iterate the raw map. In the actual recognition path, `_recognize` sends the options under an `'options'` key in the argument map, and the native side receives them as a flat string map.

Sources: [ocr_engine_config.dart](lib/ocr_engine_config.dart#L107-L131), [tesseract_ocr.dart](lib/tesseract_ocr.dart#L165-L172)

Because the contract is "forward verbatim," the Dart layer performs **no coercion and no validation** of option values before sending them. A `null` value, an out-of-range PSM, or a misspelled key is not rejected at the Dart boundary; it is resolved (and possibly ignored) on the native side. This is a deliberate choice — an option the engine cannot apply must not cost the caller their recognition — and it is why `OcrOptionSpec` reports ignored keys rather than throwing.

Sources: [ocr_options.dart](lib/src/ocr_options.dart#L96-L123), [OcrOptions.java](android/src/main/java/io/paratoner/tesseract_ocr/OcrOptions.java#L58-L98)

## `OcrOptionSpec`: One Map, Per-Platform Meaning

`OcrOptionSpec` is the heart of tuning. It resolves the raw option map into two outputs: `values` (the stringified key/value pairs that survive) and `ignoredKeys` (keys whose value could not be used and must not be silently accepted). It offers two factory constructors — `forAndroid` and `forVision` — because the two engine families answer the same three questions differently: *which key is the PSM, what integer it maps to, and which keys are left over.*

The comparison below is the mental model to carry when tuning across platforms.

| Concern | `OcrOptionSpec.forAndroid` | `OcrOptionSpec.forVision` |
|---|---|---|
| PSM handling | Extracted to `rawPageSegMode`, validated against `0–13`, applied via `setPageSegMode` | No PSM concept; a PSM key is reported as **ignored** |
| Reserved keys | `language`, `engine`, `tessDataPath`, `tessedit_pageseg_mode`, `tessedit_ocr_engine_mode` | Only `recognition_level` and `uses_language_correction` survive |
| Unknown keys | Forwarded as Tesseract variables | Reported as ignored |
| `null` values | Reported as ignored | Reported as ignored |
| Boolean parsing | Values stringified as-is | `uses_language_correction` parsed via `parseBool` |

Sources: [ocr_options.dart](lib/src/ocr_options.dart#L12-L94)

The Android path (`_resolve`) walks each entry: a `null` value is ignored; the PSM key is stored as a string in `values` (so a plugin can read the requested mode back) but excluded from `variables`; reserved keys are dropped; everything else is stringified into `values`. The `variables` getter then re-excludes the PSM key, because Android applies it through its own `setPageSegMode` call rather than as a Tesseract variable. The `rawPageSegMode` getter exposes the mode for a plugin's own log line, and `hasIgnoredOptions` signals that the caller asked for something the engine cannot apply.

Sources: [ocr_options.dart](lib/src/ocr_options.dart#L96-L142)

### Vision-Specific Resolution

The Vision path is stricter because Vision exposes no Tesseract variables. Only two options have a Vision counterpart, and each is validated: `recognition_level` is stringified, while `uses_language_correction` must parse through `parseBool` (accepting `true`/`1`/`false`/`0` in any casing) or it is ignored. Anything else — including a PSM — lands in `ignoredKeys` rather than being silently dropped, which is the plugin's way of telling you the option had no effect (issue #59 in the source comments).

Sources: [ocr_options.dart](lib/src/ocr_options.dart#L65-L94), [ocr_options.dart](lib/src/ocr_options.dart#L176-L189)

Two static readers wrap the Vision values for the native side. `visionRecognitionLevel` normalizes the raw string and returns `VisionRecognitionLevel.fast` only for `'fast'`, defaulting to `.accurate` for anything else. `visionUsesLanguageCorrection` defaults to `true` when the key is absent or unparsable. These mirror, on the Dart side, the `VisionOcrOptions.resolve` logic in the shared Swift plugin — the two must agree, and a source-invariant test asserts they do.

Sources: [ocr_options.dart](lib/src/ocr_options.dart#L153-L174), [SwiftTesseractOcrPlugin.swift](Sources/tesseract_ocr/SwiftTesseractOcrPlugin.swift#L55-L99)

## How Each Engine Applies Your Options

The final, and most practically important, layer is *application*: what each native engine does with the resolved spec. The PSM and variables reach the engine through different mechanisms per platform, which is why the same option map can behave subtly differently. On Android, `RecognitionRunner` calls `baseApi.applyOptions(options.pageSegMode(), options.variables())` between engine init and image loading — the PSM is part of how the engine was configured, applied before the image is set. On Apple platforms, the shared Swift plugin forwards *every* caller option (the PSM included) through `TessBaseAPISetVariable`, coercing strings verbatim, booleans to `1`/`0`, and numbers through `NSNumber.stringValue`.

Sources: [RecognitionRunner.java](android/src/main/java/io/paratoner/tesseract_ocr/RecognitionRunner.java#L274-L291), [SwiftTesseractOcrPlugin.swift](Sources/tesseract_ocr/SwiftTesseractOcrPlugin.swift#L705-L726)

| Platform / Engine | PSM application | Variables application | OEM handling |
|---|---|---|---|
| Android (Tesseract) | `setPageSegMode` via `applyOptions` | `setVariable` per entry | Reserved; applied via `setOem` |
| iOS / macOS (Tesseract) | `TessBaseAPISetVariable` (PSM as variable) | `TessBaseAPISetVariable` per entry | Forwarded as a variable |
| Web (Tesseract.js) | Forwarded via runtime options | `filterRuntimeOptions` | `resolveOem` → legacy-core selection |
| iOS (Vision) | Not applicable (ignored) | Only `recognition_level`, `uses_language_correction` | Not applicable |

Sources: [OcrOptions.java](android/src/main/java/io/paratoner/tesseract_ocr/OcrOptions.java#L17-L35), [web_helper.dart](lib/src/web_helper.dart#L36-L72), [SwiftTesseractOcrPlugin.swift](Sources/tesseract_ocr/SwiftTesseractOcrPlugin.swift#L64-L99)

The Web engine adds two reserved keys of its own — `gzip` and `tessedit_ocr_engine_mode` — on top of the standard set, and it selects the WASM core based on OEM: OEM `1` (LSTM_ONLY) uses the LSTM core, while `0`, `2`, and `3` may require the legacy core. This is a concrete example of a single option (`tessedit_ocr_engine_mode`) meaning "forward as a variable" on Apple but "choose a WASM binary" on Web.

Sources: [web_helper.dart](lib/src/web_helper.dart#L36-L72)

## Worked Examples

The example app shows the canonical shape: build an `OCRConfig`, optionally attach an `options` map using the named constants, and pass it to `extractText`. The commented block in the example is the recommended starting point for tuning — preserve interword spaces and select a segmentation mode.

```dart
final ocrConfig = OCRConfig(
  language: 'eng',
  engine: OCREngine.defaultEngine,
  options: {
    TesseractConfig.preserveInterwordSpaces: '1',
    TesseractConfig.pageSegMode: PageSegmentationMode.autoOsd,
  },
);
final text = await TesseractOcr.extractText(image.path, config: ocrConfig);
```

Sources: [main.dart](example/lib/main.dart#L140-L156)

For a single-line field, drop the mode to `singleLine` (code `7`); for a scattered receipt, use `sparseText` (code `10`); for a clean single word, use `singleWord` (code `8`). On iOS with the Vision engine, the same `options` map instead accepts `TesseractConfig.recognitionLevel: 'fast'` to trade accuracy for speed, and any Tesseract key you leave in will be reported as ignored rather than applied.

Sources: [ocr_engine_config.dart](lib/ocr_engine_config.dart#L59-L78), [ocr_options.dart](lib/src/ocr_options.dart#L65-L94)

### Tuning Decision Flow

```mermaid
flowchart TD
    S["Start: OCR result is close but wrong"] --> Q1{"Layout problem?"}
    Q1 -->|Yes| Q2{"What layout?"}
    Q2 -->|Single line/word/char| M1["singleLine / singleWord / singleChar"]
    Q2 -->|One block/column| M2["singleBlock / singleColumn"]
    Q2 -->|Scattered text| M3["sparseText"]
    Q2 -->|Unknown / mixed| M4["auto (default)"]
    Q2 -->|Rotated page| M5["osd / autoOsd"]
    Q1 -->|No, spacing| V1["preserveInterwordSpaces: '1'"]
    Q1 -->|No, speed on iOS| V2["Vision recognitionLevel: 'fast'"]
    M1 & M2 & M3 & M4 & M5 --> R["Re-run extractText with OCRConfig.options"]
    V1 --> R
    V2 --> R
```

Sources: [ocr_engine_config.dart](lib/ocr_engine_config.dart#L42-L82), [ocr_options.dart](lib/src/ocr_options.dart#L153-L165)

## Guardrails: What Gets Ignored and Why

The resolver is intentionally forgiving, and its behavior is pinned by tests. A `null` option value is reported as ignored — never forwarded as an empty string. An out-of-range PSM (e.g. `'42'`) is ignored and surfaced through `hasIgnoredOptions`. On Vision, Tesseract-only keys are reported as ignored rather than dropped, so you can detect that an option had no effect. The `pageSegModeFor` parser accepts integers and numeric strings (trimming whitespace) but rejects non-numeric input, negatives, and values above `13`.

Sources: [ocr_options_test.dart](test/ocr_options_test.dart#L42-L99), [ocr_options.dart](lib/src/ocr_options.dart#L144-L151)

A final guardrail protects against silent cross-language drift: a source-invariant test reads the native `OcrOptions.java` and the shared Swift plugin and asserts they still switch on the literal `"tessedit_pageseg_mode"`, `"recognition_level"`, and `"uses_language_correction"`, and that the Android reserved keys match. Renaming a constant on the Dart side without updating the natives would turn every caller's PSM into a no-op — this test is what prevents that.

Sources: [ocr_options_test.dart](test/ocr_options_test.dart#L191-L251)

## Where to Go Next

Now that you understand how to shape a recognition call, the natural next step is understanding how the traineddata that the engine loads is located and validated — covered in [Traineddata Asset Resolution, Preflight Validation, and Error Handling](4-traineddata-asset-resolution-preflight-validation-and-error-handling). For the end-to-end recognition entry points and engine selection that consume these options, see [Recognition Pipeline and Engine Selection (`TesseractOcr` & `OCRConfig`)](2-recognition-pipeline-and-engine-selection-tesseractocr-and-ocrconfig). To see how the Vision options (`recognition_level`, `uses_language_correction`) are consumed natively, continue to [Apple Platforms Engine: Shared Swift Implementation, SwiftyTesseract, and Vision Threading](6-apple-platforms-engine-shared-swift-implementation-swiftytesseract-and-vision-threading); for the Android `applyOptions` path in context, see [Android Engine: `Tesseract4Android` Integration and Threaded `RecognitionRunner`](7-android-engine-tesseract4android-integration-and-threaded-recognitionrunner).