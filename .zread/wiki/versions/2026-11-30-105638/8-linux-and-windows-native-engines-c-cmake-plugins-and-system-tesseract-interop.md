The Linux and Windows engines form the **desktop C++ tier** of the federated plugin architecture. Unlike the Apple tier (which shares a Swift source via CocoaPods) or the Android tier (which wraps `Tesseract4Android`), both desktop platforms compile a native C++ shared library against the **system-installed Tesseract and Leptonica** using CMake — but they diverge sharply in how those dependencies are discovered, how the Flutter method channel is bound, and how the runtime reply is marshalled back to the Dart isolate. This page documents the structural invariants, build-time dependency resolution, and runtime recognition/OSD pipelines that keep both targets compilable and interoperable with the Dart contract.

## Architectural Position and Build Integration

Both desktop plugins follow the modern Flutter plugin template: they are pulled into the host application via `add_subdirectory` from the app's generated `generated_plugins.cmake`, meaning they must **not** include `ephemeral/generated_plugins.cmake` themselves and rely on `apply_standard_settings` plus the `flutter` target being provided by the including application. The plugin registration in `pubspec.yaml` names `TesseractOcrPlugin` for Linux and `TesseractOcrPluginCApi` for Windows — the latter reflecting the C ABI entry point that Windows requires for `flutter build windows`.

```mermaid
graph TD
    subgraph Dart["Dart Layer (lib/tesseract_ocr.dart)"]
        A[TesseractOcr._recognize] -->|"MethodChannel('tesseract_ocr')"| B{Platform}
    end
    subgraph Linux["Linux Native (linux/)"]
        B --> C[tesseract_ocr_plugin.cc]
        C -->|"pkg_check_modules REQUIRED"| D[System Tesseract + Leptonica]
        C -->|"g_main_context_invoke_full"| E[GLib Main Loop]
    end
    subgraph Windows["Windows Native (windows/)"]
        B --> F[tesseract_ocr_plugin_c_api.cpp]
        F --> G[tesseract_ocr_plugin.cpp]
        G -->|"Find pkg-config OR TESSERACT_ROOT"| H[Tesseract + Leptonica DLLs]
        G -->|"std::thread + EncodableValue"| I[Flutter Embedder Reply]
    end
```

The Linux target uses `pkg_check_modules(... REQUIRED ...)` to hard-require `tesseract` and `lept` at configure time, producing a plugin that links `PkgConfig::TESSERACT` and `PkgConfig::LEPTONICA` with an empty bundled-libraries list — the system libraries are assumed present at runtime.

Sources: [CMakeLists.txt](linux/CMakeLists.txt#L1-L43), [pubspec.yaml](pubspec.yaml#L47-L50)

The Windows target faces a more complex discovery problem because a stock Windows host has neither pkg-config nor a package manager. Its CMake logic probes **two layouts in order**: first `pkg_check_modules` (covering MSYS2 and vcpkg ports that export `.pc` files), then a `TESSERACT_ROOT` prefix probe (covering the UB-Mannheim installer). When both `tesseract.lib`/`liblept.lib` import libraries are located, their corresponding runtime DLLs are globbed into `tesseract_ocr_bundled_libraries` with `PARENT_SCOPE` so the app's install step copies them next to the executable.

Sources: [CMakeLists.txt](windows/CMakeLists.txt#L1-L239)

## Dependency Discovery and Tessdata Resolution Matrix

The two platforms share the same high-level tessdata resolution strategy but implement it with platform-native primitives. The following table captures the multi-dimensional comparison of how each concern is addressed:

| Concern | Linux Implementation | Windows Implementation |
|---|---|---|
| **Build System** | CMake 3.10+, `pkg_check_modules` REQUIRED | CMake 3.14+, dual probe (pkg-config QUIET → `TESSERACT_ROOT` prefix) |
| **Registration Symbol** | `tesseract_ocr_plugin_register_with_registrar` (GObject) | `TesseractOcrPluginCApiRegisterWithRegistrar` (C ABI `extern "C"`) |
| **Channel Binding** | `FlMethodChannel` + `FlStandardMethodCodec` | `flutter::MethodChannel<EncodableValue>` + `StandardMethodCodec` |
| **Worker Thread** | `std::thread(...).detach()` + `g_main_context_invoke_full` | `std::thread(...).detach()` + `result->Success/Error` (thread-safe) |
| **Path Safety Check** | Rejects `;\|&$\`\n\r` | Rejects `"\|;&$\`\n\r` (allows `%`) |
| **File Existence** | `g_file_test(G_FILE_TEST_EXISTS)` | `GetFileAttributesW` with `CP_UTF8` → `MultiByteToWideChar` |
| **Temp File (bytes)** | `mkstemp` honoring `$TMPDIR` → `/tmp` | `GetTempPathA` + `GetTempFileNameA` |
| **Tessdata Candidates** | 5 hardcoded `/usr/share/...` paths | Dynamic from `ProgramFiles`, `ProgramW6432`, `LOCALAPPDATA`, `ProgramFiles(x86)` env vars |
| **OSD Support** | Full `detect_osd` with `#ifdef DISABLED_LEGACY_ENGINE` guard | Not implemented (Windows plugin answers only `extractText`/`extractHocr`/`isSupported`) |
| **DLL Bundling** | None (system linkage) | Glibc glob of `.dll` from pkg-config libdirs or prefix root/bin |

The Linux `resolve_tessdata` function probes the caller-supplied path first (checking both the directory itself and a nested `tessdata/` subdirectory), then iterates the hardcoded `kTessdataCandidates` array. If no traineddata is found, it returns `""`, and `TessBaseAPIInit3` is called with `nullptr` for the datapath — allowing the engine's compiled-in default to apply rather than passing a broken path.

Sources: [tesseract_ocr_plugin.cc](linux/tesseract_ocr_plugin.cc#L25-L74)

The Windows `resolve_tessdata` adds an intermediate step: it checks the `TESSDATA_PREFIX` environment variable before the candidate list, matching Tesseract's own runtime behavior. The candidate list itself is built dynamically from environment variable prefixes (`add("ProgramFiles", "Tesseract-OCR")`, etc.), ensuring the probe works on any system drive and for per-user installs — a property the CMake prefix probe mirrors exactly.

Sources: [tesseract_ocr_plugin.cpp](windows/tesseract_ocr_plugin.cpp#L99-L163), [CMakeLists.txt](windows/CMakeLists.txt#L147-L175)

## Recognition Pipeline: Shared C API, Divergent Reply Mechanics

Both engines drive the identical Tesseract C API sequence — `TessBaseAPICreate` → `TessBaseAPIInit3` → `pixRead` → `TessBaseAPISetImage2` → `TessBaseAPISetVariable` (per option) → `TessBaseAPIRecognize` → `TessBaseAPIGetUTF8Text` or `TessBaseAPIGetHOCRText` — but the surrounding Flutter integration differs fundamentally.

```mermaid
sequenceDiagram
    participant Dart
    participant Linux as Linux Plugin
    participant Win as Windows Plugin
    participant API as Tesseract C API

    Dart->>Linux: method_call_cb (FlMethodCall*)
    Dart->>Win: HandleMethodCall (EncodableValue)
    Linux->>Linux: g_object_ref(method_call) [sync]
    Win->>Win: std::move(result) into lambda
    Linux->>Linux: std::thread(...).detach()
    Win->>Win: std::thread(...).detach()
    Linux->>API: recognize() / detect_osd()
    Win->>API: recognize()
    API-->>Linux: Recognition struct
    API-->>Win: Recognition struct
    Linux->>Linux: g_main_context_invoke_full(respond_on_main)
    Win->>Win: result->Success/Error (embedder marshals)
    Linux-->>Dart: FlValue reply
    Win-->>Dart: EncodableValue reply
```

The Linux plugin takes a **synchronous `g_object_ref`** on `FlMethodCall` before spawning the worker thread, because the Flutter engine drops its own reference as soon as `method_call_cb` returns — a ref taken inside the thread would race with that drop. The reply is then marshalled back via `g_main_context_invoke_full` on the default GLib main context, with a heap-allocated `Reply` payload that owns the `FlValue` (retained via `fl_value_ref`, not `g_object_ref`, since `FlValue` is reference-counted but not a `GObject`).

Sources: [tesseract_ocr_plugin.cc](linux/tesseract_ocr_plugin.cc#L486-L572)

The Windows plugin moves the `flutter::MethodResult` into the `std::thread` lambda via `std::move(result)` and calls `result->Success(...)` or `result->Error(...)` directly from the worker thread. This is safe because the Flutter Windows embedder API marshals the reply onto the platform task runner internally — no manual hop is needed. The success payload is a bare `EncodableValue(outcome.text)` string, matching the `invokeMethod<String>` expectation on the Dart side.

Sources: [tesseract_ocr_plugin.cpp](windows/tesseract_ocr_plugin.cpp#L455-L493)

## OSD: Linux-Exclusive Legacy Engine Path

Orientation & Script Detection is implemented **only on Linux**, guarded by `#ifndef DISABLED_LEGACY_ENGINE`. When the legacy engine is compiled out, the function returns `OSD_UNAVAILABLE` immediately. When available, it defaults the language to `"osd"` (not `"eng"`) because OSD classifies with legacy templates that LSTM-only traineddata does not carry. The `detect_osd` callback also rejects `OCREngine.vision` with `UNSUPPORTED_ENGINE`, consistent with the recognition path.

Sources: [tesseract_ocr_plugin.cc](linux/tesseract_ocr_plugin.cc#L257-L332), [tesseract_ocr_plugin.cc](linux/tesseract_ocr_plugin.cc#L382-L438)

The Windows plugin's `HandleMethodCall` has no `detectOrientationScript` branch — any such call falls through to `result->NotImplemented()`. This asymmetry is a deliberate scope boundary, not an oversight, and is documented in the platform matrix.

Sources: [tesseract_ocr_plugin.cpp](windows/tesseract_ocr_plugin.cpp#L396-L411)

## Source-Invariant Testing Strategy

Because the CI runner is Linux and cannot compile a Windows Flutter app (which requires Visual Studio), the Windows plugin is protected by a **source-invariant test suite** (`test/windows_plugin_source_test.dart`) that pins structural properties: the C API registration symbol, the CMake target name, the Tesseract link line, the DLL bundle globs, the `std::thread` usage, the `INVALID_PATH` character set, the `GetFileAttributesW`/`CP_UTF8` UTF-8 path decoding, and syntactic brace/paren/bracket balance (via `stripNonCode` which removes string/char literals and comments before counting).

Sources: [windows_plugin_source_test.dart](test/windows_plugin_source_test.dart#L1-L281)

The Linux plugin is validated by an **end-to-end integration test** (`example/integration_test/tesseract_ocr_linux_test.dart`) that writes a fixture image to a temp directory, calls `TesseractOcr.extractText`, and asserts the recognized text contains known phrases. It also verifies that `OCREngine.vision` is rejected with `UNSUPPORTED_ENGINE`.

Sources: [tesseract_ocr_linux_test.dart](example/integration_test/tesseract_ocr_linux_test.dart#L1-L125)

## Next Steps

- For the shared Dart-side contract that both engines implement, see [Recognition Pipeline and Engine Selection (`TesseractOcr` & `OCRConfig`)](2-recognition-pipeline-and-engine-selection-tesseractocr-and-ocrconfig).
- For the asset resolution and preflight validation that feeds `tessData` into these plugins, see [Traineddata Asset Resolution, Preflight Validation, and Error Handling](4-traineddata-asset-resolution-preflight-validation-and-error-handling).
- For the full error-code taxonomy shared across platforms, see [Error Code Reference and Cross-Platform Troubleshooting Matrix](10-error-code-reference-and-cross-platform-troubleshooting-matrix).
- For the testing pyramid context, see [Unit, Source-Invariant, and End-to-End Integration Testing Strategy](9-unit-source-invariant-and-end-to-end-integration-testing-strategy).