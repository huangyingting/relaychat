import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:relaychat_core/relaychat_core.dart';
import 'package:relaychat_native/relaychat_native.dart';
import 'package:test/test.dart';

import 'support/relay.dart';

String? _resolveRelaychatdBinary() {
  final override = Platform.environment['RELAYCHAT_TEST_RELAYCHATD_BIN'];
  if (override != null && override.isNotEmpty && File(override).existsSync()) {
    return override;
  }
  final ext = Platform.isWindows ? '.exe' : '';
  final rel =
      File('$repositoryRoot/services/relaychatd/target/release/relaychatd$ext');
  final dbg =
      File('$repositoryRoot/services/relaychatd/target/debug/relaychatd$ext');
  if (rel.existsSync() && dbg.existsSync()) {
    final diff = rel.lastModifiedSync().difference(dbg.lastModifiedSync());
    return diff.inSeconds >= -30 ? rel.path : dbg.path;
  }
  if (rel.existsSync()) return rel.path;
  if (dbg.existsSync()) return dbg.path;
  return null;
}

Future<int> _pickFreePort() async {
  final sock = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
  final port = sock.port;
  await sock.close();
  return port;
}

Future<({Process proc, String baseUrl, Directory workDir})>
    _spawnRealRelaychatd({required String metricsToken}) async {
  final bin = _resolveRelaychatdBinary();
  if (bin == null) {
    throw StateError(
      'relaychatd binary missing. Run `cargo build --manifest-path services/relaychatd/Cargo.toml --bin relaychatd` first.',
    );
  }
  final workDir = await Directory.systemTemp.createTemp('rc_e2e_daemon_');
  final port = await _pickFreePort();
  final baseUrl = 'http://127.0.0.1:$port';
  final proc = await Process.start(
    bin,
    [
      '--listen',
      '127.0.0.1:$port',
      '--db',
      '${workDir.path}/relaychatd.sqlite3',
      '--blob-dir',
      '${workDir.path}/blobs',
      '--public-url',
      baseUrl,
      '--trust-proxy',
      '--metrics-token',
      metricsToken,
    ],
  );
  // Drain stdio so the child process never blocks on full OS pipes.
  unawaited(proc.stdout.drain<void>());
  unawaited(proc.stderr.drain<void>());

  final client = HttpClient();
  final deadline = DateTime.now().add(const Duration(seconds: 8));
  try {
    while (DateTime.now().isBefore(deadline)) {
      try {
        final req = await client.getUrl(Uri.parse('$baseUrl/v1/healthz'));
        final res = await req.close();
        await res.drain<void>();
        if (res.statusCode == 200) {
          return (proc: proc, baseUrl: baseUrl, workDir: workDir);
        }
      } catch (_) {}
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }
  } finally {
    client.close(force: true);
  }
  proc.kill(ProcessSignal.sigkill);
  await workDir.delete(recursive: true);
  throw StateError('relaychatd failed to pass /v1/healthz within 8s');
}

void main() {
  late LocalRelay relay;

  setUpAll(() async => relay = await LocalRelay.start());
  tearDownAll(() => relay.close());

  test(
    'real librelaychat_nostr + real relaychatd: KEK1 vault, NIP-98 session, Blossom upload/download, diagnostics summary, restart recovery & zero-plaintext wipe',
    () async {
      const metricsToken = 'e2e-metrics-000001';
      final daemon = await _spawnRealRelaychatd(metricsToken: metricsToken);
      final dataDir = await Directory.systemTemp.createTemp('rc_real_stack_');
      final sampleFile = File('${dataDir.path}/secret_report.txt');
      const secretPayload = 'TOP-SECRET-E2E-PAYLOAD-987654321';
      const secretMsgText = 'ULTRA-PRIVATE-NOTE-TO-SELF-424242';
      await sampleFile.writeAsString(secretPayload);

      addTearDown(() async {
        daemon.proc.kill(ProcessSignal.sigterm);
        await daemon.proc.exitCode.timeout(const Duration(seconds: 3),
            onTimeout: () {
          daemon.proc.kill(ProcessSignal.sigkill);
          return -1;
        });
        await daemon.workDir
            .delete(recursive: true)
            .catchError((Object _) => daemon.workDir);
        await dataDir.delete(recursive: true).catchError((Object _) => dataDir);
      });

      final kekBytes = Uint8List.fromList(List<int>.generate(32, (i) => i + 7));
      final kekB64 = base64Encode(kekBytes);
      final wrongKekB64 =
          base64Encode(Uint8List.fromList(List<int>.filled(32, 0xAA)));

      final gw = await WorkerIsolateEngineGateway.open(
        libraryPath: nativeTestLibrary,
        dataDir: dataDir.path,
        vaultKekBase64: kekB64,
      );
      final ctrl = RelayChatController(gw);
      try {
        await ctrl.initialize();

        // 1. Verify KEK1 hardware-wrapped vault.key on disk (never raw 32-byte key).
        final vaultKeyBytes =
            await File('${dataDir.path}/vault.key').readAsBytes();
        expect(utf8.decode(vaultKeyBytes.sublist(0, 4)), 'KEK1');

        final endpoints = EndpointConfig(
          relays: [relay.url],
          dmRelays: [relay.url],
          blossomUrl: daemon.baseUrl,
          serviceUrl: daemon.baseUrl,
        );
        await ctrl.createNostrAccount(
          displayName: 'E2E Sovereign',
          endpoints: endpoints,
        );
        final acct = ctrl.activeAccount!;
        expect(acct.nostrPublicKey, isNotNull);

        // 2. Register real NIP-98 + Ed25519 JWS device session on live relaychatd.
        await ctrl.registerDeviceSession(platform: 'linux');
        expect(ctrl.errorMessage, isNull);
        expect(ctrl.deviceSessionRegistered, isTrue);

        // 3. Create self-DM conversation, send encrypted message & Blossom attachment.
        final conv = await ctrl.createConversation(
          plane: 'nostr',
          cryptoSuite: 'nip17',
          kind: 'direct',
          title: 'Vault E2E Self',
          invitees: [acct.nostrPublicKey!],
        );
        expect(conv, isNotNull);
        await ctrl.sendComposerText(secretMsgText);
        await ctrl.sendEncryptedAttachment(
          filePath: sampleFile.path,
          mimeType: 'text/plain',
        );
        expect(ctrl.errorMessage, isNull);

        final msgs = ctrl.timelineFor(conv!.conversationId);
        expect(msgs.any((m) => m.decryptedBody == secretMsgText), isTrue);
        final mediaMsg = msgs.firstWhere((m) => m.attachments.isNotEmpty);
        final att = mediaMsg.attachments.first;
        expect(att.ciphertextSha256, isNotEmpty);

        // Download back from real relaychatd Blossom and verify at-rest RCAT1 encryption
        // on disk + in-memory decrypted bytes (Alert #4).
        final downloaded = await ctrl.downloadAttachment(att.attachmentId);
        expect(downloaded, isNotNull);
        expect(downloaded!.localCachePath, isNotNull);
        final onDisk = await File(downloaded.localCachePath!).readAsBytes();
        expect(utf8.decode(onDisk.take(5).toList()), 'RCAT1');
        final decryptedBytes = await ctrl.readAttachmentBytes(att.attachmentId);
        expect(decryptedBytes, isNotNull);
        expect(utf8.decode(decryptedBytes!), secretPayload);

        // 4. Submit zero-PII diagnostics to real relaychatd & verify /v1/diagnostics/summary.
        final diagRes = await gw.submitDiagnostics(
          accountId: acct.accountId,
          sessionGeneration: acct.sessionGeneration,
          summary: 'flutter_error: E2E crash probe',
          entries: const ['sync_timeout'],
        );
        expect(
          diagRes['diagnostic_id'],
          isA<String>().having((s) => s.isNotEmpty, 'non-empty', isTrue),
        );

        final http = HttpClient();
        try {
          // Proxied unauthenticated summary request MUST return 403.
          final deniedReq = await http
              .getUrl(Uri.parse('${daemon.baseUrl}/v1/diagnostics/summary'));
          deniedReq.headers.set('X-Forwarded-For', '203.0.113.42');
          final deniedRes = await deniedReq.close();
          await deniedRes.drain<void>();
          expect(deniedRes.statusCode, 403);

          // Authenticated summary request returns 200 with exact Cargo.toml crate version.
          final cargoToml = File(
            '$repositoryRoot/native/relaychat_nostr/Cargo.toml',
          ).readAsStringSync();
          final expectedVersion =
              'v${RegExp(r'^version\s*=\s*"([^"]+)"', multiLine: true).firstMatch(cargoToml)!.group(1)!}';
          final okReq = await http
              .getUrl(Uri.parse('${daemon.baseUrl}/v1/diagnostics/summary'));
          okReq.headers.set('X-Forwarded-For', '203.0.113.42');
          okReq.headers.set('Authorization', 'Bearer $metricsToken');
          final okRes = await okReq.close();
          final body = await utf8.decodeStream(okRes);
          expect(okRes.statusCode, 200);
          final parsed = jsonDecode(body) as Map<String, dynamic>;
          expect(parsed['total'], 1);
          final byVersion = parsed['by_version'] as Map<String, dynamic>;
          expect(byVersion[expectedVersion], 1);
        } finally {
          http.close(force: true);
        }

        // 5. Verify raw SQLite vault on disk contains ZERO plaintext secrets or endpoints.
        final rawDb = await File('${dataDir.path}/relaychat_client.sqlite3')
            .readAsBytes();
        final latin1Db = latin1.decode(rawDb);
        expect(latin1Db.contains(secretMsgText), isFalse);
        expect(latin1Db.contains(secretPayload), isFalse);
        expect(latin1Db.contains(daemon.baseUrl), isFalse);
      } finally {
        await ctrl.dispose();
        await gw.close();
      }

      // 6. Wrong KEK must fail closed when reopening the encrypted vault.
      await expectLater(
        WorkerIsolateEngineGateway.open(
          libraryPath: nativeTestLibrary,
          dataDir: dataDir.path,
          vaultKekBase64: wrongKekB64,
        ),
        throwsA(isA<MessagingException>()),
      );

      // 7. Reopening with the correct KEK recovers full account + decrypted timeline.
      final gw2 = await WorkerIsolateEngineGateway.open(
        libraryPath: nativeTestLibrary,
        dataDir: dataDir.path,
        vaultKekBase64: kekB64,
      );
      final ctrl2 = RelayChatController(gw2);
      try {
        await ctrl2.initialize();
        expect(ctrl2.activeAccount?.displayName, 'E2E Sovereign');
        final recovered = ctrl2.allConversations
            .firstWhere((c) => c.title == 'Vault E2E Self');
        await ctrl2.selectConversation(recovered.conversationId);
        expect(
          ctrl2
              .timelineFor(recovered.conversationId)
              .any((m) => m.decryptedBody == secretMsgText),
          isTrue,
        );

        // 8. Wipe account (eraseLocalData: true) purges account & diagnostics.log.
        final diagLog = File('${dataDir.path}/diagnostics.log');
        await diagLog.writeAsString('sample diag line\n');
        await ctrl2.logoutCurrentAccount(eraseLocalData: true);
        expect(ctrl2.accounts, isEmpty);
        expect(ctrl2.activeAccount, isNull);
        expect(diagLog.existsSync(), isFalse);
      } finally {
        await ctrl2.dispose();
        await gw2.close();
      }
    },
    timeout: const Timeout(Duration(seconds: 60)),
  );
}
