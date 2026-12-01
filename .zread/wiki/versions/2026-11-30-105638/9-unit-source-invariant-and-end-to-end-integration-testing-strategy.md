This page explains how the `tesseract_ocr` plugin verifies correctness across a federated, multi-language codebase **without a macOS, iOS, or Windows build machine in CI**. The strategy rests on a single hard constraint and a corresponding three-tier response: fast Dart **unit tests** with mocked channels, **source-invariant tests** that read native source as text and assert the structural properties a real compile would otherwise enforce, and **end-to-end integration tests** that run real OCR on real platforms. Understanding why the tiers are split the way they are is the key to extending the suite correctly.

## The Constraint That Shapes Everything

The repository's CI runs on a single `ubuntu-latest` runner. That runner can execute Dart and `flutter test`, but it **cannot compile the iOS, macOS, or Windows native plugins** — SwiftPM cannot resolve the Flutter engine module, `pod lib lint` cannot reach the sibling podspecs, and `flutter build windows` needs Visual Studio. The CI file states this explicitly and turns each limitation into a documented property rather than an omission. Because the native code is never compiled in CI, a regression that would fail to build on Apple or Windows would otherwise slip through unnoticed until a user hit it. The three-tier strategy exists precisely to close that gap.

```mermaid
flowchart TD
    subgraph CI["CI runner: ubuntu-latest (Dart only)"]
        A["flutter analyze<br/>(informational)"]
        B["flutter test --concurrency=2<br/>(HARD GATE)"]
        C["ios-source bash gate<br/>(structural asserts)"]
    end
    subgraph T1["Tier 1 — Unit tests (test/)"]
        D["Dart logic + mocked MethodChannel"]
    end
    subgraph T2["Tier 2 — Source-invariant tests (test/)"]
        E["Read Swift/ObjC/C++/podspec/CMake as text<br/>assert compilable structure"]
    end
    subgraph T3["Tier 3 — Integration tests (example/integration_test/)"]
        F["Real OCR on Android / Linux / macOS / Web<br/>run locally, not in CI"]
    end
    B --> D
    B --> E
    C --> E
    F -.->|"manual / per-platform"| G["Real device or emulator"]
    A -.-> B
```

The diagram shows the flow: the `dart` job runs the hard gate (`flutter test`) which executes Tiers 1 and 2 together, the `ios-source` job adds a shell-level structural gate, and Tier 3 sits outside CI entirely because it needs a real platform. The `flutter analyze` step is deliberately `continue-on-error` (informational) so an unrelated deprecation in the example app never blocks a merge; the test step is the true gate.

Sources: [ci.yml](.github/workflows/ci.yml#L9-L32), [ci.yml](.github/workflows/ci.yml#L34-L81)

## Tier 1 — Unit Tests: Dart Logic Against a Mocked Channel

The first tier exercises the **Dart API layer in isolation**. Every test that touches the platform installs a mock handler on the `tesseract_ocr` MethodChannel and a mock `path_provider` channel, records the outgoing `MethodCall`s, and returns canned responses. This lets the suite assert the exact contract the Dart layer sends across the channel — method name, `imagePath` vs `imageBytes`, resolved `tessData` directory, language, engine, and the flattened option map — without any native code present. The setup pattern is uniform: a `setUp` that clears the recorded calls, creates a temp directory, and wires both mock handlers, and a `tearDown` that removes them and deletes the temp tree.

```dart
setMockMethodCallHandler(channel, (MethodCall call) async {
  recordedCalls.add(call);
  if (call.method == 'extractText') return 'recognized text';
  return null;
});
```

The unit tier is where the **option-resolution logic** is pinned down. `OcrOptionSpec.forAndroid` and `forVision` translate a caller's `OCRConfig` into the exact literals the native plugins switch on, and the tests verify PSM integers, passthrough variables, reserved-key exclusion, and the "ignored options" reporting for out-of-range or null values. Crucially, the option tests also **read the native source files** to confirm the Dart-side string keys still match the literals the Java and Swift plugins compare against — a cross-language contract guard that lives in the unit tier because it is pure text comparison.

| Unit test file | Focus | Approx. tests |
|---|---|---|
| `tesseract_ocr_test.dart` | Channel contract, tessdata copy, Web helper, engine gating | 30 |
| `ocr_options_test.dart` | `OcrOptionSpec` resolution + native key parity | 20 |
| `osd_test.dart` | `OsdResult` parsing + `detectOrientationScript` | 20 |
| `tessdata_asset_loading_test.dart` | Asset→documents copy regression (issue #52) | 20 |
| `image_bytes_test.dart` | `extractTextFromBytes` entry point (issue #55) | 12 |
| `tessdata_path_test.dart` | Device tessdata dir resolution (issue #56) | 11 |
| `tesseract_ocr_method_channel_test.dart` | Minimal channel round-trip | 1 |

Sources: [tesseract_ocr_test.dart](test/tesseract_ocr_test.dart#L10-L58), [ocr_options_test.dart](test/ocr_options_test.dart#L13-L100), [tesseract_ocr_method_channel_test.dart](test/tesseract_ocr_method_channel_test.dart#L11-L28)

## Tier 2 — Source-Invariant Tests: Compiling Without a Compiler

The second tier is the architectural centerpiece. Because no CI runner compiles the native plugins, these tests **read the native source files as strings and assert the structural invariants that keep that source compilable and behaviorally correct in the host app**. They are ordinary Dart tests run by `flutter test`, but their subject is Swift, Objective-C, C++, CMake, and Ruby podspecs. The doc comments in each file are explicit that this is a deliberate substitute for a build gate the host cannot provide.

The **macOS source gate** is the clearest example. It parses the conditional-compilation stack of the shared Swift file line by line and asserts that every Vision-only symbol (`VNRecognizeTextRequest`, `UIImage`, etc.) sits inside a `#if canImport(UIKit)` / `!os(macOS)` block — because the macOS pod imports no Vision, and a symbol outside that guard would be a compile error on the very platform the pod now builds for. It also verifies the podspec compiles the *shared* `../Sources/tesseract_ocr/*.swift` rather than a macOS-only copy, and that no macOS source spawns the `tesseract` executable.

```dart
expect(
  guards.isNotEmpty && guards.every(isVisionGuard),
  isTrue,
  reason: '$symbol on line ${index + 1} ... is not inside a '
      '#if canImport(UIKit) / !os(macOS) block',
);
```

The **podspec source test** reimplements a minimal CocoaPods glob matcher and expands every `s.source_files` / `s.public_header_files` pattern against the real checkout, requiring at least one file behind each. This catches the exact historical defect where a glob resolved to a nonexistent `ios/Sources/` directory and the pod silently compiled nothing. The **Windows source test** strips strings and comments from the C++ and then checks brace/paren/bracket balance, the registration symbol the generated `generated_plugins.cmake` calls, the CMake target name, the Tesseract link line, and the DLL bundle globs. The **iOS arm64-simulator test** scans every podspec and Podfile for an `EXCLUDED_ARCHS` simulator exclusion (issue #51), and the **iOS Vision threading test** parses the Swift to prove recognition is dispatched off the platform thread and every `FlutterResult` answer hops back to the main queue.

| Source-invariant file | Native subject | What it pins |
|---|---|---|
| `macos_plugin_source_test.dart` | Swift, macOS podspec, ObjC shim | Shared-source compilation, Vision guard placement, no `Process()` |
| `podspec_sources_test.dart` | iOS + macOS podspecs | Every file glob resolves to a real file |
| `windows_plugin_source_test.dart` | C++, CMake, C API | Registration symbol, CMake target, DLL bundle, brace balance |
| `ios_cocoapods_arm64_simulator_test.dart` | All podspecs + Podfiles | No simulator arch exclusion; module name parity |
| `ios_vision_ocr_threading_test.dart` | Shared Swift | Recognition off-thread; answers on main queue |

Source-invariant assertions are also **embedded inside the unit files** where they are most relevant: `tesseract_ocr_test.dart` carries an "iOS Swift plugin source invariants" group (EngineMode case, `TessBaseAPI` lifetime inside the dispatched closure, memory-bound pointer) and an "hOCR native source invariants" group, while `ocr_options_test.dart` reads the Java and Swift to confirm reserved-key and PSM-key parity.

Sources: [macos_plugin_source_test.dart](test/macos_plugin_source_test.dart#L1-L24), [macos_plugin_source_test.dart](test/macos_plugin_source_test.dart#L120-L161), [podspec_sources_test.dart](test/podspec_sources_test.dart#L1-L19), [windows_plugin_source_test.dart](test/windows_plugin_source_test.dart#L66-L75), [ios_cocoapods_arm64_simulator_test.dart](test/ios_cocoapods_arm64_simulator_test.dart#L1-L12), [ios_vision_ocr_threading_test.dart](test/ios_vision_ocr_threading_test.dart#L1-L12), [tesseract_ocr_test.dart](test/tesseract_ocr_test.dart#L142-L187), [ocr_options_test.dart](test/ocr_options_test.dart#L191-L251)

## The CI Source Gate: A Shell-Level Complement

Alongside the Dart source-invariant tests, the `ios-source` CI job runs a pure bash/Python gate that asserts the same class of structural properties at the shell level: the shared Swift file exists and still `import Flutter`, the iOS podspec compiles `../Sources/tesseract_ocr/*.swift` and declares the `Flutter` and `SwiftyTesseract401` dependencies, every Swift file the podspec names exists, and braces/parens/brackets balance via an inline Python check. This job exists because `swift build`, `pod lib lint`, and `flutter build ios` all fail on a fresh checkout for documented reasons (missing `libtesseract.xcframework`, Flutter module resolution, trunk CDN), so the gate asserts the properties that keep the source compilable in the host app where those dependencies really exist.

Sources: [ci.yml](.github/workflows/ci.yml#L50-L81)

## Tier 3 — End-to-End Integration Tests: Real OCR on Real Platforms

The third tier lives in `example/integration_test/` and uses the `integration_test` package (declared as a dev dependency in the example app's `pubspec.yaml`). These are `testWidgets` that boot the real plugin on a real platform, load the bundled `images/testocr.png` fixture through `rootBundle`, write it to a temp file (or a data URL on Web), invoke `TesseractOcr.extractText`, and assert that the recognized output contains known ground-truth strings. Each file guards on `Platform.isAndroid` / `Platform.isLinux` / `Platform.isMacOS` / `kIsWeb` so it only runs where its engine exists, and normalizes whitespace/case before comparing. They are **not run in CI** — they require a device or emulator and are executed per-platform during local validation.

| Integration file | Platform | Coverage |
|---|---|---|
| `tesseract_ocr_android_test.dart` | Android | Real Tesseract text recognition |
| `tesseract_ocr_linux_test.dart` | Linux | Recognition + `UNSUPPORTED_ENGINE` for Vision |
| `tesseract_ocr_macos_test.dart` | macOS | Recognition, language selection, error inputs |
| `tesseract_ocr_web_test.dart` | Web | CDN retry, custom tessData, corrupt input, Vision rejection |

The Web suite additionally drives the Tesseract.js worker lifecycle directly — asserting a failed CDN load removes the loader `<script>` so a later call can retry, and that a custom `tessData` override skips bundled verification. The example app also carries a single widget smoke test (`example/test/widget_test.dart`) that renders `MyApp` and checks the engine selector and image-picker button appear.

Sources: [tesseract_ocr_android_test.dart](example/integration_test/tesseract_ocr_android_test.dart#L10-L70), [tesseract_ocr_web_test.dart](example/integration_test/tesseract_ocr_web_test.dart#L101-L150), [tesseract_ocr_linux_test.dart](example/integration_test/tesseract_ocr_linux_test.dart#L13-L78), [tesseract_ocr_macos_test.dart](example/integration_test/tesseract_ocr_macos_test.dart#L13-L78), [widget_test.dart](example/test/widget_test.dart#L1-L16)

## How the Tiers Compose

The three tiers form a deliberate **cost-vs-fidelity gradient**. Unit tests are fast, deterministic, and run on every commit; they catch logic regressions in the Dart layer and, via embedded text checks, cross-language key drift. Source-invariant tests add the one thing unit tests cannot — confidence that uncompilable-in-CI native code is still structurally sound — at the cost of being text assertions that must be read carefully to understand what they protect. Integration tests are the highest-fidelity tier but the slowest and least portable, so they run last and only where a real engine is available. A change to the channel contract should update Tier 1; a change to native source structure should keep Tier 2 green; a change to recognition behavior must be validated by Tier 3 on the affected platform.

```mermaid
flowchart LR
    X["New change"] --> Y{"What changed?"}
    Y -->|"Dart API / channel"| Z1["Tier 1 unit"]
    Y -->|"Native source / podspec / CMake"| Z2["Tier 2 source-invariant"]
    Y -->|"Recognition behavior"| Z3["Tier 3 integration<br/>(per platform)"]
    Z1 --> G["flutter test (CI hard gate)"]
    Z2 --> G
    Z3 --> H["Local device / emulator run"]
```

To run the suite locally: `flutter test` executes Tiers 1 and 2 from the package root (the source-reading tests assume the package root as cwd and fail with a clear message otherwise); `flutter test integration_test -d <device>` from the `example/` directory runs Tier 3 against a connected platform.

Sources: [ci.yml](.github/workflows/ci.yml#L20-L32), [ios_vision_ocr_threading_test.dart](test/ios_vision_ocr_threading_test.dart#L70-L85)

## Next Steps

Having understood how correctness is enforced, continue with the reference page that catalogs the exact error codes these tests assert against — `tessdata-path-invalid`, `TESSDATA_NOT_FOUND`, `UNSUPPORTED_ENGINE`, `OCR_PROCESS_ERROR`, and `TESSERACT_JS_LOAD_FAILED` — and the cross-platform troubleshooting matrix: [Error Code Reference and Cross-Platform Troubleshooting Matrix](10-error-code-reference-and-cross-platform-troubleshooting-matrix). For the Dart-side behavior these unit tests protect, see [Recognition Pipeline and Engine Selection (`TesseractOcr` & `OCRConfig`)](2-recognition-pipeline-and-engine-selection-tesseractocr-and-ocrconfig) and [Traineddata Asset Resolution, Preflight Validation, and Error Handling](4-traineddata-asset-resolution-preflight-validation-and-error-handling). For the native structure the source-invariant tests pin, see [Apple Platforms Engine: Shared Swift Implementation, SwiftyTesseract, and Vision Threading](6-apple-platforms-engine-shared-swift-implementation-swiftytesseract-and-vision-threading) and [Linux and Windows Native Engines: C++ CMake Plugins and System Tesseract Interop](8-linux-and-windows-native-engines-c-cmake-plugins-and-system-tesseract-interop).