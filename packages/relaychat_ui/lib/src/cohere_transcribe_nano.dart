import 'dart:async';
import 'dart:convert';
import 'dart:ffi' as ffi;
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' as crypto;
import 'package:ffi/ffi.dart' as pkg_ffi;
import 'package:flutter/foundation.dart';

// huangyingting/voxbar ba370e97 app/native/voxbar_ffi_shim.c:628.
// Despite the symbol name the input is normalized float32, not int16.
typedef _VoxbarTranscribeNative = ffi.Pointer<pkg_ffi.Utf8> Function(
  ffi.Pointer<pkg_ffi.Utf8> modelPath,
  ffi.Pointer<ffi.Float> samples,
  ffi.Int32 sampleCount,
  ffi.Int32 sampleRate,
  ffi.Pointer<pkg_ffi.Utf8> language,
  ffi.Int32 threads,
);
typedef _VoxbarTranscribeDart = ffi.Pointer<pkg_ffi.Utf8> Function(
  ffi.Pointer<pkg_ffi.Utf8> modelPath,
  ffi.Pointer<ffi.Float> samples,
  int sampleCount,
  int sampleRate,
  ffi.Pointer<pkg_ffi.Utf8> language,
  int threads,
);
typedef _VoxbarFreeNative = ffi.Void Function(ffi.Pointer<pkg_ffi.Utf8>);
typedef _VoxbarFreeDart = void Function(ffi.Pointer<pkg_ffi.Utf8>);

typedef _CrispOpenNative = ffi.Pointer<ffi.Void> Function(
  ffi.Pointer<pkg_ffi.Utf8> modelPath,
  ffi.Int32 threads,
);
typedef _CrispOpenDart = ffi.Pointer<ffi.Void> Function(
  ffi.Pointer<pkg_ffi.Utf8> modelPath,
  int threads,
);
typedef _CrispTranscribeNative = ffi.Pointer<ffi.Void> Function(
  ffi.Pointer<ffi.Void> session,
  ffi.Pointer<ffi.Float> samples,
  ffi.Int32 sampleCount,
  ffi.Pointer<pkg_ffi.Utf8> language,
);
typedef _CrispTranscribeDart = ffi.Pointer<ffi.Void> Function(
  ffi.Pointer<ffi.Void> session,
  ffi.Pointer<ffi.Float> samples,
  int sampleCount,
  ffi.Pointer<pkg_ffi.Utf8> language,
);
typedef _CrispAutoNative = ffi.Pointer<ffi.Void> Function(
  ffi.Pointer<ffi.Void>,
  ffi.Pointer<ffi.Float>,
  ffi.Int32,
);
typedef _CrispAutoDart = ffi.Pointer<ffi.Void> Function(
  ffi.Pointer<ffi.Void>,
  ffi.Pointer<ffi.Float>,
  int,
);
typedef _CrispCloseNative = ffi.Void Function(ffi.Pointer<ffi.Void>);
typedef _CrispCloseDart = void Function(ffi.Pointer<ffi.Void>);
typedef _CountNative = ffi.Int32 Function(ffi.Pointer<ffi.Void>);
typedef _CountDart = int Function(ffi.Pointer<ffi.Void>);
typedef _SegmentNative = ffi.Pointer<pkg_ffi.Utf8> Function(
  ffi.Pointer<ffi.Void>,
  ffi.Int32,
);
typedef _SegmentDart = ffi.Pointer<pkg_ffi.Utf8> Function(
  ffi.Pointer<ffi.Void>,
  int,
);

/// Result of downloading or removing the local Cohere Transcribe 2.0 Nano model.
@immutable
class CohereModelDownloadResult {
  const CohereModelDownloadResult({
    required this.ok,
    this.path,
    this.sha256,
    this.bytesDownloaded = 0,
    this.reason,
  });

  final bool ok;
  final String? path;
  final String? sha256;
  final int bytesDownloaded;
  final String? reason;
}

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
    this.idleTimeout = const Duration(minutes: 2),
    this.inferenceTimeout = const Duration(minutes: 2),
  });

  final List<String> customModelPaths;
  final List<String> customLibraryPaths;
  final String? loopbackServerUrl;
  final Duration idleTimeout;
  final Duration inferenceTimeout;
  String? _downloadedPath;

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
    return host == 'localhost' ? uri.replace(host: '127.0.0.1') : uri;
  }

  /// Returns candidate local paths where `cohere-transcribe-2-nano-q5_k.gguf`
  /// may already exist (including shared VoxBar local model storage so users
  /// with both apps avoid downloading 339 MB twice).
  List<String> candidateModelPaths() {
    final out = <String>[];
    final envPath = Platform.environment['RELAYCHAT_COHERE_NANO_MODEL']?.trim();
    if (envPath != null && envPath.isNotEmpty) out.add(envPath);
    out.addAll(customModelPaths);
    out.addAll([?_downloadedPath, defaultInstallPath()]);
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
    return out.toSet().toList();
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

  /// Default local installation path for `cohere-transcribe-2-nano-q5_k.gguf`.
  String defaultInstallPath() {
    final home =
        Platform.environment['HOME']?.trim() ??
        Platform.environment['USERPROFILE']?.trim() ??
        Directory.systemTemp.path;
    final sep = Platform.pathSeparator;
    const fn = CohereTranscribeNanoSpec.fileName;
    if (Platform.isMacOS) {
      return '$home${sep}Library${sep}Application Support${sep}RelayChat${sep}models$sep$fn';
    }
    if (Platform.isWindows) {
      final localApp =
          Platform.environment['LOCALAPPDATA']?.trim() ??
          '$home${sep}AppData${sep}Local';
      return '$localApp${sep}RelayChat${sep}models$sep$fn';
    }
    return '$home$sep.local${sep}share${sep}relaychat${sep}models$sep$fn';
  }

  /// Downloads `cohere-transcribe-2-nano-q5_k.gguf` with streaming progress
  /// and strict SHA-256 verification before atomically moving into place.
  Future<CohereModelDownloadResult> downloadModel({
    void Function(double progress)? onProgress,
    Uri? downloadUriOverride,
    String? expectedSha256Override,
    String? destinationPathOverride,
  }) async {
    final uri =
        downloadUriOverride ?? Uri.parse(CohereTranscribeNanoSpec.downloadUrl);
    final isLoopback = parseStrictLoopbackUrl(uri.toString()) != null;
    if (uri.scheme != 'https' && !isLoopback) {
      return const CohereModelDownloadResult(
        ok: false,
        reason: 'insecure_download_url',
      );
    }
    final expectedHash =
        (expectedSha256Override ?? CohereTranscribeNanoSpec.sha256)
            .trim()
            .toLowerCase();
    final destPath = destinationPathOverride ?? defaultInstallPath();
    final destFile = File(destPath);
    Directory? staging;

    final client = HttpClient()
      ..connectionTimeout = const Duration(seconds: 20);
    IOSink? sink;
    try {
      await destFile.parent.create(recursive: true);
      if (await destFile.parent.resolveSymbolicLinks() !=
              destFile.parent.absolute.path ||
          await FileSystemEntity.isLink(destPath)) {
        return const CohereModelDownloadResult(
          ok: false,
          reason: 'shared_model_path',
        );
      }
      final req = await client.getUrl(uri);
      final resp = await req.close().timeout(const Duration(minutes: 15));
      if (resp.statusCode < 200 || resp.statusCode >= 300) {
        return CohereModelDownloadResult(
          ok: false,
          reason: 'http_${resp.statusCode}',
        );
      }
      final totalBytes = resp.contentLength > 0
          ? resp.contentLength
          : CohereTranscribeNanoSpec.sizeBytes;
      staging = await destFile.parent.createTemp('.nano-');
      final partFile = File(
        '${staging.path}${Platform.pathSeparator}model.part',
      );
      sink = partFile.openWrite();
      final digestSink = _SingleDigestSink();
      final hasher = crypto.sha256.startChunkedConversion(digestSink);
      var received = 0;
      await for (final chunk in resp) {
        sink.add(chunk);
        hasher.add(chunk);
        received += chunk.length;
        if (onProgress != null && totalBytes > 0) {
          onProgress((received / totalBytes).clamp(0.0, 0.99));
        }
      }
      await sink.flush();
      await sink.close();
      sink = null;
      hasher.close();

      final actualHash = digestSink.digest.toString().toLowerCase();
      if (actualHash != expectedHash) {
        return CohereModelDownloadResult(
          ok: false,
          sha256: actualHash,
          bytesDownloaded: received,
          reason: 'sha256_mismatch',
        );
      }
      await partFile.rename(destFile.path);
      cancelPending();
      _downloadedPath = destFile.path;
      onProgress?.call(1.0);
      return CohereModelDownloadResult(
        ok: true,
        path: destFile.path,
        sha256: actualHash,
        bytesDownloaded: received,
      );
    } catch (e) {
      if (sink != null) {
        try {
          await sink.close();
        } catch (_) {}
      }
      return CohereModelDownloadResult(ok: false, reason: 'download_failed:$e');
    } finally {
      client.close(force: true);
      try {
        await staging?.delete(recursive: true);
      } on FileSystemException {
        // A cleanup error must not turn a verified install into a failure.
      }
    }
  }

  /// Discovery paths (e.g. VoxBar, environment overrides) are read-only.
  Future<bool> deleteInstalledModel() async {
    final p = _downloadedPath ?? defaultInstallPath();
    try {
      final f = File(p);
      if (await FileSystemEntity.type(p, followLinks: false) ==
              FileSystemEntityType.file &&
          await f.resolveSymbolicLinks() == f.absolute.path) {
        cancelPending();
        await f.delete();
        _downloadedPath = null;
        return true;
      }
    } catch (_) {}
    return false;
  }

  /// Extracts signed 16-bit little-endian PCM samples from a standard RIFF/WAVE
  /// file (skipping non-`data` metadata chunks such as `LIST` or `JUNK`).
  static Int16List? extractPcm16Samples(Uint8List wavBytes) {
    if (wavBytes.length < 44) return null;
    final bd = ByteData.sublistView(wavBytes);
    // "RIFF" + "WAVE"
    if (wavBytes[0] != 0x52 ||
        wavBytes[1] != 0x49 ||
        wavBytes[2] != 0x46 ||
        wavBytes[3] != 0x46 ||
        wavBytes[8] != 0x57 ||
        wavBytes[9] != 0x41 ||
        wavBytes[10] != 0x56 ||
        wavBytes[11] != 0x45) {
      return null;
    }
    final end = bd.getUint32(4, Endian.little) + 8;
    if (end > wavBytes.length) return null;
    var offset = 12;
    var hasFormat = false;
    while (offset + 8 <= end) {
      final isData =
          wavBytes[offset] == 0x64 &&
          wavBytes[offset + 1] == 0x61 &&
          wavBytes[offset + 2] == 0x74 &&
          wavBytes[offset + 3] == 0x61;
      final chunkSize = bd.getUint32(offset + 4, Endian.little);
      final dataStart = offset + 8;
      if (dataStart + chunkSize > end) return null;
      if (bd.getUint32(offset) == 0x666d7420) {
        // "fmt "
        if (chunkSize < 16 ||
            bd.getUint16(dataStart, Endian.little) != 1 ||
            bd.getUint16(dataStart + 2, Endian.little) != 1 ||
            bd.getUint32(dataStart + 4, Endian.little) != 16000 ||
            bd.getUint16(dataStart + 12, Endian.little) != 2 ||
            bd.getUint16(dataStart + 14, Endian.little) != 16) {
          return null;
        }
        hasFormat = true;
      }
      if (isData) {
        if (!hasFormat || chunkSize.isOdd) return null;
        final sampleCount = chunkSize ~/ 2;
        if (sampleCount <= 0) return null;
        final out = Int16List(sampleCount);
        for (var i = 0; i < sampleCount; i++) {
          out[i] = bd.getInt16(dataStart + i * 2, Endian.little);
        }
        return out;
      }
      final step = 8 + chunkSize + (chunkSize.isOdd ? 1 : 0);
      if (step <= 0) break;
      offset += step;
    }
    return null;
  }

  /// Human-friendly failure explanation for UI feedback (`#18`).
  static String describeFailureReason(
    String? reason, {
    required bool isEnglish,
  }) => switch (reason) {
    'cohere_nano_model_missing' =>
      isEnglish
          ? 'Cohere Transcribe 2.0 Nano model not downloaded yet. Open Me → Network & Relays to download (339 MB).'
          : '尚未下载 Cohere Transcribe 2.0 Nano 离线模型，请前往「我 → 网络与服务器」一键下载（339 MB）。',
    'crispasr_runtime_unavailable' =>
      isEnglish
          ? 'Model found, but local crispasr runtime (libcrispasr / crispasr CLI / loopback server) is not installed.'
          : '已检测到模型文件，但本机未安装 crispasr 推理引擎（libcrispasr / crispasr CLI / 本地回环服务）。',
    'non_loopback_server_rejected' =>
      isEnglish
          ? 'Blocked non-loopback ASR URL to preserve zero-cloud privacy.'
          : '已拦截非本机回环转写地址，语音仅允许在端侧离线转写。',
    'audio_file_missing' =>
      isEnglish
          ? 'Audio file is not downloaded locally yet.'
          : '语音文件尚未缓存到本地，请先点击下载。',
    _ =>
      isEnglish
          ? 'Offline transcription unavailable on this device.'
          : '当前设备暂无法完成离线语音转写。',
  };

  static ffi.DynamicLibrary? _openCrispAsrLibrary(
    List<String> customLibraryPaths,
  ) {
    if (kIsWeb) return null;
    final libNames = Platform.isLinux || Platform.isAndroid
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
      if (Platform.isLinux)
        for (final name in libNames)
          '${File(Platform.resolvedExecutable).parent.path}/lib/$name',
      ...libNames,
    ];
    for (final candidate in candidates) {
      try {
        final lib = ffi.DynamicLibrary.open(candidate);
        if (lib.providesSymbol('voxbar_crispasr_transcribe_pcm16')) {
          if (lib.providesSymbol('voxbar_free_string') &&
              lib.providesSymbol('voxbar_release_cached_models') &&
              lib.providesSymbol('voxbar_shim_capabilities')) {
            final capabilities = lib
                .lookupFunction<ffi.Int32 Function(), int Function()>(
                  'voxbar_shim_capabilities',
                );
            const crispAsrCapability = 1 << 3;
            if (capabilities() & crispAsrCapability != 0) return lib;
          }
        } else if (const [
          'crispasr_session_open',
          'crispasr_session_transcribe',
          'crispasr_session_result_n_segments',
          'crispasr_session_result_segment_text',
          'crispasr_session_result_free',
          'crispasr_session_close',
        ].every(lib.providesSymbol)) {
          return lib;
        }
        lib.close();
      } catch (_) {}
    }
    return null;
  }

  /// Probes whether an in-process `libcrispasr` / `libvoxbar_crispasr` native
  /// library is loadable with CrispASR session symbols.
  bool probeCrispAsrFfiAvailable() => _probe(customLibraryPaths);

  static bool _probe(List<String> paths) {
    final lib = _openCrispAsrLibrary(paths);
    lib?.close();
    return lib != null;
  }

  // These handles never cross the worker isolate boundary.
  ffi.DynamicLibrary? _library;
  ffi.Pointer<ffi.Void> _session = ffi.nullptr;
  String? _sessionModel;

  void _releaseModel() {
    final lib = _library;
    if (lib == null) return;
    if (lib.providesSymbol('voxbar_release_cached_models')) {
      lib.lookupFunction<ffi.Void Function(), void Function()>(
        'voxbar_release_cached_models',
      )();
    } else if (_session != ffi.nullptr) {
      lib.lookupFunction<_CrispCloseNative, _CrispCloseDart>(
        'crispasr_session_close',
      )(_session);
      _session = ffi.nullptr;
    }
    lib.close();
    _library = null;
  }

  Future<OfflineTranscriptResult?> _transcribeViaCrispAsrFfi(
    String modelPath,
    String wavPath,
    String language,
  ) async {
    final lib = _library ??= _openCrispAsrLibrary(customLibraryPaths);
    if (lib == null) return null;
    final wavBytes = await File(wavPath).readAsBytes();
    if (_stopping) return null;
    final pcm16 = extractPcm16Samples(wavBytes);
    if (pcm16 == null || pcm16.isEmpty) {
      return const OfflineTranscriptResult(ok: false, reason: 'invalid_wav');
    }

    return pkg_ffi.using((arena) {
      final modelPtr = modelPath.toNativeUtf8(allocator: arena);
      final langPtr = language.toNativeUtf8(allocator: arena);
      final pcmPtr = arena<ffi.Float>(pcm16.length);
      final floats = pcmPtr.asTypedList(pcm16.length);
      for (var i = 0; i < pcm16.length; i++) {
        floats[i] = pcm16[i] / 32768.0;
      }
      const threads = 4;
      String text;
      if (lib.providesSymbol('voxbar_crispasr_transcribe_pcm16')) {
        final transcribe = lib
            .lookupFunction<_VoxbarTranscribeNative, _VoxbarTranscribeDart>(
              'voxbar_crispasr_transcribe_pcm16',
            );
        final freeStr = lib.lookupFunction<_VoxbarFreeNative, _VoxbarFreeDart>(
          'voxbar_free_string',
        );
        final ptr = transcribe(
          modelPtr,
          pcmPtr,
          pcm16.length,
          16000,
          langPtr,
          threads,
        );
        if (ptr == ffi.nullptr) return null;
        try {
          text = ptr.toDartString().trim();
        } finally {
          freeStr(ptr);
        }
      } else {
        final openFn = lib.lookupFunction<_CrispOpenNative, _CrispOpenDart>(
          'crispasr_session_open',
        );
        final closeFn = lib.lookupFunction<_CrispCloseNative, _CrispCloseDart>(
          'crispasr_session_close',
        );
        final count = lib.lookupFunction<_CountNative, _CountDart>(
          'crispasr_session_result_n_segments',
        );
        final segment = lib.lookupFunction<_SegmentNative, _SegmentDart>(
          'crispasr_session_result_segment_text',
        );
        final freeResult = lib
            .lookupFunction<_CrispCloseNative, _CrispCloseDart>(
              'crispasr_session_result_free',
            );
        if (_session == ffi.nullptr || _sessionModel != modelPath) {
          if (_session != ffi.nullptr) closeFn(_session);
          _session = openFn(modelPtr, threads);
          _sessionModel = modelPath;
          if (_session == ffi.nullptr) return null;
        }
        final result =
            language != 'auto' &&
                lib.providesSymbol('crispasr_session_transcribe_lang')
            ? lib.lookupFunction<_CrispTranscribeNative, _CrispTranscribeDart>(
                'crispasr_session_transcribe_lang',
              )(_session, pcmPtr, pcm16.length, langPtr)
            : lib.lookupFunction<_CrispAutoNative, _CrispAutoDart>(
                'crispasr_session_transcribe',
              )(_session, pcmPtr, pcm16.length);
        if (result == ffi.nullptr) return null;
        try {
          final parts = <String>[];
          final n = count(result);
          for (var i = 0; i < n; i++) {
            final ptr = segment(result, i);
            if (ptr != ffi.nullptr) parts.add(ptr.toDartString().trim());
          }
          text = parts.join(' ').trim();
        } finally {
          freeResult(result);
        }
      }
      if (text.isEmpty) return null;
      return OfflineTranscriptResult(
        ok: true,
        text: text,
        backend: 'crispasr-ffi:cohere-transcribe-2-nano',
      );
    });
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
      crispAsrFfiReady: await compute(_probe, customLibraryPaths),
      crispAsrCliPath: cliPath,
      loopbackServerUrl: loopback?.toString(),
    );
  }

  _NanoWorker? _worker;

  /// Completes the caller immediately. Synchronous native calls cannot safely
  /// be interrupted; the worker drains and unloads before accepting more work.
  void cancelPending() => _worker?.stop('transcription_cancelled');

  /// One in-flight request, no backlog of voice notes or unbounded isolates.
  Future<OfflineTranscriptResult> transcribeWavFile(
    String wavPath, {
    String? locale,
  }) {
    final worker = _worker ??= _NanoWorker(this, () => _worker = null);
    return worker.submit(wavPath, locale);
  }

  bool _stopping = false;
  HttpClient? _http;
  Process? _cli;

  Future<OfflineTranscriptResult> _transcribe(
    String wavPath,
    String? locale,
  ) async {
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
    if (await File(trimmed).length() > 16000 * 2 * 120 + 65536) {
      return const OfflineTranscriptResult(
        ok: false,
        reason: 'audio_too_large',
      );
    }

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
    if (!_stopping && loopback != null) {
      final httpRes = await _transcribeViaLoopbackServer(
        loopback,
        trimmed,
        lang,
      );
      if (httpRes != null) return httpRes;
    }

    // 2. In-process CrispASR FFI (libvoxbar_crispasr / libcrispasr) with local GGUF.
    final modelPath = await resolveInstalledModelPath();
    if (!_stopping && modelPath != null) {
      final ffiRes = await _transcribeViaCrispAsrFfi(modelPath, trimmed, lang);
      if (ffiRes != null) return ffiRes;
    }

    // 3. Local CrispASR CLI with Cohere Transcribe 2.0 Nano Q5_K GGUF.
    final cliPath = await resolveCrispAsrCliPath();
    if (!_stopping && modelPath != null && cliPath != null) {
      try {
        final args = <String>[
          '--model',
          modelPath,
          if (lang != 'auto') ...['--language', lang],
          trimmed,
        ];
        final proc = _cli = await Process.start(cliPath, args);
        if (_stopping) proc.kill(ProcessSignal.sigkill);
        final output = await Future.wait([
          _readText(proc.stdout),
          proc.stderr.drain<String>(''),
        ], eagerError: true);
        if (await proc.exitCode == 0) {
          final out = _extractTranscriptText(output.first);
          if (out.isNotEmpty) {
            return OfflineTranscriptResult(
              ok: true,
              text: out,
              backend: 'crispasr-cli:cohere-transcribe-2-nano',
            );
          }
        }
      } catch (_) {
        _cli?.kill(ProcessSignal.sigkill);
      } finally {
        _cli = null;
      }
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

  static Future<String> _readText(Stream<List<int>> stream) async {
    final bytes = BytesBuilder(copy: false);
    await for (final chunk in stream) {
      if (bytes.length + chunk.length > 1024 * 1024) {
        throw const FormatException('Transcript too large');
      }
      bytes.add(chunk);
    }
    return utf8.decode(bytes.takeBytes());
  }

  static String _extractTranscriptText(String raw) {
    final trimmed = raw.trim();
    if (trimmed.isEmpty) return '';
    if (trimmed.startsWith('{')) {
      try {
        final decoded = jsonDecode(trimmed);
        if (decoded is Map<String, dynamic>) {
          return (decoded['text'] ?? '').toString().trim();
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
    final client = _http = HttpClient()
      ..connectionTimeout = const Duration(seconds: 5)
      ..findProxy = (_) => 'DIRECT';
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
      req.followRedirects = false;
      req.headers.set(
        HttpHeaders.contentTypeHeader,
        'multipart/form-data; boundary=$boundary',
      );
      req.add(body.takeBytes());
      final resp = await req.close().timeout(const Duration(seconds: 45));
      final respText = await _readText(resp);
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
      _http = null;
    }
  }
}

typedef _WorkerInit = (SendPort, List<String>, List<String>, String?);
typedef _Job = (String, String?);

class _NanoWorker {
  _NanoWorker(this.owner, this.onExit) {
    replies.listen(_receive);
    Isolate.spawn<_WorkerInit>(
      _run,
      (
        replies.sendPort,
        owner.candidateModelPaths(),
        owner.customLibraryPaths,
        owner.loopbackServerUrl,
      ),
      onExit: replies.sendPort,
      debugName: 'cohere-nano',
    ).then<void>((_) {}, onError: (Object _) => _receive(null));
  }

  final CohereTranscribeNanoService owner;
  final VoidCallback onExit;
  final replies = ReceivePort();
  SendPort? _commands;
  Timer? _timer;
  Completer<OfflineTranscriptResult>? _pending;
  _Job? _job;
  bool _stopping = false;

  Future<OfflineTranscriptResult> submit(String path, String? locale) {
    if (_pending != null || _stopping) {
      return Future.value(
        const OfflineTranscriptResult(ok: false, reason: 'transcription_busy'),
      );
    }
    _timer?.cancel();
    _timer = Timer(owner.inferenceTimeout, () => stop('transcription_timeout'));
    final pending = _pending = Completer<OfflineTranscriptResult>();
    _job = (path, locale);
    _commands?.send(_job);
    return pending.future;
  }

  void stop(String reason) {
    if (_stopping) return;
    _stopping = true;
    _timer?.cancel();
    _pending?.complete(OfflineTranscriptResult(ok: false, reason: reason));
    _pending = null;
    _job = null;
    _commands?.send(null);
  }

  void _receive(dynamic message) {
    if (message == null) {
      stop('transcription_failed');
      replies.close();
      onExit();
    } else if (message is SendPort) {
      _commands = message;
      message.send(_job);
    } else if (!_stopping && message is OfflineTranscriptResult) {
      _timer?.cancel();
      _timer = Timer(owner.idleTimeout, () => stop('idle'));
      _pending!.complete(message);
      _pending = null;
      _job = null;
    }
  }

  static void _run(_WorkerInit init) {
    final (reply, models, libraries, url) = init;
    final service = CohereTranscribeNanoService(
      customModelPaths: models,
      customLibraryPaths: libraries,
      loopbackServerUrl: url,
    );
    final commands = ReceivePort();
    reply.send(commands.sendPort);
    var running = false;
    void shutdown() {
      service._releaseModel();
      commands.close();
    }

    commands.listen((message) async {
      if (message == null) {
        service._stopping = true;
        service._http?.close(force: true);
        service._cli?.kill(ProcessSignal.sigkill);
        if (!running) shutdown();
        return;
      }
      running = true;
      try {
        final (path, locale) = message as _Job;
        reply.send(await service._transcribe(path, locale));
      } catch (_) {
        reply.send(
          const OfflineTranscriptResult(
            ok: false,
            reason: 'transcription_failed',
          ),
        );
      } finally {
        running = false;
        if (service._stopping) shutdown();
      }
    });
  }
}

class _SingleDigestSink implements Sink<crypto.Digest> {
  late crypto.Digest digest;

  @override
  void add(crypto.Digest data) {
    digest = data;
  }

  @override
  void close() {}
}
