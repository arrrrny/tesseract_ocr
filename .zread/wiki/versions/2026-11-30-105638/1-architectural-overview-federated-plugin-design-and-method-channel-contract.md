The `tesseract_ocr` plugin is engineered as a **federated Flutter plugin** that unifies six distinct platform runtimes—Android, iOS, macOS, Web, Linux, and Windows—behind a single, strongly typed Dart facade. Rather than embedding platform-specific conditional logic inside the Dart API surface, the architecture relies on Flutter's native plugin registration mechanism combined with a unified **Method Channel contract** (`tesseract_ocr`) using `StandardMethodCodec`. This document establishes the architectural topology, the structure of the cross-platform message protocol, the native registration entry points, and the concurrency models that govern how blocking OCR workloads are isolated from platform UI threads.

Sources: [pubspec.yaml](pubspec.yaml#L25-L51), [tesseract_ocr.dart](lib/tesseract_ocr.dart#L1-L30)

## Federated Plugin Topology and Registration

In Flutter's federated plugin model, the root package declares target platforms in `pubspec.yaml` under `flutter.plugin.platforms`, specifying the entry-point class (`pluginClass`), Java/Kotlin package namespace (`package`), or Dart file (`fileName`) that the Flutter tool generates registrant calls against. For `tesseract_ocr`, the manifest registers `io.paratoner.tesseract_ocr.TesseractOcrPlugin` for Android, `TesseractOcrPlugin` for iOS and macOS, `TesseractOcrWeb` (`tesseract_ocr_web.dart`) for Web, `TesseractOcrPlugin` for Linux, and `TesseractOcrPluginCApi` for Windows. Notably, `sharedDarwinSource: true` is deliberately omitted because that flag forces Flutter to look for podspecs and Swift package manifests in a unified `darwin/` directory; instead, iOS (`ios/`) and macOS (`macos/`) maintain separate platform directories and share the Swift implementation via relative source paths in their respective podspecs.

Sources: [pubspec.yaml](pubspec.yaml#L28-L51)

The following tree illustrates the physical repository layout mapped to the federated architectural layers, demonstrating how shared Swift sources, Dart web bridges, and native C++/Java/Kotlin/ObjC implementations are partitioned across the package:

```text
tesseract_ocr/
├── pubspec.yaml                         # Federated platform declarations & plugin metadata
├── Package.swift                        # Swift Package Manager manifest (iOS & macOS)
├── lib/                                 # Dart Layer (Public Facade & Web Engine)
│   ├── tesseract_ocr.dart               # Static facade invoking MethodChannel('tesseract_ocr')
│   ├── ocr_engine_config.dart           # OCRConfig, OCREngine, TesseractConfig definitions
│   ├── osd_result.dart                  # Typed OSD response model (OsdResult)
│   ├── tesseract_ocr_platform_interface.dart # PlatformInterface token & default instance
│   ├── tesseract_ocr_method_channel.dart # Standard MethodChannel platform stub
│   ├── tesseract_ocr_web.dart           # Web plugin registrant (TesseractOcrWeb via dart:js_interop)
│   └── src/                             # Internal helpers (I/O, asset loading, web bridge)
├── Sources/
│   └── tesseract_ocr/
│       └── SwiftTesseractOcrPlugin.swift # Shared Swift engine (iOS + macOS via SPM/CocoaPods)
├── ios/                                 # iOS Podspec & Objective-C bridge shim
│   ├── tesseract_ocr.podspec            # Compiles ../Sources/tesseract_ocr/*.swift
│   └── Classes/TesseractOcrPlugin.m     # ObjC registrar forwarding to SwiftTesseractOcrPlugin
├── macos/                               # macOS Podspec & Objective-C bridge shim
│   ├── tesseract_ocr.podspec            # Compiles ../Sources/tesseract_ocr/*.swift
│   └── Classes/TesseractOcrPlugin.m     # ObjC registrar forwarding to SwiftTesseractOcrPlugin
├── android/                             # Android Gradle Library & Java Engine
│   └── src/main/java/io/paratoner/tesseract_ocr/
│       ├── TesseractOcrPlugin.java      # FlutterPlugin & MethodCallHandler entry point
│       ├── RecognitionRunner.java       # Background worker executor
│       ├── NativeOcrApi.java            # Engine abstraction interface
│       └── OcrOptions.java              # Option parser
├── linux/                               # Linux C++ CMake Plugin
│   ├── CMakeLists.txt
│   └── tesseract_ocr_plugin.cc          # FlMethodChannel handler & worker thread dispatch
└── windows/                             # Windows C++ CMake Plugin
    ├── CMakeLists.txt
    ├── tesseract_ocr_plugin_c_api.cpp   # TesseractOcrPluginCApiRegisterWithRegistrar export
    └── tesseract_ocr_plugin.cpp         # flutter::MethodChannel handler & std::thread dispatch
```

Sources: [pubspec.yaml](pubspec.yaml#L1-L80), [Package.swift](Package.swift#L1-L34), [tesseract_ocr_plugin_c_api.cpp](windows/tesseract_ocr_plugin_c_api.cpp#L1-L12)

## Architectural Component Interaction

At the center of the architecture sits `TesseractOcr`, a static Dart utility class that performs preflight validation (such as checking file existence, verifying engine-platform compatibility, and resolving `tessdata` asset directories) before serializing arguments and dispatching requests over `MethodChannel('tesseract_ocr')`. On Web, `TesseractOcrWeb.registerWith` attaches a handler to the exact same channel name (`'tesseract_ocr'`) using the registrar's binary messenger. On native platforms, each platform's generated registrant binds a native `MethodChannel` or `FlMethodChannel` listener to `'tesseract_ocr'`, decodes the argument map, dispatches CPU-bound recognition to a background worker or thread, and marshals the result back to the Dart event loop.

```mermaid
graph TD
    App["Flutter Application Code"] --> Facade["TesseractOcr (lib/tesseract_ocr.dart)"]
    Facade -->|Preflight & Tessdata Resolution| IO["io_helper / tessdata_assets"]
    Facade -->|"MethodChannel('tesseract_ocr')"| Channel["StandardMethodCodec Binary Channel"]
    Channel -->|Web| WebPlugin["TesseractOcrWeb (lib/tesseract_ocr_web.dart)"]
    Channel -->|Android| AndroidPlugin["TesseractOcrPlugin.java -> RecognitionRunner"]
    Channel -->|iOS & macOS| AppleShim["TesseractOcrPlugin.m -> SwiftTesseractOcrPlugin.swift"]
    Channel -->|Linux| LinuxPlugin["tesseract_ocr_plugin.cc (FlMethodChannel)"]
    Channel -->|Windows| WinPlugin["TesseractOcrPluginCApi -> tesseract_ocr_plugin.cpp"]

    WebPlugin -->|dart:js_interop| TesseractJS["Tesseract.js v6.0.1 WebAssembly Worker"]
    AndroidPlugin -->|JNI| Tess4Android["Tesseract4Android 4.8.0 (TessBaseAPI)"]
    AppleShim -->|iOS Only| Vision["Apple Vision Framework (VNRecognizeTextRequest)"]
    AppleShim -->|iOS & macOS| SwiftyTesseract["SwiftyTesseract 4.0.1 & libtesseract"]
    LinuxPlugin -->|C API + Leptonica| SysTessLinux["System Tesseract & Leptonica (Linux)"]
    WinPlugin -->|C API + Leptonica| SysTessWin["System Tesseract & Leptonica (Windows)"]
```

Sources: [tesseract_ocr.dart](lib/tesseract_ocr.dart#L11-L30), [tesseract_ocr_web.dart](lib/tesseract_ocr_web.dart#L29-L60), [SwiftTesseractOcrPlugin.swift](Sources/tesseract_ocr/SwiftTesseractOcrPlugin.swift#L156-L180)

## The `tesseract_ocr` Method Channel Contract

Every platform implementation adheres to a strictly defined protocol on the `tesseract_ocr` channel using `StandardMethodCodec`. While standard Flutter scaffolding classes `TesseractOcrPlatform` and `MethodChannelTesseractOcr` exist in the package, `TesseractOcr` invokes `const MethodChannel('tesseract_ocr')` directly to centralize argument assembly and cross-platform guard checks. The contract defines four primary OCR/OSD methods (`extractText`, `extractHocr`, `detectOrientationScript`, `isSupported`) alongside `getPlatformVersion` on Web and method channel implementations.

Sources: [tesseract_ocr.dart](lib/tesseract_ocr.dart#L17-L18), [tesseract_ocr_platform_interface.dart](lib/tesseract_ocr_platform_interface.dart#L1-L29), [tesseract_ocr_method_channel.dart](lib/tesseract_ocr_method_channel.dart#L6-L18)

### Method Signatures and Payload Schemas

When `TesseractOcr` dispatches `extractText`, `extractHocr`, or `detectOrientationScript`, it constructs a `Map<String, dynamic>` containing a standardized set of keys: `imagePath` (optional when `imageBytes` is provided), `imageBytes` (`Uint8List`, optional), `tessData` (`String?` directory or URL path), `language` (`String`, defaulting to `'eng'` for OCR or `'osd'` for orientation/script detection), `engine` (`String` enum name: `'vision'`, `'tesseract'`, or `'defaultEngine'`), and `options` (`Map<String, dynamic>?`). Success responses are strictly typed: `extractText` and `extractHocr` return a bare `String` (or `null` coerced to `''`), `detectOrientationScript` returns a `Map<String, dynamic>` parsed by `OsdResult.fromMap`, and `isSupported` returns a `bool`.

Sources: [tesseract_ocr.dart](lib/tesseract_ocr.dart#L141-L179), [tesseract_ocr.dart](lib/tesseract_ocr.dart#L246-L268), [osd_result.dart](lib/osd_result.dart#L33-L54)

| Method Channel Invocation | Request Argument Map Keys | Expected Success Return Type | Dart / Native Entry Point | Unsupported / Guard Behavior |
| :--- | :--- | :--- | :--- | :--- |
| `extractText` | `imagePath` or `imageBytes`, `tessData`, `language`, `engine`, `options` | `String` (UTF-8 plain text) | `TesseractOcr.extractText` / `extractTextFromBytes` | `OCREngine.vision` with `extractHocr` throws `UnsupportedError`; empty image throws `ArgumentError` |
| `extractHocr` | `imagePath` or `imageBytes`, `tessData`, `language`, `engine`, `options` | `String` (hOCR HTML markup) | `TesseractOcr.extractHocr` | Rejects `OCREngine.vision` at both Dart and Swift layers (`UNSUPPORTED_ENGINE`) |
| `detectOrientationScript` | `imagePath`, `tessData`, `language` (defaults to `'osd'`), `engine`, `options` | `Map<String, dynamic>` (`orientation`, `orientation_conf`, `script`, `script_conf`) | `TesseractOcr.detectOrientationAndScript` | Rejects `OCREngine.vision`; Android returns `UNSUPPORTED_OSD` |
| `isSupported` | None | `bool` | Native Swift / C++ capability probe | Returns `true` when compiled with Tesseract, `false` otherwise |
| `getPlatformVersion` | None | `String` (platform / User-Agent string) | `TesseractOcrWeb.handleMethodCall` | Web-specific platform diagnostic method |

Sources: [tesseract_ocr.dart](lib/tesseract_ocr.dart#L31-L71), [tesseract_ocr.dart](lib/tesseract_ocr.dart#L181-L268), [tesseract_ocr_web.dart](lib/tesseract_ocr_web.dart#L39-L60), [SwiftTesseractOcrPlugin.swift](Sources/tesseract_ocr/SwiftTesseractOcrPlugin.swift#L167-L180)

## Native Engine Registration and Threading Architecture

Although all platforms share the `'tesseract_ocr'` channel contract, each platform employs a native registration and threading architecture tailored to its runtime constraints. Blocking OCR inference (which takes hundreds of milliseconds to several seconds per page) must never execute on the platform's main UI thread; consequently, Android, Linux, and Windows offload recognition to dedicated background threads, while Apple and Web utilize native asynchronous or worker-based APIs.

Sources: [TesseractOcrPlugin.java](android/src/main/java/io/paratoner/tesseract_ocr/TesseractOcrPlugin.java#L21-L42), [tesseract_ocr_plugin.cc](linux/tesseract_ocr_plugin.cc#L334-L364), [tesseract_ocr_plugin.cpp](windows/tesseract_ocr_plugin.cpp#L455-L494)

| Platform | Registration Entry Point & Shared Source Strategy | Native OCR Dependency | Threading & Reply Marshalling Mechanism |
| :--- | :--- | :--- | :--- |
| **Android** | `TesseractOcrPlugin.onAttachedToEngine` (`MethodCallHandler`) | `tesseract4android:4.8.0` (`TessBaseAPI`) | Dispatches to `RecognitionRunner` background executor; `MethodChannelReply` uses `AtomicBoolean.compareAndSet` to guarantee single delivery |
| **iOS** | `TesseractOcrPlugin.m` ObjC shim $\rightarrow$ shared `SwiftTesseractOcrPlugin` (`FlutterPlugin`) | `SwiftyTesseract401` (`libtesseract`) & `Vision` (`VNRecognizeTextRequest`) | Tesseract runs on background `DispatchQueue`; Vision completion and final `FlutterResult` dispatch on `DispatchQueue.main` |
| **macOS** | `macos/Classes/TesseractOcrPlugin.m` ObjC shim $\rightarrow$ shared `SwiftTesseractOcrPlugin` | `SwiftyTesseract401` (`libtesseract`, `AppKit` only; no Vision) | Same shared Swift implementation as iOS, compiled without `UIKit`/`Vision` guards |
| **Web** | `TesseractOcrWeb.registerWith(Registrar)` in `tesseract_ocr_web.dart` | `tesseract.js` v6.0.1 (WebAssembly) via `dart:js_interop` | Asynchronous JS `Promise` (`JSPromise`) wrapping `Tesseract.createWorker` and `worker.recognize`, terminated in `finally` block |
| **Linux** | `FlPluginRegisterWithRegistrar` $\rightarrow$ `method_call_cb` (`FlMethodChannel`) | System `libtesseract` & `liblept` via C API (`TessBaseAPICreate`) | Spawns `std::thread` (or GLib worker); marshals replies back to default GMainContext via `g_main_context_invoke_full` |
| **Windows** | `TesseractOcrPluginCApiRegisterWithRegistrar` $\rightarrow$ `TesseractOcrPlugin::HandleMethodCall` | System `tesseract` & `leptonica` via C API (`TessBaseAPICreate`) | Detaches `std::thread` with moved `MethodResult`; C++ embedder automatically marshals reply to platform task runner |

Sources: [TesseractOcrPlugin.java](android/src/main/java/io/paratoner/tesseract_ocr/TesseractOcrPlugin.java#L44-L161), [TesseractOcrPlugin.m](ios/Classes/TesseractOcrPlugin.m#L1-L9), [tesseract_ocr.podspec](ios/tesseract_ocr.podspec#L15-L30), [tesseract_ocr.podspec](macos/tesseract_ocr.podspec#L17-L40), [tesseract_ocr_web.dart](lib/tesseract_ocr_web.dart#L140-L194), [tesseract_ocr_plugin.cc](linux/tesseract_ocr_plugin.cc#L337-L584), [tesseract_ocr_plugin.cpp](windows/tesseract_ocr_plugin.cpp#L375-L494)

### Apple Platforms: Shared Swift Source and Objective-C Registrant Shims

To eliminate source drift between iOS and macOS, `SwiftTesseractOcrPlugin.swift` resides in the top-level `Sources/tesseract_ocr/` directory and is compiled by both Swift Package Manager (`Package.swift`) and CocoaPods (`ios/tesseract_ocr.podspec` and `macos/tesseract_ocr.podspec` referencing `../Sources/tesseract_ocr/*.swift`). Because Flutter's generated registrants expect an Objective-C class named `TesseractOcrPlugin`, minimal Objective-C shims in `ios/Classes/TesseractOcrPlugin.m` and `macos/Classes/TesseractOcrPlugin.m` import `<tesseract_ocr/tesseract_ocr-Swift.h>` and forward `registerWithRegistrar:` to `[SwiftTesseractOcrPlugin registerWithRegistrar:registrar]`. Conditional compilation (`#if canImport(UIKit) && canImport(SwiftyTesseract) && !os(macOS)`) ensures that iOS-exclusive Vision framework calls are excluded from macOS builds.

Sources: [SwiftTesseractOcrPlugin.swift](Sources/tesseract_ocr/SwiftTesseractOcrPlugin.swift#L1-L28), [SwiftTesseractOcrPlugin.swift](Sources/tesseract_ocr/SwiftTesseractOcrPlugin.swift#L157-L180), [SwiftTesseractOcrPlugin.swift](Sources/tesseract_ocr/SwiftTesseractOcrPlugin.swift#L301-L343), [TesseractOcrPlugin.m](macos/Classes/TesseractOcrPlugin.m#L1-L8)

### Cross-Platform Error Propagation Contract

When a native engine encounters a failure (such as missing traineddata, unreadable image bytes, invalid parameters, or unsupported engine requests), it reports a structured error across the channel (`FlutterError` on Swift, `result.error(...)` on Android/Linux/Windows, or `PlatformException` on Web). The Dart facade surfaces these directly to the caller as `PlatformException` carrying standardized string error codes such as `INVALID_ARGUMENTS`, `MISSING_IMAGE_PATH`, `UNSUPPORTED_ENGINE`, `TESSDATA_NOT_FOUND`, `IMAGE_LOAD_FAILED`, `OCR_PROCESS_ERROR`, and `UNSUPPORTED_OSD`. A complete enumeration of error codes and platform-specific remediation steps is cataloged in [Error Code Reference and Cross-Platform Troubleshooting Matrix](10-error-code-reference-and-cross-platform-troubleshooting-matrix).

Sources: [tesseract_ocr.dart](lib/tesseract_ocr.dart#L174-L178), [tesseract_ocr.dart](lib/tesseract_ocr.dart#L254-L267), [TesseractOcrPlugin.java](android/src/main/java/io/paratoner/tesseract_ocr/TesseractOcrPlugin.java#L48-L55), [tesseract_ocr_plugin.cc](linux/tesseract_ocr_plugin.cc#L187-L245), [tesseract_ocr_web.dart](lib/tesseract_ocr_web.dart#L66-L92)

## Recommended Reading Progression

Having established the federated topology and the `tesseract_ocr` method channel contract, developers should proceed through the following catalog sequence to explore the Dart orchestration layer, parameter tuning, asset resolution, and platform-specific native implementations:

1. **[Recognition Pipeline and Engine Selection (`TesseractOcr` & `OCRConfig`)](2-recognition-pipeline-and-engine-selection-tesseractocr-and-ocrconfig)** — Examine how `TesseractOcr` orchestrates path vs. in-memory byte recognition and selects between Tesseract, Vision, and `defaultEngine`.
2. **[Tuning Engine Parameters (`TesseractConfig`, `PageSegmentationMode`, and `OcrOptionSpec`)](3-tuning-engine-parameters-tesseractconfig-pagesegmentationmode-and-ocroptionspec)** — Understand how the `options` map in the channel contract translates into native Tesseract variables and Vision parameters.
3. **[Traineddata Asset Resolution, Preflight Validation, and Error Handling](4-traineddata-asset-resolution-preflight-validation-and-error-handling)** — Trace how `tessData` paths are resolved from Flutter assets to the app documents directory or custom runtime paths before crossing the channel.
4. **[Web Platform Bridge and Tesseract.js Worker Lifecycle](5-web-platform-bridge-and-tesseract-js-worker-lifecycle)** — Dive into `TesseractOcrWeb` and `dart:js_interop` worker creation, parameter mapping, and cleanup.
5. **[Apple Platforms Engine: Shared Swift Implementation, SwiftyTesseract, and Vision Threading](6-apple-platforms-engine-shared-swift-implementation-swiftytesseract-and-vision-threading)** — Explore `SwiftTesseractOcrPlugin.swift`, `VisionOcrOptions`, and Grand Central Dispatch threading on iOS and macOS.
6. **[Android Engine: `Tesseract4Android` Integration and Threaded `RecognitionRunner`](7-android-engine-tesseract4android-integration-and-threaded-recognitionrunner)** — Analyze `TesseractOcrPlugin.java`, `RecognitionRunner`, and `NativeOcrApi` on Android.
7. **[Linux and Windows Native Engines: C++ CMake Plugins and System Tesseract Interop](8-linux-and-windows-native-engines-c-cmake-plugins-and-system-tesseract-interop)** — Inspect the C++ CMake plugins, `FlValue`/`EncodableValue` decoding, and system library path resolution.
8. **[Unit, Source-Invariant, and End-to-End Integration Testing Strategy](9-unit-source-invariant-and-end-to-end-integration-testing-strategy)** — Review how automated tests verify channel contracts and source invariants across all targets.
9. **[Error Code Reference and Cross-Platform Troubleshooting Matrix](10-error-code-reference-and-cross-platform-troubleshooting-matrix)** — Consult the exhaustive reference of channel error codes and platform diagnostics.