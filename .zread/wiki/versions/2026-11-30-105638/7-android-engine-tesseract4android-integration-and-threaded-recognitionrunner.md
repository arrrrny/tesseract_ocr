The Android engine of `tesseract_ocr` combines the **`cz.adaptech.tesseract4android:4.8.0`** JNI binding with a single-threaded, bounded-queue execution model designed to enforce strict native handle affinity, prevent UI-thread blocking, and translate low-level JNI failures into structured Flutter `MethodChannel` errors. Unlike the shared Swift implementation on Apple platforms or the command-line wrappers on desktop Linux, Android requires careful coordination between Flutter's platform main thread, Android's `BitmapFactory` decoder, and Tesseract's non-thread-safe `TessBaseAPI` native handle lifecycle.

Sources: [build.gradle](android/build.gradle#L1-L48), [TesseractOcrPlugin.java](android/src/main/java/io/paratoner/tesseract_ocr/TesseractOcrPlugin.java#L1-L42), [RecognitionRunner.java](android/src/main/java/io/paratoner/tesseract_ocr/RecognitionRunner.java#L10-L24)

## Build Topology and `Tesseract4Android` Dependency Resolution

The Android plugin is packaged as a standard Flutter `com.android.library` module under the `io.paratoner.tesseract_ocr` namespace, targeting `compileSdk = 35` and supporting `minSdk = 16`. Flutter's build system discovers the plugin via `pubspec.yaml`, which maps the Android platform to `pluginClass: TesseractOcrPlugin` inside package `io.paratoner.tesseract_ocr`, causing the generated `FlutterPluginRegistrant` to invoke `TesseractOcrPlugin.registerWith(registrar)` (or attach via the v2 `FlutterPlugin` embedding API). Because `TesseractOcrPlugin` implements `io.flutter.embedding.engine.plugins.FlutterPlugin` directly, it hooks into the engine attachment lifecycle without requiring a separate static registration shim.

To provide the native Tesseract 4 binary across Android ABIs without vendoring prebuilt `.so` archives into the repository, `android/build.gradle` scopes a JitPack Maven repository specifically to the `cz.adaptech.tesseract4android` group and declares `implementation 'cz.adaptech.tesseract4android:tesseract4android:4.8.0'`. Because `tesseract4android:4.8.0` relies on AndroidX Lifecycle components at runtime, the build explicitly pins the `androidx.lifecycle:*:2.6.2` dependency family (`lifecycle-process`, `lifecycle-runtime`, `lifecycle-common`, `lifecycle-runtime-ktx`, `lifecycle-livedata-core`, `lifecycle-livedata`, and `lifecycle-viewmodel`) alongside `junit:junit:4.12` for local JVM unit testing.

Sources: [pubspec.yaml](pubspec.yaml#L25-L33), [build.gradle](android/build.gradle#L4-L47), [AndroidManifest.xml](android/src/main/AndroidManifest.xml#L1-L3)

```mermaid
flowchart TD
    subgraph HostApp["Flutter Host Application"]
        Dart["Dart Layer<br/>TesseractOcr._recognize"]
        Reg["Generated Registrant<br/>(Android v2 Embedding)"]
    end

    subgraph PluginModule["android/ (com.android.library)"]
        Plugin["TesseractOcrPlugin<br/>implements FlutterPlugin, MethodCallHandler"]
        Runner["RecognitionRunner<br/>(Single-Thread Executor + Bounded Queue)"]
        Opts["OcrOptions<br/>(PSM & Variable Parser)"]
        ApiIface["NativeOcrApi<br/>(6-Method JVM Interface)"]
        Handle["TessBaseApiHandle<br/>(Null-Guarded JNI Adapter)"]
    end

    subgraph NativeLib["cz.adaptech.tesseract4android:4.8.0 (JitPack)"]
        TessAPI["com.googlecode.tesseract.android.TessBaseAPI"]
        Bitmap["android.graphics.BitmapFactory"]
        JNI["libtesseract.so (via JNI)"]
    end

    Dart -->|"MethodChannel('tesseract_ocr')<br/>extractText / extractHocr"| Plugin
    Reg -.->|"onAttachedToEngine"| Plugin
    Plugin -->|"readOptions + OcrOptions.from"| Opts
    Plugin -->|"recognize(...)"| Runner
    Runner -->|"factory.create()"| Handle
    Handle -->|"implements"| ApiIface
    Handle -->|"init / setPageSegMode / setVariable / getUTF8Text / getHOCRText"| TessAPI
    Handle -->|"decodeByteArray + setImage(Bitmap)"| Bitmap
    TessAPI --> JNI
```

| Gradle / Plugin Configuration Axis | Value / Declaration | Architectural Implication |
|---|---|---|
| Plugin Package & Class | `io.paratoner.tesseract_ocr.TesseractOcrPlugin` | Standard Flutter v2 `FlutterPlugin` lifecycle (`onAttachedToEngine` / `onDetachedFromEngine`) |
| Native OCR Dependency | `cz.adaptech.tesseract4android:tesseract4android:4.8.0` | Pulled from scoped `https://jitpack.io` repository; omits OSD JNI bindings |
| Minimum / Compile SDK | `minSdk = 16`, `compileSdk = 35` | Broad device compatibility with modern Android build tooling |
| Transitive Lifecycle Deps | `androidx.lifecycle:*:2.6.2` (7 modules) | Required by `tesseract4android` internal `ProcessLifecycleOwner` handling |
| Local Unit Test Runner | `junit:junit:4.12` (`src/test/`) | Enables pure JVM verification of threading and option parsing without an emulator |

Sources: [build.gradle](android/build.gradle#L15-L47), [pubspec.yaml](pubspec.yaml#L28-L33)

## Plugin Attachment Lifecycle and Method Channel Contract

`TesseractOcrPlugin` bridges the `"tesseract_ocr"` `MethodChannel` to a per-attachment `RecognitionRunner` instance. During `onAttachedToEngine(FlutterPluginBinding)`, the plugin instantiates the channel on `flutterPluginBinding.getBinaryMessenger()`, registers itself as the `MethodCallHandler`, and constructs a `RecognitionRunner` backed by a `TessBaseApiFactory`. Conversely, `onDetachedFromEngine(FlutterPluginBinding)` atomically detaches `this.runner` (invoking `detached.stop()`) and clears the channel handler (`channel.setMethodCallHandler(null)`), ensuring that neither stray platform-thread calls nor late worker-thread callbacks can interact with a torn-down Flutter engine.

Every incoming `MethodCall` first checks whether `this.runner` is `null`; if the plugin has already been detached from the engine, it immediately responds with `result.error("DETACHED", "Tesseract OCR is not attached to the engine.", null)`. Otherwise, `onMethodCall` dispatches across three distinct branches: `"extractText"`, `"extractHocr"`, and `"detectOrientationScript"`, falling back to `result.notImplemented()` for any unrecognized method.

When handling `"extractText"` or `"extractHocr"`, the plugin extracts `tessData`, `imagePath`, and `imageBytes` from the call arguments. Language resolution defaults to `"eng"` if neither a top-level `language` argument nor a `config` map containing `"language"` is supplied. The boolean `hocr` flag is derived directly from `call.method.equals("extractHocr")`. Raw options passed under the `"options"` key are sanitized by `readOptions(MethodCall)`—which filters out non-`String` keys into a `LinkedHashMap<String, Object>`—and then resolved into an immutable `OcrOptions` container via `OcrOptions.from(...)`.

A critical reliability safeguard in `TesseractOcrPlugin` is the `MethodChannelReply` wrapper, which implements `RecognitionRunner.Reply` around Flutter's `MethodChannel.Result`. Both `success(Object)` and `error(String, String, Object)` guard delivery with an `AtomicBoolean delivered` via `compareAndSet(false, true)`. Because asynchronous worker execution, timeout paths, or exception handlers could theoretically attempt to invoke `Result.success` or `Result.error` more than once (which causes the Flutter engine to throw `IllegalStateException`), `MethodChannelReply` enforces **at-most-once** reply semantics across all execution paths.

Sources: [TesseractOcrPlugin.java](android/src/main/java/io/paratoner/tesseract_ocr/TesseractOcrPlugin.java#L21-L161), [tesseract_ocr.dart](lib/tesseract_ocr.dart#L165-L178)

| Channel Method | Arguments Extracted by Android Plugin | Success Reply | Failure / Error Codes Emitted |
|---|---|---|---|
| `extractText` | `tessData`, `imagePath` \| `imageBytes`, `language` (or `config.language`), `options` | UTF-8 recognized text `String` | `DETACHED`, `INVALID_ARGUMENT`, `tessdata-path-invalid`, `NATIVE_ERROR`, `INIT_ERROR`, `BUSY`, `RECOGNITION_ERROR` |
| `extractHocr` | Identical to `extractText`; sets `hocr = true` | Layout-aware hOCR HTML `String` (`getHOCRText(0)`) | Identical to `extractText` |
| `detectOrientationScript` | None consumed | Never succeeds on Android | `UNSUPPORTED_OSD` (because `tesseract4android:4.8.0` `TessBaseAPI` exposes no OSD result methods or JNI bindings) |
| `default` (any other) | None | None | `notImplemented()` (Flutter standard missing-method response) |

Sources: [TesseractOcrPlugin.java](android/src/main/java/io/paratoner/tesseract_ocr/TesseractOcrPlugin.java#L44-L111), [tesseract_ocr.dart](lib/tesseract_ocr.dart#L190-L200)

## Threaded `RecognitionRunner`: Concurrency, Backpressure, and Handle Affinity

Native Tesseract operations on Android impose two strict constraints that dictate the design of `RecognitionRunner`: first, loading language models (`TessBaseAPI.init`) and executing LSTM recognition (`Recognize`) are blocking CPU-intensive operations that will trigger ANRs if executed on the Flutter platform thread; second, a `TessBaseAPI` C++ handle is **not thread-safe** and must never be initialized, read, or recycled across different threads (Issue #49). To satisfy both constraints simultaneously, `RecognitionRunner` confines all native interactions to a dedicated daemon worker thread named `"tesseract-ocr-recognition"` via a `ThreadPoolExecutor` configured with `corePoolSize = 1`, `maxPoolSize = 1`, and a bounded `LinkedBlockingQueue<Runnable>(MAX_QUEUED_RECOGNITIONS)` where `MAX_QUEUED_RECOGNITIONS = 4`.

Bounding the work queue at 4 pending tasks (5 total in-flight recognitions including the active worker task) with an `AbortPolicy` prevents memory exhaustion when a high-speed document scanner submits pages faster than Tesseract can process them. Without a bound, every queued item would capture raw image byte arrays and hold an unresolved Dart `Future` indefinitely. When the intake queue is saturated and `executor.execute(...)` throws `RejectedExecutionException`, `RecognitionRunner` inspects the `AtomicBoolean attached` flag: if the runner is still attached, it immediately replies with `reply.error("BUSY", "Tesseract is still recognizing earlier images. Try again.", null)`; if `stop()` concurrently shut down the executor, it replies with `DETACHED`.

Synchronous pre-flight validation occurs on the calling thread before any task is submitted to the executor. A `null` `tessDataPath`, or a call lacking both a valid `imagePath` and non-empty `imageBytes`, is rejected immediately with `INVALID_ARGUMENT` without allocating a native handle. Once submitted, `recognizeOnWorkerThread(...)` executes the entire native lifecycle—`dataPathFor` resolution, `factory.create()`, `init()`, `applyOptions()`, `setImage(...)` / `setImageBytes(...)`, `getUtf8Text()` / `getHocrText()`, and `recycle()`—entirely on `"tesseract-ocr-recognition"`. Even if `onDetachedFromEngine` fires while the worker thread is mid-recognition, `RecognitionRunner` never recycles the handle from the detaching thread; instead, it lets the worker finish its native read and release the handle in its `finally` block while checking `if (!attached.get()) return;` before delivering the reply.

Sources: [RecognitionRunner.java](android/src/main/java/io/paratoner/tesseract_ocr/RecognitionRunner.java#L25-L95), [RecognitionRunner.java](android/src/main/java/io/paratoner/tesseract_ocr/RecognitionRunner.java#L129-L202), [RecognitionRunnerTest.java](android/src/test/java/io/paratoner/tesseract_ocr/RecognitionRunnerTest.java#L23-L28)

```mermaid
sequenceDiagram
    participant Dart as Dart UI Isolate
    participant Plugin as TesseractOcrPlugin (Main Thread)
    participant Runner as RecognitionRunner
    participant Worker as Worker Thread ("tesseract-ocr-recognition")
    participant Handle as TessBaseApiHandle (NativeOcrApi)

    Dart->>Plugin: onMethodCall("extractText", args)
    Plugin->>Plugin: readOptions(call) & OcrOptions.from(...)
    Plugin->>Runner: recognize(tessData, imgPath, imgBytes, lang, hocr, opts, MethodChannelReply)
    
    alt Not Attached or Invalid Args
        Runner-->>Plugin: reply.error("DETACHED" / "INVALID_ARGUMENT")
        Plugin-->>Dart: MethodChannel.Result.error(...)
    else Valid & Attached
        Runner->>Worker: executor.execute(recognizeOnWorkerThread)
        alt Queue Saturated (1 active + 4 queued)
            Worker--X-Runner: RejectedExecutionException
            Runner-->>Plugin: reply.error("BUSY")
            Plugin-->>Dart: MethodChannel.Result.error("BUSY")
        else Worker Executes
            Worker->>Runner: dataPathFor(tessDataPath)
            alt Direct layout (not named "tessdata")
                Runner-->>Plugin: reply.error("tessdata-path-invalid")
            else Valid Path
                Worker->>Handle: factory.create()
                Worker->>Handle: init(dataPath, language)
                Worker->>Handle: applyOptions(psm, variables)
                Worker->>Handle: setImage(file) or setImageBytes(bytes)
                Worker->>Handle: getUtf8Text() or getHocrText()
                Worker->>Handle: recycle() [in finally block]
                alt Still Attached
                    Worker-->>Plugin: reply.success(text)
                    Plugin-->>Dart: MethodChannel.Result.success(text)
                else Detached Mid-Flight
                    Worker->>Worker: Drop reply silently
                end
            end
        end
    end
```

| Concurrency & Lifecycle Mechanism | Implementation Detail | Failure / Edge Case Prevented |
|---|---|---|
| Worker Thread Pool | `ThreadPoolExecutor(1, 1, 0L, LinkedBlockingQueue(4))` with daemon thread `"tesseract-ocr-recognition"` | Prevents UI-thread blocking and serializes all access to the non-thread-safe `TessBaseAPI` handle |
| Bounded Intake & Backpressure | `MAX_QUEUED_RECOGNITIONS = 4` + `AbortPolicy` | Prevents unbounded memory growth from queued image buffers; emits `BUSY` on overflow |
| Handle Affinity | Created, used, and recycled inside `recognizeOnWorkerThread` (`finally { recycle(baseApi); }`) | Prevents cross-thread JNI crashes and use-after-free during `onDetachedFromEngine` |
| Detachment Guard | `AtomicBoolean attached` checked before `reply.success` / `reply.error` | Prevents sending `MethodChannel` replies to a disposed Flutter engine |
| Error vs. Exception Containment | `catch (Throwable t)` maps `Error` → `NATIVE_ERROR`, `Exception` → `RECOGNITION_ERROR` | Contains `UnsatisfiedLinkError` (missing `.so`) and bitmap decode failures without crashing the host app |

Sources: [RecognitionRunner.java](android/src/main/java/io/paratoner/tesseract_ocr/RecognitionRunner.java#L47-L89), [RecognitionRunner.java](android/src/main/java/io/paratoner/tesseract_ocr/RecognitionRunner.java#L204-L327)

## Tessdata Path Resolution: Reconciling `<datapath>/tessdata` with Device Directories

A fundamental filesystem discrepancy exists between how `com.googlecode.tesseract.android.TessBaseAPI.init(String dataPath, String language)` locates language models on Android versus how the Dart layer and other native platforms resolve `tessDataPath`. While the bundled asset copy performed by `loadTessDataToAppDocuments` places `<lang>.traineddata` inside `<appDocuments>/tessdata/` and passes `<appDocuments>` as `tessData`, callers using runtime-downloaded or shared tessdata directories (`OCRConfig.tessDataPath`, Issue #56) pass the directory that directly holds the `.traineddata` files. On iOS, macOS, Linux, and Web, the engine reads the file-holding directory directly; on Android, `TessBaseAPI.init` strictly reads `<datapath>/tessdata/<lang>.traineddata`.

`RecognitionRunner.dataPathFor(String tessDataPath)` reconciles these layouts prior to invoking the native engine. First, `holdsTrainedData(directory)` inspects whether `directory` contains at least one file ending in `.traineddata`. If the directory does not directly hold `.traineddata` files, `dataPathFor` returns `tessDataPath` unchanged so `TessBaseAPI.init` can proceed (and report `INIT_ERROR` if the subdirectory is missing). If the directory does hold `.traineddata` files directly and its name is `"tessdata"`, `dataPathFor` returns `directory.getParent()` so that `TessBaseAPI.init` resolves `<parent>/tessdata/<lang>.traineddata`. However, if the directory holds `.traineddata` files directly and is **not** named `"tessdata"` (the direct-layout case), returning the parent directory would point `TessBaseAPI.init` at a non-existent `<parent>/tessdata/` folder. Instead, `dataPathFor` returns `null`, and `RecognitionRunner` immediately rejects the request with error code `"tessdata-path-invalid"` (`TESSDATA_PATH_INVALID`) before touching the native engine.

Sources: [RecognitionRunner.java](android/src/main/java/io/paratoner/tesseract_ocr/RecognitionRunner.java#L36-L45), [RecognitionRunner.java](android/src/main/java/io/paratoner/tesseract_ocr/RecognitionRunner.java#L215-L234), [RecognitionRunner.java](android/src/main/java/io/paratoner/tesseract_ocr/RecognitionRunner.java#L329-L373), [io_helper_io.dart](lib/src/io_helper_io.dart#L11-L25)

| Directory Layout Scenario | Example Path | `holdsTrainedData(dir)` | `dir.getName()` | `dataPathFor(...)` Return Value | Engine / Runner Outcome |
|---|---|---|---|---|---|
| Bundled asset copy parent | `/data/user/0/app/files` (contains `tessdata/eng.traineddata`) | `false` | `"files"` | `/data/user/0/app/files` | Passed to `init` → reads `/data/.../files/tessdata/eng.traineddata` |
| Standard `tessdata` directory | `/sdcard/Download/tessdata` (contains `eng.traineddata`) | `true` | `"tessdata"` | `"/sdcard/Download"` (parent) | Passed to `init` → reads `/sdcard/Download/tessdata/eng.traineddata` |
| Direct-layout non-`tessdata` dir | `/sdcard/Download/tessfiles` (contains `eng.traineddata`) | `true` | `"tessfiles"` | `null` | Rejected immediately with `tessdata-path-invalid` (`TESSDATA_PATH_INVALID`) |
| Empty / non-existent path | `/sdcard/Download/empty` | `false` | `"empty"` | `/sdcard/Download/empty` | Passed to `init` → fails with `INIT_ERROR` |
| Filesystem root `tessdata` | `/tessdata` (contains `eng.traineddata`) | `true` | `"tessdata"` | `"/tessdata"` (`parent == null` fallback) | Passed to `init` |

Sources: [RecognitionRunner.java](android/src/main/java/io/paratoner/tesseract_ocr/RecognitionRunner.java#L352-L373), [RecognitionRunnerTest.java](android/src/test/java/io/paratoner/tesseract_ocr/RecognitionRunnerTest.java#L159-L223)

## Option Resolution and `TessBaseAPI` Native Bridging

While the Dart layer forwards `OCRConfig.options` as a `Map<String, dynamic>`, Android's `TessBaseAPI` separates page segmentation configuration (`setPageSegMode(int)`) from runtime Tesseract variables (`setVariable(String, String)`). `OcrOptions.from(Map<String, Object>)` performs this separation on the Java side so that `RecognitionRunner` and `TessBaseApiHandle` do not need device-bound enum reflection. Specifically, `OcrOptions` extracts `"tessedit_pageseg_mode"` (`PAGE_SEG_MODE_KEY`) using `parsePageSegMode(Object)`, which accepts either a `Number` or a trimmed numeric `String` and verifies that the integer falls within `0..13` (`MIN_PAGE_SEG_MODE` to `MAX_PAGE_SEG_MODE`). Out-of-range (e.g., `"99"`) or non-numeric (e.g., `"auto"`) values are dropped so that the engine's default `PSM_AUTO` (`3`) remains intact rather than triggering an enum lookup failure.

`OcrOptions` also filters out reserved configuration keys (`"language"`, `"engine"`, `"tessDataPath"`, and `"tessedit_ocr_engine_mode"`) that are consumed by the plugin or Dart layer rather than `TessBaseAPI.setVariable`, stringifies all remaining non-null entries into an unmodifiable `Map<String, String> variables`, and defaults to the singleton `OcrOptions.NONE` when empty. For broader details on how `OcrOptionSpec` in Dart mirrors these rules across platforms, see [Tuning Engine Parameters (`TesseractConfig`, `PageSegmentationMode`, and `OcrOptionSpec`)](3-tuning-engine-parameters-tesseractconfig-pagesegmentationmode-and-ocroptionspec).

Inside `TesseractOcrPlugin`, the private static adapter `TessBaseApiHandle` implements `NativeOcrApi` around `com.googlecode.tesseract.android.TessBaseAPI`. Every method except `recycle()` calls `require()` to verify `this.api != null` (throwing `IllegalStateException` if accessed after release). During `init(String dataPath, String language)`, `TessBaseApiHandle` sets `PSM_AUTO` as the baseline segmentation mode immediately after a successful `handle.init(...)`. Then, `applyOptions(Integer pageSegMode, Map<String, String> variables)` applies `handle.setPageSegMode(pageSegMode)` directly using the integer constant when `pageSegMode != null` (avoiding brittle `Enum.ordinal()` lookups), iterates over `variables` calling `handle.setVariable(key, value)`, and silently ignores unrecognized variable names (`setVariable` returning `false`).

For in-memory image recognition via `TesseractOcr.extractTextFromBytes`, `TessBaseApiHandle.setImageBytes(byte[] bytes)` decodes the byte array using `BitmapFactory.decodeByteArray(bytes, 0, bytes.length)` so callers never have to write temporary files to disk. If `BitmapFactory.decodeByteArray` returns `null` (due to a truncated download or unsupported image format), `setImageBytes` throws `IllegalArgumentException("Image bytes could not be decoded as a bitmap.")`, which `RecognitionRunner` catches and reports as `RECOGNITION_ERROR`. Finally, `TessBaseApiHandle.recycle()` sets `this.api = null` **before** invoking `handle.recycle()`, guaranteeing idempotency and preventing any double-free of native memory.

Sources: [OcrOptions.java](android/src/main/java/io/paratoner/tesseract_ocr/OcrOptions.java#L15-L139), [NativeOcrApi.java](android/src/main/java/io/paratoner/tesseract_ocr/NativeOcrApi.java#L6-L61), [TesseractOcrPlugin.java](android/src/main/java/io/paratoner/tesseract_ocr/TesseractOcrPlugin.java#L163-L265)

```mermaid
flowchart TD
    Raw["Raw Channel Map<br/>call.argument('options')"] --> ReadOpts["TesseractOcrPlugin.readOptions<br/>(filter non-String keys)"]
    ReadOpts --> From["OcrOptions.from(Map)"]
    From --> CheckPSM{"Key == 'tessedit_pageseg_mode'?"}
    CheckPSM -- Yes --> Parse["parsePageSegMode(value)<br/>(Integer 0..13 or numeric String)"]
    Parse --> ValidPSM{"In bounds 0..13?"}
    ValidPSM -- Yes --> SetPSM["Set pageSegMode"]
    ValidPSM -- No --> DropPSM["Drop value (keep default PSM_AUTO)"]
    CheckPSM -- No --> CheckRes{"Reserved Key?<br/>(language, engine,<br/>tessDataPath,<br/>tessedit_ocr_engine_mode)"}
    CheckRes -- Yes --> Skip["Skip key"]
    CheckRes -- No --> AddVar["Stringify value into variables Map"]
    
    SetPSM --> Apply["TessBaseApiHandle.applyOptions"]
    AddVar --> Apply
    Apply --> SetMode["handle.setPageSegMode(int)"]
    Apply --> SetVars["handle.setVariable(k, v)"]
```

| Option / Input Category | Example Key & Value | Resolution in `OcrOptions` / `TessBaseApiHandle` | Resulting Native Call on `TessBaseAPI` |
|---|---|---|---|
| Valid Page Segmentation Mode | `tessedit_pageseg_mode: "6"` or `6` | Parsed as `Integer(6)`, `0 <= 6 <= 13` | `setPageSegMode(6)` (`PSM_SINGLE_BLOCK`) |
| Out-of-Range / Invalid PSM | `tessedit_pageseg_mode: "99"` or `"auto"` | `parsePageSegMode` returns `null`; dropped | Keeps default `setPageSegMode(PSM_AUTO)` set during `init` |
| Standard Tesseract Variable | `preserve_interword_spaces: "1"` or `user_defined_dpi: 300` | Stringified to `"1"` and `"300"` in `variables` | `setVariable("preserve_interword_spaces", "1")`, `setVariable("user_defined_dpi", "300")` |
| Reserved Plugin/Dart Keys | `language`, `engine`, `tessDataPath`, `tessedit_ocr_engine_mode` | Filtered out by `isReserved(key)` | Never forwarded to `setVariable` |
| Encoded Image Bytes | `imageBytes: Uint8List([...])` | Passed to `setImageBytes(byte[])` | Decoded via `BitmapFactory.decodeByteArray` → `setImage(Bitmap)` |

Sources: [OcrOptions.java](android/src/main/java/io/paratoner/tesseract_ocr/OcrOptions.java#L29-L98), [OcrOptionsTest.java](android/src/test/java/io/paratoner/tesseract_ocr/OcrOptionsTest.java#L11-L125), [TesseractOcrPlugin.java](android/src/main/java/io/paratoner/tesseract_ocr/TesseractOcrPlugin.java#L195-L232)

## Error Taxonomy and JVM/Device Verification Strategy

Because `RecognitionRunner` interacts with `NativeOcrApi` through a narrow interface, its entire concurrency, path-resolution, and error-handling state machine is verified by `RecognitionRunnerTest` (35+ JUnit 4 test cases) and `OcrOptionsTest` (10 JUnit 4 test cases) on a standard JVM without requiring an Android emulator or native `.so` files. `RecognitionRunnerTest` uses a thread-safe `FakeApi` implementation of `NativeOcrApi` and a `RecordingReply` harness with `CountDownLatch` coordination to verify handle creation/recycling on the worker thread, `BUSY` backpressure when the 4-slot queue saturates, `DETACHED` behavior before and after `stop()`, mid-flight detachment reply suppression, and `dataPathFor` directory resolution. For full end-to-end validation against the actual `libtesseract.so` native library on an Android device or emulator, `example/integration_test/tesseract_ocr_android_test.dart` runs a 5-minute integration test that recognizes `testocr.png` and asserts key text segments. A complete cross-platform reference of all error codes and remediation steps is available in [Error Code Reference and Cross-Platform Troubleshooting Matrix](10-error-code-reference-and-cross-platform-troubleshooting-matrix), and broader testing coverage is detailed in [Unit, Source-Invariant, and End-to-End Integration Testing Strategy](9-unit-source-invariant-and-end-to-end-integration-testing-strategy).

| Error Code Constant | Defined In | Trigger Condition on Android | Native Handle Recycled? |
|---|---|---|---|
| `DETACHED` | `RecognitionRunner.DETACHED` / `TesseractOcrPlugin` | `onMethodCall` or `recognize` invoked after `onDetachedFromEngine` / `runner.stop()` | No (`0` handles created) |
| `INVALID_ARGUMENT` | `RecognitionRunner.INVALID_ARGUMENT` | `tessDataPath` is `null`, or both `imagePath` is `null` and `imageBytes` is `null`/empty | No (`0` handles created) |
| `tessdata-path-invalid` | `RecognitionRunner.TESSDATA_PATH_INVALID` | Directory holds `.traineddata` files directly but is not named `"tessdata"` (`dataPathFor` returns `null`) | No (`0` handles created) |
| `NATIVE_ERROR` | `RecognitionRunner.NATIVE_ERROR` | `factory.create()` returns `null`, or a `Throwable` that is not an `Exception` (e.g., `UnsatisfiedLinkError`) is thrown | Yes (`1` handle recycled in `finally` if created) |
| `INIT_ERROR` | `RecognitionRunner.INIT_ERROR` | `baseApi.init(...)` returns `false` or throws `IllegalArgumentException` | Yes (`1` handle recycled in `finally`) |
| `BUSY` | `RecognitionRunner.BUSY` | 1 recognition is active and `MAX_QUEUED_RECOGNITIONS` (4) slots are already full (`RejectedExecutionException`) | No (rejected before worker execution) |
| `RECOGNITION_ERROR` | `RecognitionRunner.RECOGNITION_ERROR` | `Exception` thrown during `applyOptions`, `setImage`/`setImageBytes` (including undecodable `Bitmap`), or `getUtf8Text`/`getHocrText` | Yes (`1` handle recycled in `finally`) |
| `UNSUPPORTED_OSD` | `TesseractOcrPlugin.onMethodCall` | `detectOrientationScript` called on Android (`tesseract4android:4.8.0` lacks OSD JNI bindings) | No |