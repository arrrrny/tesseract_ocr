import 'dart:convert';
import 'dart:js_interop';
import 'dart:js_interop_unsafe';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:tesseract_ocr/ocr_engine_config.dart';
import 'package:tesseract_ocr/tesseract_ocr.dart';
import 'package:tesseract_ocr/tesseract_ocr_web.dart';

const String _loaderScriptSelector = 'script[data-tesseract-ocr-loader]';

JSObject get _loaderScripts =>
    (globalContext['document'] as JSObject).callMethod<JSObject>(
      'querySelectorAll'.toJS,
      _loaderScriptSelector.toJS,
    );

int get _loaderScriptCount =>
    _loaderScripts.getProperty<JSNumber>('length'.toJS).toDartInt;

void _removeLoaderScripts() {
  final JSObject scripts = _loaderScripts;
  while (scripts.getProperty<JSNumber>('length'.toJS).toDartInt > 0) {
    scripts
        .callMethod<JSObject>('item'.toJS, 0.toJS)
        .callMethod<JSAny?>('remove'.toJS);
  }
}

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  testWidgets(
    'failed CDN load removes the script tag so a later call can retry',
    (_) async {
      expect(kIsWeb, isTrue);

      _removeLoaderScripts();
      globalContext.delete('Tesseract'.toJS);
      TesseractOcrWeb.debugResetScriptLoader();
      TesseractOcrWeb.debugScriptUrlOverride = 'invalid://tesseract.min.js';
      addTearDown(() {
        TesseractOcrWeb.debugScriptUrlOverride = null;
        TesseractOcrWeb.debugResetScriptLoader();
      });

      final TesseractOcrWeb plugin = TesseractOcrWeb();
      await expectLater(
        () => plugin.handleMethodCall(
          const MethodCall('extractText', <String, dynamic>{
            'imagePath': 'data:image/png;base64,AA==',
            'language': 'eng',
            'engine': 'tesseract',
          }),
        ),
        throwsA(
          isA<PlatformException>().having(
            (PlatformException error) => error.code,
            'code',
            'TESSERACT_JS_LOAD_FAILED',
          ),
        ),
      );
      expect(_loaderScriptCount, 0);
    },
    timeout: const Timeout(Duration(seconds: 30)),
  );

  testWidgets(
    'extractText skips bundled verification with a custom tessDataPath',
    (_) async {
      expect(kIsWeb, isTrue);

      // A custom tessData override carries its own traineddata, so the bundled
      // config must not gate it: an unbundled language must NOT raise
      // TESSDATA_NOT_FOUND. The load fails later (unreachable URL) instead.
      final TesseractOcrWeb plugin = TesseractOcrWeb();
      await expectLater(
        () => plugin.handleMethodCall(
          const MethodCall('extractText', <String, dynamic>{
            'imagePath': 'data:image/png;base64,AA==',
            'language': 'nonexistent',
            'engine': 'tesseract',
            'tessData': 'https://example.com/tessdata',
          }),
        ),
        throwsA(
          isA<PlatformException>().having(
            (PlatformException error) => error.code,
            'code',
            isNot('TESSDATA_NOT_FOUND'),
          ),
        ),
      );
    },
  );

  testWidgets(
    'extractText recognizes meaningful text using Web Tesseract.js',
    (_) async {
      expect(
        kIsWeb,
        isTrue,
        reason: 'This fixture validates the Web plugin.',
      );

      const assetPath = 'packages/tesseract_ocr/images/testocr.png';
      final imageData = await rootBundle.load(assetPath);
      final bytes = imageData.buffer.asUint8List(
        imageData.offsetInBytes,
        imageData.lengthInBytes,
      );
      final dataUrl = 'data:image/png;base64,${base64Encode(bytes)}';

      final defaultRawText = await TesseractOcr.extractText(dataUrl);
      final defaultNormalized =
          defaultRawText.replaceAll(RegExp(r'\s+'), ' ').trim().toLowerCase();
      expect(
        defaultNormalized,
        contains('this is a lot of 12 point text to test the ocr code'),
        reason: 'Default Web OCR output: ${jsonEncode(defaultRawText)}',
      );

      final rawText = await TesseractOcr.extractText(
        assetPath,
        config: const OCRConfig(
          language: 'eng',
          engine: OCREngine.tesseract,
        ),
      );
      final normalizedText =
          rawText.replaceAll(RegExp(r'\s+'), ' ').trim().toLowerCase();
      final reason = 'Raw Web OCR output: ${jsonEncode(rawText)}';

      expect(
        normalizedText,
        contains('this is a lot of 12 point text to test the ocr code'),
        reason: reason,
      );
      expect(
        normalizedText,
        contains('the quick brown dog jumped over the lazy fox'),
        reason: reason,
      );
    },
    timeout: const Timeout(Duration(minutes: 5)),
  );

  testWidgets(
    'extractText supports bundled legacy and LSTM traineddata on Web',
    (_) async {
      expect(kIsWeb, isTrue);

      const assetPath = 'packages/tesseract_ocr/images/testocr.png';
      final ocrbText = await TesseractOcr.extractText(
        assetPath,
        config: const OCRConfig(
          language: 'OCRB',
          engine: OCREngine.tesseract,
        ),
      );
      expect(ocrbText, isA<String>());
    },
    timeout: const Timeout(Duration(minutes: 5)),
  );

  testWidgets(
    'extractText reports corrupt image input',
    (_) async {
      expect(kIsWeb, isTrue);

      final TesseractOcrWeb plugin = TesseractOcrWeb();
      await expectLater(
        () => plugin.handleMethodCall(
          const MethodCall('extractText', <String, dynamic>{
            'imagePath': 'data:image/png;base64,AA==',
            'language': 'eng',
            'engine': 'tesseract',
            'tessData':
                'https://cdn.jsdelivr.net/npm/@tesseract.js-data/eng/4.0.0_best_int',
            'options': <String, dynamic>{'gzip': true},
          }),
        ),
        throwsA(
          isA<PlatformException>().having(
            (PlatformException error) => error.code,
            'code',
            'OCR_PROCESS_ERROR',
          ),
        ),
      );
    },
    timeout: const Timeout(Duration(minutes: 5)),
  );

  testWidgets(
    'extractText rejects Apple Vision engine on Web',
    (_) async {
      expect(kIsWeb, isTrue);

      await expectLater(
        () => TesseractOcr.extractText(
          'packages/tesseract_ocr/images/testocr.png',
          config: const OCRConfig(engine: OCREngine.vision),
        ),
        throwsA(isA<UnsupportedError>()),
      );
    },
  );
}
