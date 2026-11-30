import 'dart:async';
import 'dart:convert';
import 'dart:io';

String get repositoryRoot =>
    File('native/relaychat_nostr/Cargo.toml').existsSync()
        ? Directory.current.path
        : Directory.current.parent.parent.path;

String get nativeTestLibrary =>
    Platform.environment['RELAYCHAT_NATIVE_TEST_LIBRARY'] ??
    '$repositoryRoot/native/relaychat_nostr/target/debug/librelaychat_nostr.so';

class LocalRelay {
  LocalRelay._(this.process, this.url);

  final Process process;
  final String url;

  static Future<LocalRelay> start() async {
    final executable = Platform.environment['RELAYCHAT_TEST_RELAY_BIN'] ??
        '$repositoryRoot/native/relaychat_nostr/target/debug/examples/local_relay';
    if (!File(executable).existsSync() ||
        !File(nativeTestLibrary).existsSync()) {
      throw StateError(
          'Build the native library and local_relay example first.');
    }
    final process = await Process.start(executable, []);
    unawaited(process.stderr.drain<void>());
    try {
      final url = await process.stdout
          .transform(utf8.decoder)
          .transform(const LineSplitter())
          .first
          .timeout(const Duration(seconds: 10));
      final probe =
          await WebSocket.connect(url).timeout(const Duration(seconds: 5));
      await probe.first.timeout(const Duration(seconds: 5));
      await probe.close();
      return LocalRelay._(process, url);
    } catch (_) {
      process.kill();
      await process.exitCode;
      rethrow;
    }
  }

  Future<void> close() async {
    process.kill();
    try {
      await process.exitCode.timeout(const Duration(seconds: 5));
    } on TimeoutException {
      process.kill(ProcessSignal.sigkill);
      await process.exitCode;
    }
  }
}
