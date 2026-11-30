Every failure in this plugin arrives as a **named error code**, never as a silent empty string. That design decision matters more than any individual code: an OCR pipeline that returns `''` on a missing language pack looks identical to a blank page, and you would spend hours debugging the wrong layer. Instead, the plugin validates what it can before touching a native engine, and each native engine reports its own failures through the same Flutter method channel. This page is the complete inventory of those codes, the platform that raises each one, and the fix each one asks for. You do not need to read the native sources to use it — start from the code in your stack trace and follow the table.

Sources: [tessdata_assets.dart](lib/src/tessdata_assets.dart#L1-L34), [tesseract_ocr.dart](lib/tesseract_ocr.dart#L61-L179)

## How an Error Reaches Your App

Errors originate at three distinct layers, and knowing which layer failed tells you which file to open. The Dart layer runs first and rejects configuration mistakes without spending a method-channel round trip. The tessdata resolver runs second and refuses an unusable language directory before any engine is asked to initialize. Only then does the call cross the channel into a native plugin, which reports engine-level failures using the same `PlatformException` type on the Dart side.

```mermaid
flowchart TD
    A["TesseractOcr.extractText / extractHocr / detectOrientationAndScript"] --> B{"Dart pre-flight"}
    B -->|"empty path / bytes"| E1["ArgumentError"]
    B -->|"hOCR+Vision, Vision on Web/macOS, OSD+Vision"| E2["UnsupportedError"]
    B -->|"file missing"| E3["ArgumentError: Image file does not exist"]
    B --> C{"Tessdata resolver"}
    C -->|"config / asset problem"| E4["tessdata-config-invalid / tessdata-asset-invalid"]
    C -->|"device directory unusable"| E5["tessdata-path-invalid"]
    C --> D["MethodChannel('tesseract_ocr')"]
    D --> F["Native plugin: Android / Apple / Linux / Windows / Web"]
    F -->|"engine failure"| E6["PlatformException with engine code"]
    F -->|"null map on OSD"| E7["OSD_NO_RESULT"]
```

The pre-flight layer is deliberately strict. An empty `imagePath`, a zero-length `Uint8List`, or a path that does not exist on disk is rejected in Dart, because the native engines disagree about how to report such an input and a uniform answer is more useful than a platform-specific one. The engine combinations that cannot possibly work — hOCR with Apple Vision, Vision on Web or macOS, OSD with Vision — are refused the same way, with `UnsupportedError` rather than a channel error, since no native code is ever reached.

Sources: [tesseract_ocr.dart](lib/tesseract_ocr.dart#L61-L71), [tesseract_ocr.dart](lib/tesseract_ocr.dart#L85-L139), [tesseract_ocr.dart](lib/tesseract_ocr.dart#L200-L225)

## Dart Pre-Flight Errors

These are plain Dart errors, not `PlatformException`s, and they never appear in a native log because they never cross the channel. Catch them as `ArgumentError` and `UnsupportedError`.

| Error | Raised when | Fix |
| --- | --- | --- |
| `ArgumentError` (`imagePath`) | `imagePath` is empty or whitespace-only | Pass a real path |
| `ArgumentError` (`imagePath`) | The file at `imagePath` does not exist (non-Web) | Verify the path; check the file was written before the call |
| `ArgumentError` (`bytes`) | `extractTextFromBytes` received an empty `Uint8List` | Pass the encoded image bytes |
| `UnsupportedError` | `extractHocr` combined with `OCREngine.vision` | Use `OCREngine.tesseract` — Vision produces no hOCR |
| `UnsupportedError` | `OCREngine.vision` on Web | Use `OCREngine.tesseract` or `defaultEngine` |
| `UnsupportedError` | `OCREngine.vision` on macOS | Use `OCREngine.tesseract` or `defaultEngine` |
| `UnsupportedError` | `detectOrientationAndScript` with `OCREngine.vision` | Use the Tesseract engine — Vision has no OSD |
| `OSD_NO_RESULT` (`PlatformException`) | The OSD call returned a null map | Treat as a detection failure; verify a legacy-capable model such as `osd.traineddata` is bundled |

Note the asymmetry in the Vision rules: `OCREngine.defaultEngine` resolves to Vision on iOS but to Tesseract everywhere else, so `defaultEngine` is always safe to pass while an explicit `vision` is not.

Sources: [tesseract_ocr.dart](lib/tesseract_ocr.dart#L104-L139), [tesseract_ocr.dart](lib/tesseract_ocr.dart#L254-L268), [ocr_engine_config.dart](lib/ocr_engine_config.dart#L8-L19)

## Tessdata Packaging Codes

The three tessdata codes are the ones beginners hit most often, and they are also the most actionable: each names the offending file and the `pubspec.yaml` declaration that should carry it. They exist because a tessdata directory that is missing a declared `.traineddata` — or holds a truncated one — makes Tesseract initialize on nothing and return garbage while the path still looks valid. Failing loudly is the fix for that class of bug.

| Code | Layer | Meaning | Fix |
| --- | --- | --- | --- |
| `tessdata-config-invalid` | Dart | `assets/tessdata_config.json` is absent, not valid JSON, not an object, has no non-empty `files` array, or lists a non-flat name such as `sub/eng.traineddata` | Make it `{"files": ["eng.traineddata"]}` and declare it under `flutter: assets:` |
| `tessdata-asset-invalid` | Dart | A `.traineddata` listed in the config is not in the bundle, is 0 bytes, or cannot be read | Declare each file individually in `pubspec.yaml`, then `flutter clean && flutter pub get` |
| `tessdata-path-invalid` | Dart + Android | A caller-supplied `tessDataPath` is missing, is not a directory, lacks a needed `.traineddata`, holds a 0-byte one, or (Android) is a direct-layout directory not named `tessdata` | Download the missing files into it, delete and re-download a 0-byte one, or drop the override |

`tessdata-path-invalid` is intentionally shared between Dart and Android so that a caller of `extractText` switches on one code for every tessdata refusal, regardless of which layer caught it. The message always names the directory, the missing files, and both accepted layouts.

Sources: [tessdata_assets.dart](lib/src/tessdata_assets.dart#L16-L79), [tessdata_assets.dart](lib/src/tessdata_assets.dart#L87-L101), [io_helper_io.dart](lib/src/io_helper_io.dart#L25-L67), [RecognitionRunner.java](android/src/main/java/io/paratoner/tesseract_ocr/RecognitionRunner.java#L36-L42)

## Engine and Runtime Codes by Platform

Once pre-flight passes, each native plugin reports failures with its own vocabulary. The same underlying condition often has a different code per platform, which is the single most common source of confusion when a bug report from one platform does not reproduce on another.

| Condition | Android | iOS / macOS | Linux | Windows | Web |
| --- | --- | --- | --- | --- | --- |
| Bad/missing channel arguments | `INVALID_ARGUMENT` | `INVALID_ARGUMENTS` / `MISSING_IMAGE_PATH` | `MISSING_PARAMS` | `INVALID_ARGUMENTS` / `MISSING_IMAGE_PATH` | `INVALID_ARGUMENTS` / `MISSING_PARAMS` |
| Unsafe characters in image path | not checked | `INVALID_PATH` | `INVALID_PATH` | `INVALID_PATH` | not applicable |
| Language data unusable | `INIT_ERROR` | `TESSDATA_NOT_FOUND` | `TESSDATA_NOT_FOUND` | `TESSDATA_NOT_FOUND` | `TESSDATA_NOT_FOUND` |
| Native handle could not be created | `NATIVE_ERROR` | `OCR_INIT_FAILED` | `OCR_INIT_FAILED` | `OCR_INIT_FAILED` | `TESSERACT_JS_NOT_AVAILABLE` |
| Image could not be decoded | `RECOGNITION_ERROR` | `IMAGE_LOAD_FAILED` | `IMAGE_LOAD_FAILED` | `IMAGE_LOAD_FAILED` | `OCR_PROCESS_ERROR` |
| Recognition itself failed | `RECOGNITION_ERROR` | `OCR_PROCESS_ERROR` / `OCR_ERROR` (Vision) | `OCR_PROCESS_ERROR` | `OCR_PROCESS_ERROR` | `OCR_PROCESS_ERROR` |
| No text found | empty string | `OCR_NO_RESULTS` (Vision) | `OCR_NO_RESULTS` | `OCR_NO_RESULTS` | empty string |
| Engine requested is unavailable | `UNSUPPORTED_OSD` (OSD only) | `UNSUPPORTED_ENGINE` / `NOT_SUPPORTED` | `UNSUPPORTED_ENGINE` | `UNSUPPORTED_ENGINE` | `UNSUPPORTED_ENGINE` |
| OSD detection failed | `UNSUPPORTED_OSD` | `OSD_FAILED` | `OSD_FAILED` / `OSD_UNAVAILABLE` | not implemented | `OCR_PROCESS_ERROR` |
| Operation took too long | not applicable | `OCR_TIMEOUT` / `OSD_TIMEOUT` (30 s) | not applicable | not applicable | not applicable |
| Caller is flooding the engine | `BUSY` | not applicable | not applicable | not applicable | not applicable |
| Plugin detached from the engine | `DETACHED` | not applicable | not applicable | not applicable | not applicable |

Two entries deserve emphasis for beginners. First, **Android reports a missing language pack as `INIT_ERROR`, not `TESSDATA_NOT_FOUND`** — if you are writing cross-platform error handling, handle both. Second, **an empty string is a legitimate success value**: Linux, Windows, and Web return `''` when Tesseract recognizes no text, so never treat "empty result" as an error condition.

Sources: [RecognitionRunner.java](android/src/main/java/io/paratoner/tesseract_ocr/RecognitionRunner.java#L29-L34), [RecognitionRunner.java](android/src/main/java/io/paratoner/tesseract_ocr/RecognitionRunner.java#L204-L316), [SwiftTesseractOcrPlugin.swift](Sources/tesseract_ocr/SwiftTesseractOcrPlugin.swift#L182-L234), [tesseract_ocr_plugin.cc](linux/tesseract_ocr_plugin.cc#L179-L245), [tesseract_ocr_plugin.cpp](windows/tesseract_ocr_plugin.cpp#L304-L370), [tesseract_ocr_web.dart](lib/tesseract_ocr_web.dart#L62-L194)

## Android-Specific Failure Modes

Android carries three codes no other platform has, all of them consequences of the plugin running recognition on a single daemon worker thread rather than on the platform thread.

`BUSY` means the intake queue is full. The runner allows four waiting recognitions; a fifth is refused rather than queued, because an unbounded intake would let a caller that scans faster than OCR completes park one full language-model load per queued item, each with a pending Dart future and no timeout. The fix is to await each call before starting the next, or to throttle your scan loop. `DETACHED` means the plugin lost its engine attachment, typically during teardown or a hot restart; retry after the engine reattaches. `NATIVE_ERROR` covers a failure inside the native bridge itself, including an `UnsatisfiedLinkError` from a missing `.so` — an `Exception` maps to `RECOGNITION_ERROR` instead, so the distinction tells you whether to suspect your build or your input.

Android also answers `detectOrientationScript` with `UNSUPPORTED_OSD` on every call. This is a permanent limitation of the bundled `tesseract4android` 4.8.0 binding, which exposes no OSD result API on `TessBaseAPI` and binds no `DetectOS` in its JNI. It is an explicit error rather than a `MissingPluginException` so that your code can distinguish "this platform cannot do OSD" from "the plugin is not installed".

Sources: [RecognitionRunner.java](android/src/main/java/io/paratoner/tesseract_ocr/RecognitionRunner.java#L44-L83), [RecognitionRunner.java](android/src/main/java/io/paratoner/tesseract_ocr/RecognitionRunner.java#L184-L201), [TesseractOcrPlugin.java](android/src/main/java/io/paratoner/tesseract_ocr/TesseractOcrPlugin.java#L94-L107)

## Web-Specific Failure Modes

The Web build depends on a script that is fetched at runtime, so it has a family of codes with no native equivalent. `TESSERACT_JS_LOAD_FAILED` means the CDN script tag failed to load — the usual cause is a strict Content Security Policy or an offline environment, and the fix is to include `tesseract.min.js` yourself via a `<script>` tag in `web/index.html` before `flutter_bootstrap.js`. `TESSERACT_JS_NOT_AVAILABLE` means the script loaded but `window.Tesseract` is still absent. `INVALID_IMAGE_INPUT` is raised only by the OSD path, and it means the path you passed is neither a bundled asset nor a direct web input (`blob:`, `data:`, `http://`, `https://`); the OCR path keeps a page-URL fallback for served images, but OSD rejects it so a typo surfaces as a bad argument rather than as a decode failure over a 404 page.

A custom `tessDataPath` on Web is treated as a `langPath` URL and passed through untouched, so the bundled-config validation is skipped for it. If you self-host your traineddata there, `TESSDATA_NOT_FOUND` from Web refers to the bundled config, not to your URL.

Sources: [tesseract_ocr_web.dart](lib/tesseract_ocr_web.dart#L101-L131), [tesseract_ocr_web.dart](lib/tesseract_ocr_web.dart#L334-L368), [tesseract_ocr_web.dart](lib/tesseract_ocr_web.dart#L392-L413), [tesseract_ocr_web.dart](lib/tesseract_ocr_web.dart#L451-L467), [io_helper_stub.dart](lib/src/io_helper_stub.dart#L10-L17)

## Troubleshooting Matrix

Work down the left column to the matching symptom, then apply the fix. Every row is a code the plugin actually raises — none are inferred.

| Symptom | Code | Root cause | Fix |
| --- | --- | --- | --- |
| Every call fails immediately, no native log | `tessdata-config-invalid` | Config missing or malformed in the bundle | Author `{"files": ["eng.traineddata"]}`; declare it in `pubspec.yaml` |
| Fails only in release builds | `tessdata-asset-invalid` | Release builds carry only declared assets | List each `.traineddata` explicitly under `flutter: assets:` |
| Works on first run, fails after an update | `tessdata-asset-invalid` | A same-length file from an older build sits on disk | Rebuild; the copy refreshes whenever asset bytes differ |
| Fails only with a downloaded language pack | `tessdata-path-invalid` | Directory lacks the file, or holds a 0-byte one | Download the missing file; delete and re-fetch a truncated one |
| Android only, with `tessDataPath` set | `tessdata-path-invalid` | Direct-layout directory is not named `tessdata` | Point at the parent holding `tessdata/`, or rename the directory |
| Android only, no `tessDataPath` set | `INIT_ERROR` | Language pack not bundled for the requested language | Bundle the `.traineddata` and declare it in the config |
| iOS/macOS, physical device | `TESSDATA_NOT_FOUND` | Preflight found no readable traineddata for the language | Verify the config lists it and the file is in the bundle |
| Linux, fresh distro | `TESSDATA_NOT_FOUND` | No system tessdata for that language | `apt install tesseract-ocr-eng`, or pass `OCRConfig(tessDataPath: ...)` |
| Windows, fresh install | `TESSDATA_NOT_FOUND` | The UB-Mannheim installer ships `eng` only | Install the language, or pass `tessDataPath` |
| Web, offline or strict CSP | `TESSERACT_JS_LOAD_FAILED` | CDN script blocked | Self-host `tesseract.min.js` in `web/index.html` |
| Web, `langPath` typo | `OCR_PROCESS_ERROR` | Worker fetched a 404 page as traineddata | Pass an absolute URL or a bundled asset path |
| Any platform, wrong engine | `UNSUPPORTED_ENGINE` | `OCREngine.vision` outside iOS | Switch to `tesseract` or `defaultEngine` |
| Android, OSD call | `UNSUPPORTED_OSD` | Binding exposes no OSD API | Run OSD on iOS, macOS, Linux, or Web |
| Windows, OSD call | `Unimplemented` / `MissingPluginException` | The Windows plugin implements no OSD handler | Run OSD on a platform that does |
| iOS/macOS, large image | `OCR_TIMEOUT` / `OSD_TIMEOUT` | 30-second watchdog fired | Downscale the image or split the page |
| Android, scan loop | `BUSY` | More than four recognitions queued | Await each call before the next |
| Image path with `;`, `|`, `&`, `$`, backtick, newline | `INVALID_PATH` | Shell metacharacter guard | Pass a path without those characters |
| Bytes that are not a decodable image | `IMAGE_LOAD_FAILED` / `RECOGNITION_ERROR` | Decode failed in the engine | Pass a complete PNG/JPEG encoding |

Sources: [README.md](README.md#L172-L244), [tessdata_assets.dart](lib/src/tessdata_assets.dart#L196-L238), [RecognitionRunner.java](android/src/main/java/io/paratoner/tesseract_ocr/RecognitionRunner.java#L352-L373), [tesseract_ocr_plugin.cc](linux/tesseract_ocr_plugin.cc#L36-L38), [tesseract_ocr_plugin.cpp](windows/tesseract_ocr_plugin.cpp#L407-L449)

## Build and Packaging Failures

Some failures arrive before any error code exists, at build time. These are worth recognizing because they look like plugin bugs and are not.

On Windows, CMake stops with a `FATAL_ERROR` naming the three supported ways to obtain Tesseract and Leptonica (MSYS2, vcpkg, or UB-Mannheim plus `-DTESSERACT_ROOT`). On Linux, `pkg_check_modules` marks both libraries `REQUIRED`, so a missing `-dev` package fails the configure step. On Apple platforms, the `libtesseract` podspec raises a named error at pod-install time when `libtesseract.xcframework` is absent from the plugin's `ios/` directory — this exists specifically because CocoaPods silently drops a vendored framework it cannot find, which would otherwise surface much later as a confusing link error or "Couldn't find module".

Sources: [CMakeLists.txt](windows/CMakeLists.txt#L215-L229), [CMakeLists.txt](linux/CMakeLists.txt#L22-L23), [libtesseract.podspec](ios/libtesseract.podspec#L10-L31)

## Debugging Workflow

When a call fails, the code alone narrows the layer. Use this sequence to avoid reading native source you do not need.

```mermaid
flowchart TD
    S["Catch the error in your app"] --> T{"Error type?"}
    T -->|"ArgumentError / UnsupportedError"| U["Dart pre-flight: fix the argument or engine choice"]
    T -->|"PlatformException"| V{"Code family?"}
    V -->|"tessdata-*"| W["Packaging: pubspec.yaml, config JSON, or the device directory"]
    V -->|"*_NOT_FOUND / INIT_ERROR"| X["Language data: bundle or install the traineddata"]
    V -->|"BUSY / DETACHED"| Y["Android lifecycle: throttle calls, check attachment"]
    V -->|"*_TIMEOUT"| Z["Image size: downscale or split"]
    V -->|"rest"| AA["Engine/input: verify the image encoding and path"]
```

The single most useful habit is to log `error.code` and `error.message` together. The code tells you which layer refused the call; the message names the specific file, directory, or language that caused it, and in the tessdata cases it also prints the exact `pubspec.yaml` snippet that fixes it.

Sources: [tessdata_assets.dart](lib/src/tessdata_assets.dart#L57-L101), [tessdata_assets.dart](lib/src/tessdata_assets.dart#L212-L238), [README.md](README.md#L480-L490)

## Where to Go Next

The error codes on this page are the surface of behavior documented in depth elsewhere. For the validation rules that produce the tessdata codes and the asset-copy lifecycle behind them, read [Traineddata Asset Resolution, Preflight Validation, and Error Handling](4-traineddata-asset-resolution-preflight-validation-and-error-handling). For the engine combinations that produce `UNSUPPORTED_ENGINE` and the Vision-versus-Tesseract decision, read [Recognition Pipeline and Engine Selection (`TesseractOcr` & `OCRConfig`)](2-recognition-pipeline-and-engine-selection-tesseractocr-and-ocrconfig). For the threading model that produces Android's `BUSY` and `DETACHED`, read [Android Engine: `Tesseract4Android` Integration and Threaded `RecognitionRunner`](7-android-engine-tesseract4android-integration-and-threaded-recognitionrunner). For the script-loading codes unique to Web, read [Web Platform Bridge and Tesseract.js Worker Lifecycle](5-web-platform-bridge-and-tesseract-js-worker-lifecycle). To see how these codes are pinned by tests so they cannot drift, read [Unit, Source-Invariant, and End-to-End Integration Testing Strategy](9-unit-source-invariant-and-end-to-end-integration-testing-strategy).