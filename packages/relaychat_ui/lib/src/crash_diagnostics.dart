import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';

/// Zero-tracking, strictly sanitized local ring-buffer diagnostics and crash
/// capture manager (`#42`).
///
/// Privacy invariants:
/// - Never auto-uploads telemetry or crash dumps without explicit user action.
/// - Scrubs Nostr keys (`nsec1*`, `npub1*`, `ncryptsec1*`), 64-char hex keys,
///   Bearer tokens, emails, and user home paths before retaining any entry.
class RelayChatDiagnosticsLog {
  RelayChatDiagnosticsLog({this.maxEntries = 512, this.maxFileBytes = 262144});

  static final RelayChatDiagnosticsLog shared = RelayChatDiagnosticsLog();

  final int maxEntries;
  final int maxFileBytes;
  final List<String> _entries = <String>[];
  String? _storageDir;

  static final RegExp _nostrBech32Re = RegExp(
    r'\b(?:nsec|npub|ncryptsec|nprofile|nevent|naddr)1[02-9ac-hj-np-z]{16,}\b',
    caseSensitive: false,
  );
  static final RegExp _bearerRe = RegExp(
    r'\bBearer\s+[A-Za-z0-9._\-+/=]{8,}\b',
    caseSensitive: false,
  );
  static final RegExp _hex64Re = RegExp(r'\b[0-9a-fA-F]{64}\b');
  static final RegExp _emailRe = RegExp(
    r'\b[A-Za-z0-9._%+\-]+@[A-Za-z0-9.\-]+\.[A-Za-z]{2,}\b',
  );
  static final RegExp _unixHomeRe = RegExp(r'/(?:home|Users)/[^/\s:]+');
  static final RegExp _winHomeRe = RegExp(r'[A-Za-z]:\\Users\\[^\\\s:]+');

  /// Scrubs potentially sensitive identifiers and caps entry length.
  static String sanitize(String raw) {
    var s = raw.replaceAll('\r', ' ').replaceAll('\n', ' | ').trim();
    s = s.replaceAll(_nostrBech32Re, '[REDACTED_NOSTR_KEY]');
    s = s.replaceAll(_bearerRe, 'Bearer [REDACTED]');
    s = s.replaceAll(_hex64Re, '[REDACTED_HEX64]');
    s = s.replaceAll(_emailRe, '[REDACTED_EMAIL]');
    s = s.replaceAll(_unixHomeRe, '/[REDACTED_HOME]');
    s = s.replaceAll(_winHomeRe, r'[REDACTED_HOME]');
    if (s.length > 400) {
      s = '${s.substring(0, 397)}...';
    }
    return s;
  }

  /// Attaches the private vault directory for rotating log & crash marker files.
  void attachStorageDir(String? dirPath) {
    final trimmed = dirPath?.trim();
    _storageDir = (trimmed == null || trimmed.isEmpty) ? null : trimmed;
  }

  List<String> get entries => List.unmodifiable(_entries);

  void record(String level, String category, String message) {
    final ts = DateTime.now().toUtc().toIso8601String();
    final line = '[$ts][$level][$category] ${sanitize(message)}';
    _entries.add(line);
    if (_entries.length > maxEntries) {
      _entries.removeRange(0, _entries.length - maxEntries);
    }
    _appendRotatingFile(line);
  }

  /// Records an uncaught exception and writes a sanitized `last_crash.json`
  /// marker so the next launch can offer an opt-in submission prompt.
  void recordCrash(String source, Object error, [StackTrace? stack]) {
    final errStr = sanitize(error.toString());
    final stackLines = (stack?.toString() ?? '')
        .split('\n')
        .where((l) => l.trim().isNotEmpty)
        .take(8)
        .map(sanitize)
        .toList(growable: false);
    record('CRASH', source, errStr);
    final dir = _storageDir;
    if (dir == null) return;
    try {
      final crashFile = File('$dir${Platform.pathSeparator}last_crash.json');
      crashFile.writeAsStringSync(
        jsonEncode({
          'ts': DateTime.now().toUtc().toIso8601String(),
          'source': source,
          'error': errStr,
          'stack': stackLines,
          'platform': Platform.operatingSystem,
        }),
        flush: true,
      );
    } catch (_) {}
  }

  /// Reads and clears any pending crash report written by the previous session.
  Future<Map<String, dynamic>?> takePendingCrashReport() async {
    final dir = _storageDir;
    if (dir == null) return null;
    try {
      final crashFile = File('$dir${Platform.pathSeparator}last_crash.json');
      if (await FileSystemEntity.type(crashFile.path, followLinks: false) !=
          FileSystemEntityType.file) {
        return null;
      }
      final raw = await crashFile.readAsString();
      await crashFile.delete();
      final decoded = jsonDecode(raw);
      if (decoded is Map<String, dynamic>) return decoded;
    } catch (_) {}
    return null;
  }

  /// Formats a sanitized diagnostics snippet suitable for clipboard or
  /// opt-in submission to `relaychatd /v1/diagnostics`.
  List<String> recentEntries({int limit = 40}) {
    if (_entries.isEmpty) return const [];
    final start = _entries.length > limit ? _entries.length - limit : 0;
    return List.unmodifiable(_entries.sublist(start));
  }

  void _appendRotatingFile(String line) {
    final dir = _storageDir;
    if (dir == null) return;
    try {
      final f = File('$dir${Platform.pathSeparator}diagnostics.log');
      if (f.existsSync() && f.lengthSync() > maxFileBytes) {
        final prev = File('$dir${Platform.pathSeparator}diagnostics.log.1');
        if (prev.existsSync()) prev.deleteSync();
        f.renameSync(prev.path);
      }
      f.writeAsStringSync('$line\n', mode: FileMode.append);
    } catch (_) {}
  }

  /// Installs global Flutter + platform uncaught error handlers feeding the
  /// local sanitized ring buffer without blocking or exfiltrating data.
  static void installGlobalHandlers() {
    final prevFlutter = FlutterError.onError;
    FlutterError.onError = (FlutterErrorDetails details) {
      shared.recordCrash('flutter_error', details.exception, details.stack);
      prevFlutter?.call(details);
    };
    PlatformDispatcher.instance.onError = (Object error, StackTrace stack) {
      shared.recordCrash('platform_dispatcher', error, stack);
      return true;
    };
  }

  /// Parses a self-hosted GlitchTip / Sentry DSN (`https://<key>@<host>/<id>`)
  /// into `(storeEndpoint, sentryAuthHeader)`. Rejects non-HTTPS endpoints
  /// unless strictly loopback (`127.0.0.1` / `localhost` for testing).
  static ({Uri endpoint, String authHeader})? parseSelfHostedDsn(String raw) {
    final trimmed = raw.trim();
    if (trimmed.isEmpty || trimmed.length > 512) return null;
    final uri = Uri.tryParse(trimmed);
    if (uri == null || uri.host.isEmpty) return null;
    final host = uri.host.toLowerCase();
    final isLoopback = host == '127.0.0.1' || host == 'localhost';
    if (uri.scheme != 'https' && !(uri.scheme == 'http' && isLoopback)) {
      return null;
    }
    final publicKey = uri.userInfo.split(':').first.trim();
    if (publicKey.isEmpty || publicKey.contains(' ')) return null;
    final segs = uri.pathSegments.where((s) => s.isNotEmpty).toList();
    if (segs.isEmpty) return null;
    final projectId = segs.last;
    if (!RegExp(r'^[0-9]+$').hasMatch(projectId)) return null;
    final prefix = segs.length > 1
        ? '/${segs.sublist(0, segs.length - 1).join('/')}'
        : '';
    final endpoint = uri.replace(
      userInfo: '',
      path: '$prefix/api/$projectId/store/',
      query: null,
      fragment: null,
    );
    return (
      endpoint: endpoint,
      authHeader: 'Sentry sentry_version=7, sentry_key=$publicKey',
    );
  }

  /// Sends a strictly PII-free diagnostic/crash event to a user-configured
  /// self-hosted GlitchTip or Sentry instance ONLY when explicitly triggered.
  static Future<bool> sendSentryEvent({
    required String dsn,
    required String summary,
    required List<String> entries,
  }) async {
    final parsed = parseSelfHostedDsn(dsn);
    if (parsed == null) return false;
    final client = HttpClient()..connectionTimeout = const Duration(seconds: 8);
    try {
      final req = await client.postUrl(parsed.endpoint);
      req.followRedirects = false;
      req.headers.set(HttpHeaders.contentTypeHeader, 'application/json');
      req.headers.set('X-Sentry-Auth', parsed.authHeader);
      final payload = jsonEncode({
        'platform': 'other',
        'level': 'error',
        'message': sanitize(summary),
        'tags': {'os': Platform.operatingSystem, 'app': 'relaychat'},
        'extra': {'sanitized_entries': entries.take(30).map(sanitize).toList()},
      });
      req.add(utf8.encode(payload));
      final resp = await req.close().timeout(const Duration(seconds: 10));
      await resp.drain<void>();
      return resp.statusCode >= 200 && resp.statusCode < 300;
    } catch (_) {
      return false;
    } finally {
      client.close(force: true);
    }
  }
}
