import 'dart:async';
import 'dart:convert';
import 'dart:ffi' as ffi;
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/foundation.dart';

/// Official Cohere Transcribe 2.0 Nano (Q5_K GGUF) local offline ASR model
/// specification aligned with `huangyingting/voxbar` (`crispasr` runtime).
@immutable
class CohereTranscribeNanoSpec {
  const CohereTranscribeNanoSpec._();

  static const String modelId = 'cohere-transcribe-2-nano-q5_k';
  static const String displayName = 'Cohere Transcribe 2.0 Nano (Q5_K GGUF)';
  static const String fileName = 'cohere-transcribe-2-nano-q5_k.gguf';
  static const String runtimeEngine = 'crispasr';
  static const String license = 'Apache-2.0';
  static const String sizeLabel = '339 MB';
  static const int sizeBytes = 338856000;
  static const String downloadUrl =
      'https://huggingface.co/cstr/cohere-transcribe-2.0-nano-GGUF/resolve/main/cohere-transcribe-2-nano-q5_k.gguf';
  static const String sha256 =
      '3382370e11f8bc6bf69e98873af20fc8fdb04f30bdc57521640f740405f5acbe';
  static const List<String> supportedLanguages = <String>[
    'English',
    '中文 (zh)',
    '日本語',
    '한국어',
    'Deutsch',
    'Français',
    'Español',
    'Italiano',
    'Português',
    'Nederlands',
    'Polski',
    'Ελληνικά',
    'العربية',
    'Tiếng Việt',
  ];
}

/// Snapshot of local Cohere Transcribe 2.0 Nano model & CrispASR runtime readiness.
@immutable
class CohereNanoRuntimeStatus {
  const CohereNanoRuntimeStatus({
    required this.modelPath,
    required this.crispAsrFfiReady,
    required this.crispAsrCliPath,
    required this.loopbackServerUrl,
  });

  final String? modelPath;
  final bool crispAsrFfiReady;
  final String? crispAsrCliPath;
  final String? loopbackServerUrl;

  bool get hasModel => modelPath != null && modelPath!.isNotEmpty;
  bool get hasLocalRunner =>
      crispAsrFfiReady ||
      (crispAsrCliPath != null && crispAsrCliPath!.isNotEmpty) ||
      (loopbackServerUrl != null && loopbackServerUrl!.isNotEmpty);
  bool get isReady =>
      (loopbackServerUrl != null && loopbackServerUrl!.isNotEmpty) ||
      (hasModel && hasLocalRunner);
}

/// Result of an offline on-device transcription attempt.
@immutable
class OfflineTranscriptResult {
  const OfflineTranscriptResult({
    required this.ok,
    this.text,
    this.backend = 'cohere-transcribe-2.0-nano',
    this.reason,
  });

  final bool ok;
  final String? text;
  final String backend;
  final String? reason;
}

/// 100% local, zero-cloud on-device voice transcription service powered by
/// **Cohere Transcribe 2.0 Nano (Q5_K GGUF)** via the `crispasr` runtime
/// (matching `huangyingting/voxbar`).
///
/// Privacy invariant: audio bytes NEVER leave the local host. Any configured
/// HTTP endpoint is strictly restricted to loopback (`127.0.0.1`, `localhost`,
/// `::1`).
class CohereTranscribeNanoService {
  CohereTranscribeNanoService({
    this.customModelPaths = const [],
    this.customLibraryPaths = const [],
    this.loopbackServerUrl,
  });

  final List<String> customModelPaths;
  final List<String> customLibraryPaths;
  final String? loopbackServerUrl;

  /// Normalizes BCP-47 locales (`zh-CN`, `en-US`, `system`) to Cohere's
  /// short language code (`zh`, `en`, `auto`).
  static String normalizeLanguageCode(String? locale) {
    final raw = (locale ?? '').trim().toLowerCase();
    if (raw.isEmpty || raw == 'system' || raw == 'auto') return 'auto';
    if (raw.startsWith('zh')) return 'zh';
    if (raw.startsWith('en')) return 'en';
    if (raw.startsWith('ja')) return 'ja';
    if (raw.startsWith('ko')) return 'ko';
    if (raw.startsWith('de')) return 'de';
    if (raw.startsWith('fr')) return 'fr';
    if (raw.startsWith('es')) return 'es';
    if (raw.startsWith('it')) return 'it';
    if (raw.startsWith('pt')) return 'pt';
    if (raw.startsWith('nl')) return 'nl';
    if (raw.startsWith('pl')) return 'pl';
    if (raw.startsWith('el')) return 'el';
    if (raw.startsWith('ar')) return 'ar';
    if (raw.startsWith('vi')) return 'vi';
    return 'auto';
  }

  /// Validates that [rawUrl] is strictly a local loopback HTTP endpoint so
  /// offline transcription can never exfiltrate audio to a remote server.
  static Uri? parseStrictLoopbackUrl(String? rawUrl) {
    final trimmed = (rawUrl ?? '').trim();
    if (trimmed.isEmpty) return null;
    final uri = Uri.tryParse(trimmed);
    if (uri == null || uri.scheme != 'http' || uri.userInfo.isNotEmpty) {
      return null;
    }
    final host = uri.host.toLowerCase();
    if (host != '127.0.0.1' && host != 'localhost' && host != '::1') {
      return null;
    }
    return uri;
  }

  /// Returns candidate local paths where `cohere-transcribe-2-nano-q5_k.gguf`
  /// may already exist (including shared VoxBar local model storage so users
  /// with both apps avoid downloading 339 MB twice).
  List<String> candidateModelPaths() {
    final out = <String>[];
    final envPath = Platform.environment['RELAYCHAT_COHERE_NANO_MODEL']?.trim();
    if (envPath != null && envPath.isNotEmpty) out.add(envPath);
    out.addAll(customModelPaths);
    final home =
        Platform.environment['HOME']?.trim() ??
        Platform.environment['USERPROFILE']?.trim() ??
        '';
    if (home.isNotEmpty) {
      final sep = Platform.pathSeparator;
      const fn = CohereTranscribeNanoSpec.fileName;
      out.addAll([
        '$home$sep.local${sep}share${sep}relaychat${sep}models$sep$fn',
        '$home$sep.local${sep}share${sep}voxbar${sep}models$sep$fn',
        '$home${sep}Library${sep}Application Support${sep}RelayChat${sep}models$sep$fn',
        '$home${sep}Library${sep}Application Support${sep}VoxBar${sep}models$sep$fn',
      ]);
    }
    return out;
  }

  /// Resolves the first existing local GGUF model path on disk.
  Future<String?> resolveInstalledModelPath() async {
    for (final p in candidateModelPaths()) {
      try {
        if (await FileSystemEntity.type(p, followLinks: false) ==
            FileSystemEntityType.file) {
          return p;
        }
      } catch (_) {}
    }
    return null;
  }

  /// Probes whether an in-process `libcrispasr` / `libvoxbar_crispasr` native
  /// library is loadable with CrispASR session symbols.
  bool probeCrispAsrFfiAvailable() {
    if (kIsWeb) return false;
    final libNames = Platform.isLinux
        ? const ['libvoxbar_crispasr.so', 'libcrispasr.so']
        : Platform.isMacOS
        ? const ['libvoxbar_crispasr.dylib', 'libcrispasr.dylib']
        : Platform.isWindows
        ? const ['voxbar_crispasr.dll', 'crispasr.dll']
        : const <String>[];
    final candidates = <String>[
      ...customLibraryPaths,
      if (Platform.environment['RELAYCHAT_CRISPASR_LIB']?.trim().isNotEmpty ==
          true)
        Platform.environment['RELAYCHAT_CRISPASR_LIB']!.trim(),
      ...libNames,
    ];
    for (final candidate in candidates) {
      try {
        final lib = ffi.DynamicLibrary.open(candidate);
        final hasShim = lib.providesSymbol('voxbar_crispasr_transcribe_pcm16');
        final hasDirect =
            lib.providesSymbol('crispasr_session_open') &&
            lib.providesSymbol('crispasr_session_transcribe') &&
            lib.providesSymbol('crispasr_session_close');
        if (hasShim || hasDirect) return true;
      } catch (_) {}
    }
    return false;
  }

  Future<String?> resolveCrispAsrCliPath() async {
    final envBin = Platform.environment['RELAYCHAT_CRISPASR_BIN']?.trim();
    if (envBin != null && envBin.isNotEmpty) {
      if (await File(envBin).exists()) return envBin;
    }
    if (!Platform.isLinux && !Platform.isMacOS && !Platform.isWindows) {
      return null;
    }
    final cmd = Platform.isWindows ? 'where' : 'which';
    for (final bin in const ['crispasr', 'crispasr-cli']) {
      try {
        final res = await Process.run(cmd, [bin]);
        if (res.exitCode == 0) {
          final found = res.stdout.toString().trim().split('\n').first.trim();
          if (found.isNotEmpty) return found;
        }
      } catch (_) {}
    }
    return null;
  }

  Future<CohereNanoRuntimeStatus> probeStatus() async {
    final modelPath = await resolveInstalledModelPath();
    final cliPath = await resolveCrispAsrCliPath();
    final loopback = parseStrictLoopbackUrl(
      loopbackServerUrl ?? Platform.environment['RELAYCHAT_CRISPASR_URL'],
    );
    return CohereNanoRuntimeStatus(
      modelPath: modelPath,
      crispAsrFfiReady: probeCrispAsrFfiAvailable(),
      crispAsrCliPath: cliPath,
      loopbackServerUrl: loopback?.toString(),
    );
  }

  /// Transcribes a local 16 kHz WAV file strictly offline using Cohere
  /// Transcribe 2.0 Nano (`crispasr` loopback HTTP server or `crispasr` CLI).
  Future<OfflineTranscriptResult> transcribeWavFile(
    String wavPath, {
    String? locale,
  }) async {
    final trimmed = wavPath.trim();
    if (trimmed.isEmpty ||
        await FileSystemEntity.type(trimmed, followLinks: false) !=
            FileSystemEntityType.file) {
      return const OfflineTranscriptResult(
        ok: false,
        reason: 'audio_file_missing',
      );
    }
    final lang = normalizeLanguageCode(locale);

    // 1. Localhost-only CrispASR HTTP server (strictly loopback-verified).
    final rawServerUrl =
        loopbackServerUrl ?? Platform.environment['RELAYCHAT_CRISPASR_URL'];
    final loopback = parseStrictLoopbackUrl(rawServerUrl);
    if (rawServerUrl != null &&
        rawServerUrl.trim().isNotEmpty &&
        loopback == null) {
      return const OfflineTranscriptResult(
        ok: false,
        reason: 'non_loopback_server_rejected',
      );
    }
    if (loopback != null) {
      final httpRes = await _transcribeViaLoopbackServer(
        loopback,
        trimmed,
        lang,
      );
      if (httpRes != null) return httpRes;
    }

    // 2. Local CrispASR CLI with Cohere Transcribe 2.0 Nano Q5_K GGUF.
    final modelPath = await resolveInstalledModelPath();
    final cliPath = await resolveCrispAsrCliPath();
    if (modelPath != null && cliPath != null) {
      try {
        final args = <String>[
          '--model',
          modelPath,
          if (lang != 'auto') ...['--language', lang],
          trimmed,
        ];
        final proc = await Process.run(
          cliPath,
          args,
        ).timeout(const Duration(seconds: 60));
        if (proc.exitCode == 0) {
          final out = _extractTranscriptText(proc.stdout.toString());
          if (out.isNotEmpty) {
            return OfflineTranscriptResult(
              ok: true,
              text: out,
              backend: 'crispasr-cli:cohere-transcribe-2-nano',
            );
          }
        }
      } catch (_) {}
    }

    if (modelPath == null) {
      return const OfflineTranscriptResult(
        ok: false,
        reason: 'cohere_nano_model_missing',
      );
    }
    return const OfflineTranscriptResult(
      ok: false,
      reason: 'crispasr_runtime_unavailable',
    );
  }

  static String _extractTranscriptText(String raw) {
    final trimmed = raw.trim();
    if (trimmed.isEmpty) return '';
    if (trimmed.startsWith('{')) {
      try {
        final decoded = jsonDecode(trimmed);
        if (decoded is Map<String, dynamic>) {
          final text = (decoded['text'] ?? '').toString().trim();
          if (text.isNotEmpty) return text;
        }
      } catch (_) {}
    }
    return trimmed;
  }

  Future<OfflineTranscriptResult?> _transcribeViaLoopbackServer(
    Uri baseUri,
    String wavPath,
    String language,
  ) async {
    final client = HttpClient()..connectionTimeout = const Duration(seconds: 5);
    try {
      final endpoint = baseUri.path.contains('/audio/transcriptions')
          ? baseUri
          : baseUri.replace(path: '/v1/audio/transcriptions');
      final boundary =
          '----RelayChatCohereNano${DateTime.now().microsecondsSinceEpoch}';
      final wavBytes = await File(wavPath).readAsBytes();
      final body = BytesBuilder(copy: false)
        ..add(utf8.encode('--$boundary\r\n'))
        ..add(
          utf8.encode(
            'Content-Disposition: form-data; name="model"\r\n\r\n'
            'cohere-transcribe-2.0-nano\r\n',
          ),
        )
        ..add(utf8.encode('--$boundary\r\n'))
        ..add(
          utf8.encode(
            'Content-Disposition: form-data; name="language"\r\n\r\n'
            '$language\r\n',
          ),
        )
        ..add(utf8.encode('--$boundary\r\n'))
        ..add(
          utf8.encode(
            'Content-Disposition: form-data; name="file"; filename="voice.wav"\r\n'
            'Content-Type: audio/wav\r\n\r\n',
          ),
        )
        ..add(wavBytes)
        ..add(utf8.encode('\r\n--$boundary--\r\n'));

      final req = await client.postUrl(endpoint);
      req.headers.set(
        HttpHeaders.contentTypeHeader,
        'multipart/form-data; boundary=$boundary',
      );
      req.add(body.takeBytes());
      final resp = await req.close().timeout(const Duration(seconds: 45));
      final respText = await resp.transform(utf8.decoder).join();
      if (resp.statusCode >= 200 && resp.statusCode < 300) {
        final text = _extractTranscriptText(respText);
        if (text.isNotEmpty) {
          return OfflineTranscriptResult(
            ok: true,
            text: text,
            backend: 'crispasr-loopback:cohere-transcribe-2-nano',
          );
        }
      }
      return null;
    } catch (_) {
      return null;
    } finally {
      client.close(force: true);
    }
  }
}
