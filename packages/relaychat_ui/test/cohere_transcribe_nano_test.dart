import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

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
}

class _DiscoveryOnly extends CohereTranscribeNanoService {
  _DiscoveryOnly(String shared, this.owned) : super(customModelPaths: [shared]);
  final String owned;
  @override
  String defaultInstallPath() => owned;
}
