import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' as crypto;
import 'package:flutter_test/flutter_test.dart';
import 'package:relaychat_ui/src/cohere_transcribe_nano.dart';

void main() {
  final fixture = Platform.environment['RELAYCHAT_NANO_FIXTURES'];
  for (final library in ['libvoxbar_crispasr.so', 'crispasr/libcrispasr.so']) {
    test(
      'real Nano English and Chinese offline speech via $library',
      () async {
        final service = CohereTranscribeNanoService(
          customLibraryPaths: ['$fixture/lib/$library'],
          customModelPaths: ['$fixture/nano.gguf'],
          loopbackServerUrl: '',
        );
        addTearDown(service.cancelPending);
        expect((await service.probeStatus()).crispAsrFfiReady, isTrue);
        for (final language in ['en', 'zh', 'auto']) {
          final sample = language == 'auto' ? 'en' : language;
          final result = await service.transcribeWavFile(
            '$fixture/$sample.wav',
            locale: language,
          );
          expect(
            result.backend,
            startsWith('crispasr-ffi'),
            reason: result.reason,
          );
          expect(
            result.text,
            sample == 'en' ? contains('country') : contains('语音识别'),
          );
        }
      },
      skip: fixture == null,
      timeout: const Timeout(Duration(minutes: 4)),
    );
  }

  final svFixture = Platform.environment['RELAYCHAT_SENSEVOICE_FIXTURES'];
  test(
    'real SenseVoice Small Mandarin, Cantonese, and English offline speech via librelaychat_sherpa.so',
    () async {
      final service = CohereTranscribeNanoService(
        activeModelId: SenseVoiceSmallSpec.modelId,
        customSherpaLibraryPaths: [
          '$svFixture/lib/librelaychat_sherpa.so',
          '$svFixture/lib/libvoxbar_sherpa.so',
        ],
        customSenseVoiceModelDirs: ['$svFixture/sensevoice-small-int8'],
        loopbackServerUrl: '',
      );
      addTearDown(service.cancelPending);
      final st = await service.probeStatus();
      expect(st.sherpaFfiReady, isTrue);
      expect(st.isSenseVoiceReady, isTrue);

      final en = await service.transcribeWavFile(
        '$svFixture/en_jfk.wav',
        locale: 'en-US',
      );
      expect(en.ok, isTrue, reason: en.reason);
      expect(en.backend, 'sherpa-onnx-ffi:sensevoice-small-int8');
      expect(en.text!.toLowerCase(), contains('country'));

      final zh = await service.transcribeWavFile(
        '$svFixture/zh.wav',
        locale: 'zh-CN',
      );
      expect(zh.ok, isTrue, reason: zh.reason);
      expect(zh.text, contains('开放'));

      final yue = await service.transcribeWavFile(
        '$svFixture/yue.wav',
        locale: 'zh-HK',
      );
      expect(yue.ok, isTrue, reason: yue.reason);
      expect(yue.text, contains('意思'));

      // Unsupported language falls back cleanly to auto-detect.
      final deFallback = await service.transcribeWavFile(
        '$svFixture/en_jfk.wav',
        locale: 'de-DE',
      );
      expect(deFallback.ok, isTrue, reason: deFallback.reason);
      expect(deFallback.text!.toLowerCase(), contains('country'));
    },
    skip: svFixture == null,
    timeout: const Timeout(Duration(minutes: 4)),
  );

  late Directory dir;
  setUp(() async {
    await Directory('build').create();
    dir = await Directory('build').createTemp('nano-test-');
  });
  tearDown(() async => dir.delete(recursive: true));

  test(
    'shim gets float PCM, retains the session and unloads on idle',
    () async {
      final library = '${dir.absolute.path}/shim.so';
      final log = File('${dir.absolute.path}/events');
      final compile = await Process.run(
        'cc',
        [
          '-shared',
          '-fPIC',
          '-DTEST_LOG_PATH="${log.path}"',
          'test/fixtures/nano_shim.c',
          '-o',
          library,
        ],
        environment: {'TMPDIR': dir.absolute.path},
      );
      expect(compile.exitCode, 0, reason: compile.stderr.toString());
      final model = File('${dir.path}/model')..createSync();
      final wav = File('${dir.path}/voice.wav')
        ..writeAsBytesSync([
          ...'RIFF'.codeUnits,
          40,
          0,
          0,
          0,
          ...'WAVEfmt '.codeUnits,
          16,
          0,
          0,
          0,
          1,
          0,
          1,
          0,
          128,
          62,
          0,
          0,
          0,
          125,
          0,
          0,
          2,
          0,
          16,
          0,
          ...'data'.codeUnits,
          4,
          0,
          0,
          0,
          0,
          128,
          0,
          64,
        ]);
      final service = CohereTranscribeNanoService(
        customLibraryPaths: [library],
        customModelPaths: [model.path],
        loopbackServerUrl: '',
        idleTimeout: const Duration(milliseconds: 200),
      );
      addTearDown(service.cancelPending);
      for (var i = 0; i < 2; i++) {
        final result = await service.transcribeWavFile(
          wav.path,
          locale: 'zh-CN',
        );
        expect(result.text, '你好', reason: result.reason);
      }
      expect(log.readAsStringSync(), 'OFF');
      for (var i = 0; i < 100 && log.lengthSync() < 4; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
      expect(log.readAsStringSync(), 'OFFR');
    },
    skip: !Platform.isLinux,
  );

  test('discovered model is never a download or delete target', () async {
    final file = File('${dir.path}/shared.gguf')..writeAsStringSync('shared');
    final service = _DiscoveryOnly(file.path, '${dir.path}/owned.gguf');
    expect(
      CohereTranscribeNanoService(customModelPaths: [file.path])
          .defaultInstallPath(),
      isNot(file.path),
    );
    expect(await service.resolveInstalledModelPath(), file.path);
    expect(await service.deleteInstalledModel(), isFalse);
    expect(file.readAsStringSync(), 'shared');
  });

  test('symlinked model directory does not confer ownership', () async {
    final shared = Directory('${dir.path}/shared')..createSync();
    final file = File('${shared.path}/model.gguf')..writeAsStringSync('shared');
    final alias = Link('${dir.path}/alias')..createSync(shared.absolute.path);
    final service = _DiscoveryOnly(file.path, '${alias.path}/model.gguf');
    expect(await service.deleteInstalledModel(), isFalse);
    expect((await service.downloadModel()).reason, 'shared_model_path');
    expect(file.readAsStringSync(), 'shared');
  }, skip: Platform.isWindows);

  test(
    'oversized voice notes are rejected before contacting a runner',
    () async {
      final wav = File('${dir.path}/large.wav')
        ..writeAsBytesSync(Uint8List(4000000));
      final service = CohereTranscribeNanoService();
      addTearDown(service.cancelPending);
      expect(
        (await service.transcribeWavFile(wav.path)).reason,
        'audio_too_large',
      );
    },
  );

  test('busy, cancellation and timeout bound a stalled local runner', () async {
    final wav = File('${dir.path}/voice.wav')..writeAsBytesSync(Uint8List(44));
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    final started = Completer<void>();
    server.listen((request) {
      if (!started.isCompleted) started.complete();
    });
    final url = 'http://localhost:${server.port}';
    final service = CohereTranscribeNanoService(loopbackServerUrl: url);
    final result = service.transcribeWavFile(wav.path);
    await started.future.timeout(const Duration(seconds: 5));
    expect(
      (await service.transcribeWavFile(wav.path)).reason,
      'transcription_busy',
    );
    service.cancelPending();
    expect((await result).reason, 'transcription_cancelled');
    final timed = CohereTranscribeNanoService(
      loopbackServerUrl: url,
      inferenceTimeout: const Duration(milliseconds: 200),
    );
    expect(
      (await timed.transcribeWavFile(wav.path)).reason,
      'transcription_timeout',
    );
  });

  test('SenseVoice sherpa shim receives 2 threads, normalized zh/yue/auto lang, retains session, and unloads on idle', () async {
    final library = '${dir.absolute.path}/sherpa_shim.so';
    final log = File('${dir.absolute.path}/sherpa_events');
    final compile = await Process.run(
      'cc',
      [
        '-shared',
        '-fPIC',
        '-DTEST_LOG_PATH="${log.path}"',
        'test/fixtures/sherpa_shim.c',
        '-o',
        library,
      ],
      environment: {'TMPDIR': dir.absolute.path},
    );
    expect(compile.exitCode, 0, reason: compile.stderr.toString());
    final svDir = Directory('${dir.path}/sensevoice-small-int8')..createSync();
    File('${svDir.path}/sensevoice-small.int8.onnx').writeAsStringSync('x');
    File('${svDir.path}/tokens.txt').writeAsStringSync('a 0\n');
    final wav = File('${dir.path}/voice.wav')
      ..writeAsBytesSync([
        ...'RIFF'.codeUnits,
        40,
        0,
        0,
        0,
        ...'WAVEfmt '.codeUnits,
        16,
        0,
        0,
        0,
        1,
        0,
        1,
        0,
        128,
        62,
        0,
        0,
        0,
        125,
        0,
        0,
        2,
        0,
        16,
        0,
        ...'data'.codeUnits,
        4,
        0,
        0,
        0,
        0,
        128,
        0,
        64,
      ]);

    final service = CohereTranscribeNanoService(
      activeModelId: SenseVoiceSmallSpec.modelId,
      customSenseVoiceModelDirs: [svDir.path],
      customSherpaLibraryPaths: [library],
      loopbackServerUrl: '',
      idleTimeout: const Duration(milliseconds: 200),
    );
    addTearDown(service.cancelPending);

    final st = await service.probeStatus();
    expect(st.sherpaFfiReady, isTrue);
    expect(st.hasSenseVoiceModel, isTrue);
    expect(st.isSenseVoiceReady, isTrue);
    expect(st.isActiveReady, isTrue);

    final zhRes = await service.transcribeWavFile(wav.path, locale: 'zh-CN');
    expect(zhRes.ok, isTrue, reason: zhRes.reason);
    expect(zhRes.text, '你好世界');
    expect(zhRes.backend, 'sherpa-onnx-ffi:sensevoice-small-int8');

    final yueRes = await service.transcribeWavFile(wav.path, locale: 'zh-HK');
    expect(yueRes.ok, isTrue, reason: yueRes.reason);
    expect(yueRes.text, '早晨你好');

    // Unsupported language (de) falls back to auto ("") instead of failing.
    final fallbackRes = await service.transcribeWavFile(
      wav.path,
      locale: 'de-DE',
    );
    expect(fallbackRes.ok, isTrue, reason: fallbackRes.reason);
    expect(fallbackRes.text, 'auto fallback ok');

    expect(log.readAsStringSync(), 'OFFF');
    for (var i = 0; i < 100 && log.lengthSync() < 5; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
    expect(log.readAsStringSync(), 'OFFFR');
  }, skip: !Platform.isLinux);

  test('SenseVoice multi-file SHA-256 download, corrupt rejection, directory validation, and read-only discovery protection', () async {
    // Language normalization matches VoxBar voxbar_sherpa_lang_for
    expect(
      CohereTranscribeNanoService.normalizeSenseVoiceLanguageCode('zh-CN'),
      'zh',
    );
    expect(
      CohereTranscribeNanoService.normalizeSenseVoiceLanguageCode('zh-HK'),
      'yue',
    );
    expect(
      CohereTranscribeNanoService.normalizeSenseVoiceLanguageCode('yue'),
      'yue',
    );
    expect(
      CohereTranscribeNanoService.normalizeSenseVoiceLanguageCode('en_US'),
      'en',
    );
    expect(
      CohereTranscribeNanoService.normalizeSenseVoiceLanguageCode('ja-JP'),
      'ja',
    );
    expect(
      CohereTranscribeNanoService.normalizeSenseVoiceLanguageCode('ko'),
      'ko',
    );
    expect(
      CohereTranscribeNanoService.normalizeSenseVoiceLanguageCode('de'),
      '',
    );
    expect(
      CohereTranscribeNanoService.normalizeSenseVoiceLanguageCode('system'),
      '',
    );

    // Directory validation rejects aux VAD & multi-file encoder/decoder layouts
    final badMulti = Directory('${dir.path}/bad-multi')..createSync();
    File('${badMulti.path}/encoder.onnx').writeAsStringSync('x');
    File('${badMulti.path}/tokens.txt').writeAsStringSync('t 0\n');
    expect(
      CohereTranscribeNanoService.inspectSenseVoiceDir(badMulti.path),
      isNull,
    );

    final nested = Directory('${dir.path}/nested/inner')
      ..createSync(recursive: true);
    File('${nested.path}/silero_vad.onnx').writeAsStringSync('vad');
    File('${nested.path}/model.int8.onnx').writeAsStringSync('sv');
    File('${nested.path}/tokens.txt').writeAsStringSync('t 0\n');
    final foundNested = CohereTranscribeNanoService.inspectSenseVoiceDir(
      '${dir.path}/nested',
    );
    expect(foundNested, isNotNull);
    expect(foundNested!.modelPath, endsWith('model.int8.onnx'));

    // Real multi-file loopback HTTP download with SHA-256 verification
    final onnxBytes = Uint8List.fromList(utf8.encode('FAKE_SENSEVOICE_ONNX'));
    final tokBytes = Uint8List.fromList(utf8.encode('a 0\nb 1\n'));
    final onnxSha = crypto.sha256.convert(onnxBytes).toString();
    final tokSha = crypto.sha256.convert(tokBytes).toString();

    final srv = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => srv.close(force: true));
    srv.listen((req) async {
      req.response.statusCode = 200;
      if (req.uri.path.endsWith('.onnx')) {
        req.response.add(onnxBytes);
      } else {
        req.response.add(tokBytes);
      }
      await req.response.close();
    });

    final ownedDir = '${dir.path}/owned/sensevoice-small-int8';
    final downloader = _SenseVoiceOwned(ownedDir);
    final badRes = await downloader.downloadSenseVoiceModel(
      artifactsOverride: [
        OfflineAsrFileArtifact(
          fileName: SenseVoiceSmallSpec.fileName,
          downloadUrl: 'http://127.0.0.1:${srv.port}/model.int8.onnx',
          sizeBytes: onnxBytes.length,
          sha256: '0' * 64,
        ),
        OfflineAsrFileArtifact(
          fileName: SenseVoiceSmallSpec.tokensFileName,
          downloadUrl: 'http://127.0.0.1:${srv.port}/tokens.txt',
          sizeBytes: tokBytes.length,
          sha256: tokSha,
        ),
      ],
    );
    expect(badRes.ok, isFalse);
    expect(badRes.reason, 'sha256_mismatch');
    expect(Directory(ownedDir).existsSync(), isFalse);

    var sawProgress = false;
    final okRes = await downloader.downloadSenseVoiceModel(
      onProgress: (p) {
        if (p > 0) sawProgress = true;
      },
      artifactsOverride: [
        OfflineAsrFileArtifact(
          fileName: SenseVoiceSmallSpec.fileName,
          downloadUrl: 'http://127.0.0.1:${srv.port}/model.int8.onnx',
          sizeBytes: onnxBytes.length,
          sha256: onnxSha,
        ),
        OfflineAsrFileArtifact(
          fileName: SenseVoiceSmallSpec.tokensFileName,
          downloadUrl: 'http://127.0.0.1:${srv.port}/tokens.txt',
          sizeBytes: tokBytes.length,
          sha256: tokSha,
        ),
      ],
    );
    expect(okRes.ok, isTrue, reason: okRes.reason);
    expect(sawProgress, isTrue);
    expect(await downloader.resolveInstalledSenseVoiceDir(), ownedDir);
    expect(await downloader.deleteInstalledSenseVoiceModel(), isTrue);
    expect(Directory(ownedDir).existsSync(), isFalse);

    // Shared VoxBar directory is strictly read-only
    final shared = Directory('${dir.path}/shared-voxbar/sensevoice-small-int8')
      ..createSync(recursive: true);
    File('${shared.path}/sensevoice-small.int8.onnx').writeAsStringSync('sv');
    File('${shared.path}/tokens.txt').writeAsStringSync('a 0\n');
    final roService = _SenseVoiceDiscoveryOnly(
      shared.path,
      '${dir.path}/never-here/sensevoice-small-int8',
    );
    expect(await roService.resolveInstalledSenseVoiceDir(), shared.path);
    expect(await roService.deleteInstalledSenseVoiceModel(), isFalse);
    expect(Directory(shared.path).existsSync(), isTrue);

    // Loopback SenseVoice transcription sends model=sensevoice-small-int8
    final wav = File('${dir.path}/sv.wav')
      ..writeAsBytesSync(Uint8List.fromList([82, 73, 70, 70, 1, 2, 3, 4]));
    String? captured;
    final asrSrv = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => asrSrv.close(force: true));
    asrSrv.listen((req) async {
      captured = await utf8.decoder.bind(req).join();
      req.response.statusCode = 200;
      req.response.headers.contentType = ContentType.json;
      req.response.write(jsonEncode({'text': '粤语普通话混合识别正常'}));
      await req.response.close();
    });
    final lbService = CohereTranscribeNanoService(
      activeModelId: SenseVoiceSmallSpec.modelId,
      loopbackServerUrl: 'http://127.0.0.1:${asrSrv.port}',
    );
    addTearDown(lbService.cancelPending);
    final lbRes = await lbService.transcribeWavFile(wav.path, locale: 'zh-HK');
    expect(lbRes.ok, isTrue, reason: lbRes.reason);
    expect(lbRes.text, '粤语普通话混合识别正常');
    expect(lbRes.backend, 'sherpa-onnx-loopback:sensevoice-small-int8');
    expect(captured, contains(SenseVoiceSmallSpec.modelId));
    expect(captured, contains('yue'));

    // #37: Persistent mobile modelsRootDir + free-space guard + async inspect
    final mobileRoot = '${dir.path}/vault/models';
    final mobileSvc = CohereTranscribeNanoService(modelsRootDir: mobileRoot);
    expect(
      mobileSvc.defaultInstallPath(),
      '$mobileRoot/${CohereTranscribeNanoSpec.fileName}',
    );
    expect(
      mobileSvc.defaultSenseVoiceInstallDir(),
      '$mobileRoot/${SenseVoiceSmallSpec.directoryName}',
    );
    expect(
      await CohereTranscribeNanoService.inspectSenseVoiceDirAsync(
        '${dir.path}/nested',
      ),
      isNotNull,
    );
    final noSpace = await mobileSvc.downloadModel(
      downloadUriOverride: Uri.parse('http://127.0.0.1:${srv.port}/m.gguf'),
      expectedSha256Override: onnxSha,
      requiredFreeBytesOverride: 1 << 60, // 1 EiB > any real disk
    );
    expect(noSpace.ok, isFalse);
    expect(noSpace.reason, 'insufficient_disk_space');

    // #38: Background-isolate download cancellation cleans up cleanly
    final stalled = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => stalled.close(force: true));
    final gotReq = Completer<void>();
    stalled.listen((req) async {
      req.response.statusCode = 200;
      req.response.contentLength = 1024 * 1024;
      req.response.add(Uint8List(64));
      await req.response.flush();
      if (!gotReq.isCompleted) gotReq.complete();
    });
    final cancelSvc = CohereTranscribeNanoService(modelsRootDir: mobileRoot);
    final cancelFut = cancelSvc.downloadModel(
      downloadUriOverride: Uri.parse(
        'http://127.0.0.1:${stalled.port}/slow.gguf',
      ),
      expectedSha256Override: onnxSha,
      requiredFreeBytesOverride: 0,
    );
    await gotReq.future.timeout(const Duration(seconds: 5));
    cancelSvc.cancelActiveDownload();
    final cancelRes = await cancelFut.timeout(const Duration(seconds: 5));
    expect(cancelRes.ok, isFalse);
    expect(cancelRes.reason, 'download_cancelled');

    // #40: Release-mode library pinning refuses untrusted external customLibraryPaths
    final pinned = CohereTranscribeNanoService(
      allowExternalLibraries: false,
      customSherpaLibraryPaths: ['${dir.path}/nonexistent_untrusted.so'],
      customLibraryPaths: ['${dir.path}/nonexistent_untrusted_crisp.so'],
    );
    expect(pinned.probeSherpaFfiAvailable(), isFalse);
    expect(pinned.probeCrispAsrFfiAvailable(), isFalse);
  });
}

class _DiscoveryOnly extends CohereTranscribeNanoService {
  _DiscoveryOnly(String shared, this.owned) : super(customModelPaths: [shared]);
  final String owned;
  @override
  String defaultInstallPath() => owned;
}

class _SenseVoiceOwned extends CohereTranscribeNanoService {
  _SenseVoiceOwned(this.ownedDir)
    : super(activeModelId: SenseVoiceSmallSpec.modelId);
  final String ownedDir;
  @override
  String defaultSenseVoiceInstallDir() => ownedDir;
}

class _SenseVoiceDiscoveryOnly extends CohereTranscribeNanoService {
  _SenseVoiceDiscoveryOnly(String shared, this.ownedDir)
    : super(
        activeModelId: SenseVoiceSmallSpec.modelId,
        customSenseVoiceModelDirs: [shared],
      );
  final String ownedDir;
  @override
  String defaultSenseVoiceInstallDir() => ownedDir;
}
