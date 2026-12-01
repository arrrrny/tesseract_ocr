The Apple engine of this plugin is not two implementations but **one Swift file compiled twice**. `Sources/tesseract_ocr/SwiftTesseractOcrPlugin.swift` is the single source of truth for iOS and macOS; each platform's podspec reaches it through a `../` glob, and each platform's `Classes/` directory holds only a four-line Objective-C shim whose sole job is to carry the plugin class name the generated registrant imports. Inside that file, three compile-time axes decide what the engine *is*: which Flutter module is imported, whether SwiftyTesseract (and therefore libtesseract) is available at all, and whether Apple Vision exists on the target OS. This page documents that topology, the channel contract the Swift plugin honours, the threading rules that keep `FlutterResult` single-shot and off the platform thread, and the source-invariant test gates that substitute for a compile step this repository cannot run.

Sources: [SwiftTesseractOcrPlugin.swift](Sources/tesseract_ocr/SwiftTesseractOcrPlugin.swift#L1-L20), [tesseract_ocr.podspec](macos/tesseract_ocr.podspec#L17-L23), [Package.swift](Package.swift#L13-L33)

## Shared-Source Topology: One File, Two Podspecs, Two Shims

The diagram below shows the resolution chain from a Flutter build to a compiled Swift class. Read it left to right: the app's platform directory declares a plugin class name, the podspec for that directory globs the shared `Sources/` tree, and the shim forwards registration into the shared Swift class.

```mermaid
flowchart TD
    subgraph App["Host app"]
        R1["generated registrant<br/>imports TesseractOcrPlugin"]
    end
    subgraph iOS["ios/"]
        P1["tesseract_ocr.podspec<br/>source_files = ../Sources/.../*.swift"]
        S1["Classes/TesseractOcrPlugin.m<br/>(Flutter)"]
    end
    subgraph MacOS["macos/"]
        P2["tesseract_ocr.podspec<br/>source_files = ../Sources/.../*.swift"]
        S2["Classes/TesseractOcrPlugin.m<br/>(FlutterMacOS)"]
    end
    subgraph Shared["Sources/tesseract_ocr/"]
        SW["SwiftTesseractOcrPlugin.swift<br/>class SwiftTesseractOcrPlugin"]
    end
    R1 --> S1
    R1 --> S2
    P1 --> SW
    P2 --> SW
    S1 -->|"registerWithRegistrar:"| SW
    S2 -->|"registerWithRegistrar:"| SW
```

CocoaPods resolves every file pattern **relative to the directory holding the podspec**, which is why both Apple podspecs name the shared tree as `../Sources/tesseract_ocr/*.swift` rather than `Sources/...`. That detail is not cosmetic: an earlier iOS podspec named `Sources/tesseract_ocr/*.swift`, the glob resolved to a nonexistent `ios/Sources/`, and the pod silently compiled only the ObjC shim calling into a Swift class that was never built — a failure that surfaces as a missing symbol at app link time, not at `pod install`. The macOS podspec's comment records the mirror-image history: a macOS-only `TesseractOcrPlugin.swift` drove the `tesseract` command-line binary through `Foundation.Process`, drifted from the iOS copy, and shipped compile errors twice before being deleted.

Sources: [tesseract_ocr.podspec](ios/tesseract_ocr.podspec#L15-L25), [tesseract_ocr.podspec](macos/tesseract_ocr.podspec#L17-L24), [podspec_sources_test.dart](test/podspec_sources_test.dart#L5-L19)

| Concern | iOS | macOS |
|---|---|---|
| Podspec | `ios/tesseract_ocr.podspec` | `macos/tesseract_ocr.podspec` |
| Flutter module dependency | `Flutter` | `FlutterMacOS` |
| Swift source | `../Sources/tesseract_ocr/*.swift` | `../Sources/tesseract_ocr/*.swift` (identical) |
| Shim import | `<Flutter/Flutter.h>` | `<FlutterMacOS/FlutterMacOS.h>` |
| Deployment target | iOS 14.0 (podspec), iOS 11.0 (SPM manifest) | macOS 10.13 (both) |
| Linked frameworks | `Foundation`, `UIKit`, `Vision` | `Foundation`, `AppKit` (no Vision) |
| Privacy manifest | `Resources/PrivacyInfo.xcprivacy` | `Resources/PrivacyInfo.xcprivacy` (resource bundle) |
| Vision engine | available | rejected with `UNSUPPORTED_ENGINE` |

Sources: [tesseract_ocr.podspec](ios/tesseract_ocr.podspec#L20-L29), [tesseract_ocr.podspec](macos/tesseract_ocr.podspec#L23-L39), [Package.swift](Package.swift#L13-L15)

The plugin registration in `pubspec.yaml` names `TesseractOcrPlugin` for both platforms and deliberately omits `sharedDarwinSource: true`. That flag would make Flutter resolve `<plugin>/darwin/tesseract_ocr.podspec`, a directory this plugin does not ship, so `pod install` would fail with "No podspec found for `tesseract_ocr`" before any pod was considered. Source sharing is achieved through the podspecs instead of through the `darwin/` convention.

Sources: [pubspec.yaml](pubspec.yaml#L28-L43), [tesseract_ocr_test.dart](test/tesseract_ocr_test.dart#L99-L112)

## The Shim Contract and the Swift Entry Point

Both shims are byte-for-byte equivalent apart from the umbrella header: import the generated `tesseract_ocr-Swift.h`, then forward `+registerWithRegistrar:` to `[SwiftTesseractOcrPlugin registerWithRegistrar:registrar]`. The generated registrant only knows the class name declared in `pubspec.yaml`, so the shim exists purely to bridge an Objective-C name onto a Swift class — and the `#import <tesseract_ocr/tesseract_ocr-Swift.h>` line is what makes the Swift class visible to it.

Sources: [TesseractOcrPlugin.m](ios/Classes/TesseractOcrPlugin.m#L1-L8), [TesseractOcrPlugin.h](macos/Classes/TesseractOcrPlugin.h#L5-L10), [TesseractOcrPlugin.m](macos/Classes/TesseractOcrPlugin.m#L1-L7)

On the Swift side, `register(with:)` creates the `tesseract_ocr` `FlutterMethodChannel` on the registrar's messenger, instantiates the plugin, and adds it as the method-call delegate. The class is a plain `NSObject` conforming to `FlutterPlugin` — no singleton, no shared native handle — which is precisely why every recognition constructs and destroys its own `TessBaseAPI` inside its own dispatched closure.

Sources: [SwiftTesseractOcrPlugin.swift](Sources/tesseract_ocr/SwiftTesseractOcrPlugin.swift#L156-L165)

The import block at the top of the file encodes all three platform axes. `FlutterMacOS` is preferred when importable because importing the wrong engine module is a hard compile error on the other platform; `Vision` and `UIKit` sit behind `canImport(UIKit)`; `AppKit` behind `canImport(AppKit)`; and the entire Tesseract surface (`SwiftyTesseract` plus the `libtesseract` C module) behind `canImport(SwiftyTesseract)`.

Sources: [SwiftTesseractOcrPlugin.swift](Sources/tesseract_ocr/SwiftTesseractOcrPlugin.swift#L1-L20)

## Channel Surface: Four Methods, Two Image Forms, One Reply Rule

`handle(_:result:)` dispatches exactly four method names and answers `FlutterMethodNotImplemented` for everything else. Note that `getPlatformVersion` — still declared in the Dart platform interface — is **not** implemented here; the Apple engine exposes no such method.

Sources: [SwiftTesseractOcrPlugin.swift](Sources/tesseract_ocr/SwiftTesseractOcrPlugin.swift#L167-L180), [tesseract_ocr_method_channel.dart](lib/tesseract_ocr_method_channel.dart#L12-L17)

| Channel method | Arguments read | Success reply | Failure codes |
|---|---|---|---|
| `extractText` | `imageBytes` \| `imagePath`, `language`, `tessData`, `config`/`options`, `engine` | UTF-8 `String` | `INVALID_ARGUMENTS`, `MISSING_IMAGE_PATH`, `INVALID_PATH`, `IMAGE_LOAD_FAILED`, `TESSDATA_NOT_FOUND`, `UNSUPPORTED_ENGINE`, `OCR_INIT_FAILED`, `OCR_TIMEOUT`, `OCR_PROCESS_ERROR`, `OCR_NO_RESULTS`, `NOT_SUPPORTED` |
| `extractHocr` | same as above | hOCR `String` | same, plus `UNSUPPORTED_ENGINE` when Vision is selected |
| `detectOrientationScript` | `imagePath`, `language`, `tessData`, `options`, `engine` | `Map` of `orientation` / `orientation_conf` / `script` / `script_conf` | `INVALID_ARGUMENTS`, `MISSING_IMAGE_PATH`, `INVALID_PATH`, `IMAGE_LOAD_FAILED`, `TESSDATA_NOT_FOUND`, `UNSUPPORTED_ENGINE`, `OCR_INIT_FAILED`, `OSD_TIMEOUT`, `OSD_FAILED`, `NOT_SUPPORTED` |
| `isSupported` | none | `Bool` (`true` iff SwiftyTesseract is compiled in) | — |

Sources: [SwiftTesseractOcrPlugin.swift](Sources/tesseract_ocr/SwiftTesseractOcrPlugin.swift#L182-L242), [SwiftTesseractOcrPlugin.swift](Sources/tesseract_ocr/SwiftTesseractOcrPlugin.swift#L244-L299), [osd_result.dart](lib/osd_result.dart#L38-L53)

The image source is normalised once, at the top of `handleExtract`, into an `OcrImageSource` enum carrying either a `path` or `Data`. Bytes win when both are present; a call with neither is `MISSING_IMAGE_PATH` rather than an empty recognition. The enum's `loadData()` reads the file for the path case and returns the bytes unchanged otherwise, and its `description` renders either `path: …` or `N bytes` so that error messages name the source the caller actually passed.

Sources: [SwiftTesseractOcrPlugin.swift](Sources/tesseract_ocr/SwiftTesseractOcrPlugin.swift#L121-L154), [SwiftTesseractOcrPlugin.swift](Sources/tesseract_ocr/SwiftTesseractOcrPlugin.swift#L258-L275)

Two arguments are read with a fallback that matters for compatibility: `rawConfig` is `args["config"]` when present but falls back to `args` itself, so a caller that spreads options at the top level still reaches the engine. `language` defaults to `eng` for OCR and to `osd` for orientation detection, the latter because the `osd` model's legacy templates are what `TessBaseAPIDetectOrientationScript` needs.

Sources: [SwiftTesseractOcrPlugin.swift](Sources/tesseract_ocr/SwiftTesseractOcrPlugin.swift#L277-L279), [SwiftTesseractOcrPlugin.swift](Sources/tesseract_ocr/SwiftTesseractOcrPlugin.swift#L213-L219)

## Engine Routing as Conditional Compilation

Engine selection on Apple is resolved **twice**: once at compile time (what the binary can do) and once at call time (what the caller asked for). The flow below shows the call-time decision; every leaf is additionally gated by the availability of SwiftyTesseract, and the Vision leaf by `canImport(UIKit) && !os(macOS)`.

```mermaid
flowchart TD
    A["handle(extractText / extractHocr)"] --> B{"imageBytes or imagePath?"}
    B -- neither --> E1["MISSING_IMAGE_PATH"]
    B -- one --> C{"isHocr && engine == vision?"}
    C -- yes --> E2["UNSUPPORTED_ENGINE<br/>(Vision emits no hOCR)"]
    C -- no --> D{"engine string == 'vision'?"}
    D -- "yes, iOS + SwiftyTesseract" --> V["performVisionOCR"]
    D -- "yes, macOS or no SwiftyTesseract" --> E3["UNSUPPORTED_ENGINE"]
    D -- "no (tesseract / defaultEngine / absent)" --> T{"SwiftyTesseract available?"}
    T -- no --> E4["NOT_SUPPORTED"]
    T -- yes --> W["performTesseractOCR"]
```

The routing rule is deliberately narrow: **only the literal string `vision` selects Vision**. Every other value — including `defaultEngine`, which the Dart layer sends for the historical default — stays on Tesseract, so an iOS caller that omits `engine` keeps its `tessData`, languages and options instead of being silently downgraded to Vision's four-language set. hOCR plus Vision is rejected before any image is loaded rather than answered with empty output.

Sources: [SwiftTesseractOcrPlugin.swift](Sources/tesseract_ocr/SwiftTesseractOcrPlugin.swift#L281-L299), [SwiftTesseractOcrPlugin.swift](Sources/tesseract_ocr/SwiftTesseractOcrPlugin.swift#L301-L342), [tesseract_ocr.dart](lib/tesseract_ocr.dart#L165-L172)

A second, subtler routing table lives inside `performTesseractOCR`, where the same `engine` string is mapped onto SwiftyTesseract's `EngineMode` — a typealias of `TessOcrEngineMode` whose cases are `tesseractOnly`, `lstmOnly`, `tesseractLstmCombined` and `default`. `"tesseract"` maps to `.tesseractOnly`, an absent `engine` key maps to `.lstmOnly`, anything unrecognised maps to `.default`, and `"vision"` reaching this function on a non-iOS target is `UNSUPPORTED_ENGINE`. The invariant that `.defaultEngine` does not exist as an enum case is pinned by a source test, because that mistake is a compile error only on a machine that actually builds the pod.

Sources: [SwiftTesseractOcrPlugin.swift](Sources/tesseract_ocr/SwiftTesseractOcrPlugin.swift#L556-L580), [tesseract_ocr_test.dart](test/tesseract_ocr_test.dart#L145-L159)

## Vision Path: Option Narrowing and the Threading Contract

`VisionOcrOptions` is the Vision engine's entire configuration surface, and it is guarded by `#if canImport(UIKit) && canImport(SwiftyTesseract) && !os(macOS)` — the same guard its only consumer uses. That co-location is mandatory: `import Vision` sits behind `canImport(UIKit)`, and the macOS podspec links no Vision, so a type naming `VNRequestTextRecognitionLevel` outside the guard would make the shared file uncompilable for the macOS pod that now builds it.

Sources: [SwiftTesseractOcrPlugin.swift](Sources/tesseract_ocr/SwiftTesseractOcrPlugin.swift#L22-L48), [tesseract_ocr.podspec](macos/tesseract_ocr.podspec#L39)

`resolve(_:)` accepts exactly two keys — `recognition_level` (`fast` / `accurate`, case- and whitespace-insensitive) and `uses_language_correction` — and collects **every other key into `ignoredKeys`** rather than coercing it. A value of the wrong type is ignored too: `boolValue` accepts a real `Bool`, an `NSNumber`, or the strings `true`/`false`, and returns `nil` for anything else, because guessing a boolean from an arbitrary string is how an option silently changes meaning. The caller-visible consequence is a `print` line naming the dropped keys, emitted before any image work begins.

Sources: [SwiftTesseractOcrPlugin.swift](Sources/tesseract_ocr/SwiftTesseractOcrPlugin.swift#L55-L118), [SwiftTesseractOcrPlugin.swift](Sources/tesseract_ocr/SwiftTesseractOcrPlugin.swift#L352-L363), [ocr_engine_config.dart](lib/ocr_engine_config.dart#L35-L39)

Threading is where the Vision path differs most from the Tesseract one, and the sequence below is the contract the test suite pins. `handle()` runs on the **platform (main) thread** because the plugin is a method-call delegate; `VNImageRequestHandler.perform` therefore must not be called there, or the whole recognition freezes the UI.

```mermaid
sequenceDiagram
    participant Main as Platform thread (handle)
    participant Global as DispatchQueue.global(.userInitiated)
    participant Vision as Vision internal queue
    Main->>Main: resolve options, build UIImage, guard cgImage
    Main->>Global: requestHandler.perform([request])
    Global->>Vision: VNRecognizeTextRequest work
    Vision-->>Vision: completion closure runs here
    Vision->>Main: DispatchQueue.main.async { result(...) }
    Note over Global: thrown perform error also hops to main
```

Three properties are enforced: the `perform` call sits inside a `.async` block whose receiver is **not** `main`; every `result(...)` reachable from an off-platform region (the dispatched `perform` and the `VNRecognizeTextRequest` trailing closure) is nested inside `DispatchQueue.main.async`; and the request completion captures no `self`, so there is no weak capture that could drop the reply if the plugin deallocates. The synchronous image-load guard deliberately answers on the platform thread already and is excluded from the off-platform set.

Sources: [SwiftTesseractOcrPlugin.swift](Sources/tesseract_ocr/SwiftTesseractOcrPlugin.swift#L384-L447), [ios_vision_ocr_threading_test.dart](test/ios_vision_ocr_threading_test.dart#L5-L61), [ios_vision_ocr_threading_test.dart](test/ios_vision_ocr_threading_test.dart#L97-L121)

Language handling branches on OS version: iOS 16+ sets `automaticallyDetectsLanguage = true`, while older systems get an explicit `recognitionLanguages` list derived from substring matches on the requested language (`fra` → `fr-FR`, `deu` → `de-DE`, `spa` → `es-ES`, default `en-US`). Recognition output is the top candidate of each observation joined by newlines; an empty observation array is `OCR_NO_RESULTS`, a thrown perform is `OCR_PROCESS_ERROR`, and a request-level error is `OCR_ERROR`.

Sources: [SwiftTesseractOcrPlugin.swift](Sources/tesseract_ocr/SwiftTesseractOcrPlugin.swift#L400-L433), [SwiftTesseractOcrPlugin.swift](Sources/tesseract_ocr/SwiftTesseractOcrPlugin.swift#L435-L447)

Because there is no XCTest target for the plugin sources — the example app's `RunnerTests` folder is not part of `Runner.xcodeproj` — the threading contract is asserted against the Swift **source text**. The test masks comments and string literals (preserving offsets, and handling Swift's nested block comments and `\(…)` interpolation) so that a brace inside a comment cannot truncate a block and silently degrade every assertion built on it.

Sources: [ios_vision_ocr_threading_test.dart](test/ios_vision_ocr_threading_test.dart#L64-L96), [ios_vision_ocr_threading_test.dart](test/ios_vision_ocr_threading_test.dart#L202-L253)

## Tesseract Path: Handle Lifetime, Single-Shot Reply, and the 30-Second Watchdog

`performTesseractOCR` is the in-process engine shared by iOS and macOS. Its structure is a sequence of guards followed by one dispatched closure that owns the native handle end to end. The ordering is load-bearing: `TessBaseAPICreate`, `TessBaseAPIInit2`, use, `TessBaseAPIEnd` and `TessBaseAPIDelete` all live **inside** the closure, because a function-scope `defer` would fire as soon as the outer function returned and delete the handle before the async block touched it — a use-after-free that no compiler warns about.

Sources: [SwiftTesseractOcrPlugin.swift](Sources/tesseract_ocr/SwiftTesseractOcrPlugin.swift#L582-L631)

Before any of that, three guards run: a shell-metacharacter check on path sources only (`; | & $ \` \n \r` → `INVALID_PATH`, never applied to bytes, which never reach a shell), the byte load (`IMAGE_LOAD_FAILED`), and the tessdata preflight. `validateTessData` splits the language on `+`, then probes only Dart-provided candidates — the `tessData` directory itself and its `tessdata` subdirectory — because `Bundle.main.resourceURL/tessdata` never exists in a real Flutter app. A candidate is accepted only when **every** requested `<lang>.traineddata` is present; otherwise the call fails with `TESSDATA_NOT_FOUND` naming the missing files, which is what keeps the plugin away from SwiftyTesseract's own `fatalError` on physical devices.

Sources: [SwiftTesseractOcrPlugin.swift](Sources/tesseract_ocr/SwiftTesseractOcrPlugin.swift#L512-L554), [SwiftTesseractOcrPlugin.swift](Sources/tesseract_ocr/SwiftTesseractOcrPlugin.swift#L451-L502)

Two mechanisms make the reply safe. `completeOnce` wraps `result` in an `NSLock` plus a `didComplete` flag, so the 30-second `DispatchWorkItem` watchdog and the real recognition result can race without ever calling `FlutterResult` twice — a second call crashes the app. Every early return after the watchdog is armed cancels it (`timeoutWorkItem.cancel()`), and every path hops to `DispatchQueue.main.async` before answering. The queue itself is a private serial `DispatchQueue(label: "com.tesseract.ocr", qos: .userInitiated)`, created per call.

Sources: [SwiftTesseractOcrPlugin.swift](Sources/tesseract_ocr/SwiftTesseractOcrPlugin.swift#L588-L602), [SwiftTesseractOcrPlugin.swift](Sources/tesseract_ocr/SwiftTesseractOcrPlugin.swift#L637-L646), [SwiftTesseractOcrPlugin.swift](Sources/tesseract_ocr/SwiftTesseractOcrPlugin.swift#L661-L680)

Image hand-off is entirely through the libtesseract C API: `withUnsafeBytes` yields an `UnsafeRawBufferPointer` whose base address is optional, so the code binds memory explicitly with `assumingMemoryBound(to: UInt8.self)` before calling `pixReadMem` (which copies, so the buffer's lifetime only needs to cover the call), then `pixDestroy` in a `defer`. `TessBaseAPISetImage2` is followed by a resolution floor — a source Y resolution below 70 DPI is raised to 300 — and output format is selected by `isHocr ? TessBaseAPIGetHOCRText(api, 0) : TessBaseAPIGetUTF8Text(api)`, with `TessDeleteText` freeing either.

Sources: [SwiftTesseractOcrPlugin.swift](Sources/tesseract_ocr/SwiftTesseractOcrPlugin.swift#L648-L698), [tesseract_ocr_test.dart](test/tesseract_ocr_test.dart#L168-L186)

Caller options reach the engine through `applyTesseractVariables`, shared by the OCR and OSD paths so both honour `OCRConfig.options` identically: strings verbatim, `Bool` as `"1"`/`"0"`, `NSNumber` through `stringValue`, anything else stringified, each handed to `TessBaseAPISetVariable`.

Sources: [SwiftTesseractOcrPlugin.swift](Sources/tesseract_ocr/SwiftTesseractOcrPlugin.swift#L705-L726), [ocr_options_test.dart](test/ocr_options_test.dart#L207-L213)

## OSD Path: macOS Parity and Its Own Watchdog

`detectOrientationScript` is refused outright for Vision (`UNSUPPORTED_ENGINE` — Vision has no orientation and script detection) and otherwise runs `performTesseractOsd` under the same `canImport(SwiftyTesseract)` guard, replying `NOT_SUPPORTED` when the engine is absent. This is the path that gave macOS OSD: the pre-migration macOS plugin answered `UNSUPPORTED_OSD` because a command-line engine cannot return a structured result, and the source test now asserts the shared file contains no `UNSUPPORTED_OSD` at all.

Sources: [SwiftTesseractOcrPlugin.swift](Sources/tesseract_ocr/SwiftTesseractOcrPlugin.swift#L201-L233), [osd_test.dart](test/osd_test.dart#L349-L368)

The OSD closure mirrors the OCR one-for-one — same `completeOnce` lock, same handle-inside-closure rule, same `pixReadMem` binding, same main-queue hop — with two differences. The handle is always initialised with `.default` engine mode, and `TessBaseAPIDetectOrientationScript` has no watchdog of its own, so the identical 30-second `DispatchWorkItem` is armed here and answers `OSD_TIMEOUT` instead of parking the caller's future forever. The returned map uses the keys `orientation`, `orientation_conf`, `script`, `script_conf`, which `OsdResult.fromMap` coerces defensively; a non-detection is `OSD_FAILED` with a hint to bundle a legacy-capable model such as `osd.traineddata`.

Sources: [SwiftTesseractOcrPlugin.swift](Sources/tesseract_ocr/SwiftTesseractOcrPlugin.swift#L764-L823), [SwiftTesseractOcrPlugin.swift](Sources/tesseract_ocr/SwiftTesseractOcrPlugin.swift#L846-L879), [osd_result.dart](lib/osd_result.dart#L33-L45)

## Dependency Chain: SwiftyTesseract401 and the Uncommitted xcframework

The Apple engine's native core arrives through a three-pod chain that exists because upstream SwiftyTesseract 4.0.1 dropped CocoaPods in favour of SwiftPM. `tesseract_ocr.podspec` depends on `SwiftyTesseract401`, a vendored podspec that pins the GitHub `4.0.1` tag, declares `s.module_name = 'SwiftyTesseract'`, and splits its frameworks per platform (`UIKit` on iOS, `AppKit` on macOS) so the macOS build never links UIKit.

Sources: [tesseract_ocr.podspec](ios/tesseract_ocr.podspec#L22-L23), [SwiftyTesseract401.podspec](ios/SwiftyTesseract401.podspec#L1-L24), [CUSTOM_PODS_README.md](CUSTOM_PODS_README.md#L5-L12)

The `module_name` is not incidental: the shared source guards on `canImport(SwiftyTesseract)`, and a pod named `SwiftyTesseract401` would otherwise build a module named `SwiftyTesseract401`, leaving the Tesseract engine permanently unavailable on the CocoaPods path. A dedicated test asserts the module name for exactly that reason.

Sources: [SwiftyTesseract401.podspec](ios/SwiftyTesseract401.podspec#L4), [ios_cocoapods_arm64_simulator_test.dart](test/ios_cocoapods_arm64_simulator_test.dart#L81-L92)

`SwiftyTesseract401` in turn depends on `libtesseract`, pinned to `~> 0.2.0`. The pin is a binary-contract decision: the unrelated trunk pod `libtesseract` 0.0.2 sets `EXCLUDED_ARCHS[sdk=iphonesimulator*] = arm64` on both the pod target and the user target, so an unversioned dependency would force every consuming app to exclude the Apple Silicon simulator slice. Only the 0.2.x xcframework line ships that slice, and a repo-wide test rejects any podspec or Podfile that excludes a simulator architecture.

Sources: [SwiftyTesseract401.podspec](ios/SwiftyTesseract401.podspec#L26-L33), [ios_cocoapods_arm64_simulator_test.dart](test/ios_cocoapods_arm64_simulator_test.dart#L5-L12), [ios_cocoapods_arm64_simulator_test.dart](test/ios_cocoapods_arm64_simulator_test.dart#L142-L157)

The binary itself is deliberately **not committed**. `ios/libtesseract.podspec` resolves `libtesseract.xcframework` via `File.expand_path(…, __dir__)` — the plugin's own `ios/` directory, because that is where CocoaPods consumes the pod from by `:path` — and `raise`s a multi-line, remediation-bearing message when it is absent. CocoaPods silently drops a vendored framework it cannot find, which otherwise resurfaces far from its cause as a link error or `Couldn't find module`.

Sources: [libtesseract.podspec](ios/libtesseract.podspec#L10-L37), [ios_cocoapods_arm64_simulator_test.dart](test/ios_cocoapods_arm64_simulator_test.dart#L111-L140)

Both example Podfiles wire the chain: iOS references `SwiftyTesseract401` by `:podspec` and `libtesseract` by `:path` inside the `Runner` target, and macOS declares the same two pods pointing at the plugin's `ios/` directory. Neither uses `EXCLUDED_ARCHS`.

Sources: [Podfile](ios/Podfile#L30-L40), [Podfile](example/macos/Podfile#L1-L11)

## Verification Without a Compiler

Nothing in this repository compiles the Apple plugin, and the CI comments state why precisely: `swift build` cannot resolve the `Flutter` module; `pod lib lint` cannot consume a sibling local podspec through `--sources`; and `flutter build ios` fails on a fresh checkout because the vendored `libtesseract` path pod needs an uncommitted binary. The compensating strategy is a **source-invariant gate** — structural assertions over the Swift text, the podspecs and the Podfiles — run by `flutter test` on Linux.

Sources: [ci.yml](.github/workflows/ci.yml#L34-L49), [ci.yml](.github/workflows/ci.yml#L50-L80)

| Gate | File | What it pins |
|---|---|---|
| Podspec glob resolution | `podspec_sources_test.dart` | every `source_files` / `public_header_files` pattern expands to ≥1 real file; both Apple pods compile `../Sources/tesseract_ocr/*.swift` |
| arm64 simulator + module wiring | `ios_cocoapods_arm64_simulator_test.dart` | `module_name = SwiftyTesseract`, `libtesseract ~> 0.2.0`, loud `raise` on missing binary, no `EXCLUDED_ARCHS`, every `canImport` module provided by a podspec or the system |
| Vision threading | `ios_vision_ocr_threading_test.dart` | `perform` off the platform thread; every off-platform `result(...)` inside `DispatchQueue.main.async` |
| macOS source parity | `macos_plugin_source_test.dart` | shared source compiled, shim forwards registration, no `Process()` spawn, every Vision symbol inside a Vision guard, legacy macOS plugin deleted |
| Swift invariants | `tesseract_ocr_test.dart` | `validateTessData` present, `.default` (not `.defaultEngine`), handle created/released inside the dispatched closure, explicit `UInt8` binding, hOCR branch |
| OSD + bytes contract | `osd_test.dart`, `image_bytes_test.dart` | `TessBaseAPIDetectOrientationScript` wired, no `UNSUPPORTED_OSD`, `UIImage(data:)` for the bytes path |

Sources: [podspec_sources_test.dart](test/podspec_sources_test.dart#L111-L154), [macos_plugin_source_test.dart](test/macos_plugin_source_test.dart#L120-L161), [tesseract_ocr_test.dart](test/tesseract_ocr_test.dart#L126-L186), [image_bytes_test.dart](test/image_bytes_test.dart#L256-L268)

The macOS gate's most valuable assertion is the one no podspec check can express: it walks the conditional-directive stack at every line naming `VNRequestTextRecognitionLevel`, `VNRecognizeTextRequest`, `VNImageRequestHandler` or `UIImage`, and requires the guard stack to be non-empty and Vision-side. An empty stack is the unguarded case, and `every` over an empty collection is vacuously true — so the test explicitly rejects it.

Sources: [macos_plugin_source_test.dart](test/macos_plugin_source_test.dart#L30-L63), [macos_plugin_source_test.dart](test/macos_plugin_source_test.dart#L138-L161)

## Next Steps

- For how the Dart layer decides between `OCREngine.vision`, `OCREngine.tesseract` and `OCREngine.defaultEngine` before the channel is ever crossed — including the macOS and Web `UnsupportedError` guards — read [Recognition Pipeline and Engine Selection (`TesseractOcr` & `OCRConfig`)](2-recognition-pipeline-and-engine-selection-tesseractocr-and-ocrconfig).
- For the option keys the Swift `applyTesseractVariables` and `VisionOcrOptions.resolve` consume, and how PSM/OEM are normalised per engine, see [Tuning Engine Parameters (`TesseractConfig`, `PageSegmentationMode`, and `OcrOptionSpec`)](3-tuning-engine-parameters-tesseractconfig-pagesegmentationmode-and-ocroptionspec).
- For the Dart-side preflight that produces the `tessData` path `validateTessData` then re-verifies, continue to [Traineddata Asset Resolution, Preflight Validation, and Error Handling](4-traineddata-asset-resolution-preflight-validation-and-error-handling).
- For the contrasting engine on the other mobile platform, see [Android Engine: `Tesseract4Android` Integration and Threaded `RecognitionRunner`](7-android-engine-tesseract4android-integration-and-threaded-recognitionrunner).
- For the full error-code catalogue and a per-platform troubleshooting matrix (including `OCR_TIMEOUT`, `OSD_TIMEOUT` and `TESSDATA_NOT_FOUND`), see [Error Code Reference and Cross-Platform Troubleshooting Matrix](10-error-code-reference-and-cross-platform-troubleshooting-matrix).