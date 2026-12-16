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

/// A verified file artifact belonging to a local offline ASR model.
@immutable
class OfflineAsrFileArtifact {
  const OfflineAsrFileArtifact({
    required this.fileName,
    required this.downloadUrl,
    required this.sizeBytes,
    required this.sha256,
  });

  final String fileName;
  final String downloadUrl;
  final int sizeBytes;
  final String sha256;
}

/// Official FunAudioLLM SenseVoice Small (INT8 ONNX) local offline ASR model
/// specification aligned with `huangyingting/voxbar` (`sherpa-onnx` runtime).
@immutable
class SenseVoiceSmallSpec {
  const SenseVoiceSmallSpec._();

  static const String modelId = 'sensevoice-small-int8';
  static const String displayName = 'SenseVoice Small (INT8 ONNX)';
  static const String directoryName = 'sensevoice-small-int8';
  static const String fileName = 'sensevoice-small.int8.onnx';
  static const String tokensFileName = 'tokens.txt';
  static const String runtimeEngine = 'sherpa-onnx';
  static const String license = 'Apache-2.0';
  static const String sizeLabel = '228 MB';
  static const int sizeBytes = 239549735;
  static const String modelDownloadUrl =
      'https://huggingface.co/csukuangfj/sherpa-onnx-sense-voice-zh-en-ja-ko-yue-2024-07-17/resolve/main/model.int8.onnx';
  static const String modelSha256 =
      'c71f0ce00bec95b07744e116345e33d8cbbe08cef896382cf907bf4b51a2cd51';
  static const String tokensDownloadUrl =
      'https://huggingface.co/csukuangfj/sherpa-onnx-sense-voice-zh-en-ja-ko-yue-2024-07-17/resolve/main/tokens.txt';
  static const String tokensSha256 =
      'f449eb28dc567533d7fa59be34e2abca8784f771850c78a47fb731a31429a1dc';
  static const List<OfflineAsrFileArtifact> files = <OfflineAsrFileArtifact>[
    OfflineAsrFileArtifact(
      fileName: fileName,
      downloadUrl: modelDownloadUrl,
      sizeBytes: 239233841,
      sha256: modelSha256,
    ),
    OfflineAsrFileArtifact(
      fileName: tokensFileName,
      downloadUrl: tokensDownloadUrl,
      sizeBytes: 315894,
      sha256: tokensSha256,
    ),
  ];
  static const List<String> supportedLanguages = <String>[
    '中文 (zh)',
    '粤语 (yue)',
    'English',
    '日本語',
    '한국어',
  ];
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

/// Snapshot of local offline ASR models (Cohere Transcribe 2.0 Nano +
/// SenseVoice Small INT8) and native runtime readiness (`crispasr` & `sherpa-onnx`).
@immutable
class CohereNanoRuntimeStatus {
  const CohereNanoRuntimeStatus({
    required this.modelPath,
    required this.crispAsrFfiReady,
    required this.crispAsrCliPath,
    required this.loopbackServerUrl,
    this.senseVoiceModelDir,
    this.sherpaFfiReady = false,
    this.sherpaCliPath,
    this.activeModelId = CohereTranscribeNanoSpec.modelId,
  });

  final String? modelPath;
  final bool crispAsrFfiReady;
  final String? crispAsrCliPath;
  final String? loopbackServerUrl;
  final String? senseVoiceModelDir;
  final bool sherpaFfiReady;
  final String? sherpaCliPath;
  final String activeModelId;

  bool get hasModel => modelPath != null && modelPath!.isNotEmpty;
  bool get hasLocalRunner =>
      crispAsrFfiReady ||
      (crispAsrCliPath != null && crispAsrCliPath!.isNotEmpty) ||
      (loopbackServerUrl != null && loopbackServerUrl!.isNotEmpty);
  bool get isReady =>
      (loopbackServerUrl != null && loopbackServerUrl!.isNotEmpty) ||
      (hasModel && hasLocalRunner);

  bool get hasSenseVoiceModel =>
      senseVoiceModelDir != null && senseVoiceModelDir!.isNotEmpty;
  bool get hasSenseVoiceRunner =>
      sherpaFfiReady ||
      (sherpaCliPath != null && sherpaCliPath!.isNotEmpty) ||
      (loopbackServerUrl != null && loopbackServerUrl!.isNotEmpty);
  bool get isSenseVoiceReady =>
      (loopbackServerUrl != null && loopbackServerUrl!.isNotEmpty) ||
      (hasSenseVoiceModel && hasSenseVoiceRunner);

  bool get isSenseVoiceActive => activeModelId == SenseVoiceSmallSpec.modelId;
  bool get hasActiveModel => isSenseVoiceActive ? hasSenseVoiceModel : hasModel;
  bool get isActiveReady => isSenseVoiceActive ? isSenseVoiceReady : isReady;
  bool get hasAnyModel => hasModel || hasSenseVoiceModel;
  bool get isAnyReady => isReady || isSenseVoiceReady;
  int get installedModelBytes =>
      (hasModel ? CohereTranscribeNanoSpec.sizeBytes : 0) +
      (hasSenseVoiceModel ? SenseVoiceSmallSpec.sizeBytes : 0);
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

/// 100% local, zero-cloud on-device voice transcription service supporting both
/// **Cohere Transcribe 2.0 Nano (Q5_K GGUF via `crispasr`)** and
/// **FunAudioLLM SenseVoice Small (INT8 ONNX via `sherpa-onnx`)** — matching
/// `huangyingting/voxbar`.
///
/// Privacy invariant: audio bytes NEVER leave the local host. Any configured
/// HTTP endpoint is strictly restricted to loopback (`127.0.0.1`, `localhost`,
/// `::1`).
class CohereTranscribeNanoService {
  CohereTranscribeNanoService({
    this.customModelPaths = const [],
    this.customLibraryPaths = const [],
    this.customSenseVoiceModelDirs = const [],
    this.customSherpaLibraryPaths = const [],
    this.loopbackServerUrl,
    this.allowExternalLibraries = !kReleaseMode,
    String? modelsRootDir,
    String? activeModelId,
    this.idleTimeout = const Duration(minutes: 2),
    this.inferenceTimeout = const Duration(minutes: 2),
  }) : _modelsRootDir = modelsRootDir?.trim().isNotEmpty == true
           ? modelsRootDir!.trim()
           : null,
       _activeModelId = normalizeModelId(
         activeModelId ?? recommendedDefaultModelId,
       );

  final List<String> customModelPaths;
  final List<String> customLibraryPaths;
  final List<String> customSenseVoiceModelDirs;
  final List<String> customSherpaLibraryPaths;
  final String? loopbackServerUrl;

  /// Issue #40: In release builds (`kReleaseMode`), dynamic library loading is
  /// pinned to app-bundled `$ORIGIN/lib/` (rejecting symlinks and arbitrary
  /// environment / home-directory sideload paths) unless explicitly opted in.
  final bool allowExternalLibraries;
  final Duration idleTimeout;
  final Duration inferenceTimeout;
  String? _modelsRootDir;
  String _activeModelId;
  String? _downloadedPath;
  String? _downloadedSenseVoiceDir;
  _DownloadHandle? _activeDownload;

  /// Platform-aware default model: SenseVoice Small (228 MB, fast INT8 ONNX)
  /// on mobile devices (Android/iOS) and Cohere Transcribe 2.0 Nano (339 MB,
  /// 14 languages) on desktop.
  static String get recommendedDefaultModelId =>
      (Platform.isAndroid || Platform.isIOS)
      ? SenseVoiceSmallSpec.modelId
      : CohereTranscribeNanoSpec.modelId;

  /// Configures a persistent platform-appropriate root directory for owned
  /// model downloads (e.g. Android `noBackupFilesDir/models`).
  void setModelsRootDir(String? dirPath) {
    final trimmed = dirPath?.trim();
    _modelsRootDir = (trimmed == null || trimmed.isEmpty) ? null : trimmed;
  }

  String? get modelsRootDir => _modelsRootDir;

  /// Cancels any currently running background model download.
  void cancelActiveDownload() {
    _activeDownload?.cancel();
  }

  /// Normalizes a requested offline ASR model ID to a known supported model.
  static String normalizeModelId(String? raw) {
    final trimmed = (raw ?? '').trim().toLowerCase();
    if (trimmed == SenseVoiceSmallSpec.modelId ||
        trimmed == 'sensevoice' ||
        trimmed == 'sensevoice-small') {
      return SenseVoiceSmallSpec.modelId;
    }
    return CohereTranscribeNanoSpec.modelId;
  }

  String get activeModelId => _activeModelId;

  set activeModelId(String value) {
    final normalized = normalizeModelId(value);
    if (_activeModelId == normalized) return;
    _activeModelId = normalized;
    cancelPending();
  }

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

  /// Normalizes BCP-47 locales for FunAudioLLM SenseVoice (`zh`, `yue`, `en`,
  /// `ja`, `ko`), falling back to `''` (auto-detect) for unsupported languages
  /// so sherpa-onnx never fails recognizer creation (matching VoxBar).
  static String normalizeSenseVoiceLanguageCode(String? locale) {
    final raw = (locale ?? '').trim().toLowerCase().replaceAll('_', '-');
    if (raw.isEmpty || raw == 'system' || raw == 'auto') return '';
    if (raw == 'yue' ||
        raw.startsWith('yue-') ||
        raw.contains('zh-hk') ||
        raw.contains('zh-mo') ||
        raw.contains('zh-yue') ||
        raw == 'cantonese') {
      return 'yue';
    }
    if (raw.startsWith('zh')) return 'zh';
    if (raw.startsWith('en')) return 'en';
    if (raw.startsWith('ja')) return 'ja';
    if (raw.startsWith('ko')) return 'ko';
    return '';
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
    final sep = Platform.pathSeparator;
    const fn = CohereTranscribeNanoSpec.fileName;
    final root = _modelsRootDir;
    if (root != null && root.isNotEmpty) {
      return '$root$sep$fn';
    }
    final home =
        Platform.environment['HOME']?.trim() ??
        Platform.environment['USERPROFILE']?.trim() ??
        Directory.systemTemp.path;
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

  /// Queries available free disk space (in bytes) on the filesystem hosting
  /// [directoryPath], or returns `null` if unavailable on this platform.
  static Future<int?> checkAvailableDiskSpaceBytes(String directoryPath) async {
    try {
      if (Platform.isLinux || Platform.isMacOS || Platform.isAndroid) {
        final res = await Process.run('df', ['-Pk', directoryPath]);
        if (res.exitCode == 0) {
          final lines = res.stdout.toString().trim().split('\n');
          if (lines.length >= 2) {
            final cols = lines.last.trim().split(RegExp(r'\s+'));
            if (cols.length >= 4) {
              final kb = int.tryParse(cols[3]);
              if (kb != null && kb >= 0) return kb * 1024;
            }
          }
        }
      }
    } catch (_) {}
    return null;
  }

  /// Downloads `cohere-transcribe-2-nano-q5_k.gguf` in a background isolate
  /// with throttled streaming progress, free-space verification, cancellation,
  /// and strict SHA-256 verification before atomically moving into place.
  Future<CohereModelDownloadResult> downloadModel({
    void Function(double progress)? onProgress,
    Uri? downloadUriOverride,
    String? expectedSha256Override,
    String? destinationPathOverride,
    int? requiredFreeBytesOverride,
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
      final requiredBytes =
          requiredFreeBytesOverride ??
          (isLoopback
              ? 0
              : CohereTranscribeNanoSpec.sizeBytes + 64 * 1024 * 1024);
      if (requiredBytes > 0) {
        final freeBytes = await checkAvailableDiskSpaceBytes(
          destFile.parent.path,
        );
        if (freeBytes != null && freeBytes < requiredBytes) {
          return const CohereModelDownloadResult(
            ok: false,
            reason: 'insufficient_disk_space',
          );
        }
      }
    } catch (e) {
      return CohereModelDownloadResult(ok: false, reason: 'download_failed:$e');
    }

    final handle = _DownloadHandle();
    _activeDownload = handle;
    try {
      final result = await _runBackgroundDownload(
        handle: handle,
        onProgress: onProgress,
        isMultiFile: false,
        destinationPath: destPath,
        artifacts: [
          (
            CohereTranscribeNanoSpec.fileName,
            uri.toString(),
            CohereTranscribeNanoSpec.sizeBytes,
            expectedHash,
          ),
        ],
      );
      if (result.ok) {
        cancelPending();
        _downloadedPath = destPath;
        onProgress?.call(1.0);
      }
      return result;
    } finally {
      if (identical(_activeDownload, handle)) {
        _activeDownload = null;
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

  /// Returns candidate local directories where SenseVoice Small (`*.onnx` +
  /// `tokens.txt`) may already exist, including shared VoxBar storage.
  List<String> candidateSenseVoiceModelDirs() {
    final out = <String>[];
    for (final key in const [
      'RELAYCHAT_SENSEVOICE_MODEL_DIR',
      'VOXBAR_SENSEVOICE_MODEL_DIR',
    ]) {
      final envDir = Platform.environment[key]?.trim();
      if (envDir != null && envDir.isNotEmpty) out.add(envDir);
    }
    out.addAll(customSenseVoiceModelDirs);
    out.addAll([?_downloadedSenseVoiceDir, defaultSenseVoiceInstallDir()]);
    final home =
        Platform.environment['HOME']?.trim() ??
        Platform.environment['USERPROFILE']?.trim() ??
        '';
    if (home.isNotEmpty) {
      final sep = Platform.pathSeparator;
      const dn = SenseVoiceSmallSpec.directoryName;
      out.addAll([
        '$home$sep.local${sep}share${sep}relaychat${sep}models$sep$dn',
        '$home$sep.local${sep}share${sep}voxbar${sep}models$sep$dn',
        '$home${sep}Library${sep}Application Support${sep}RelayChat${sep}models$sep$dn',
        '$home${sep}Library${sep}Application Support${sep}VoxBar${sep}models$sep$dn',
        '$home${sep}Library${sep}Application Support${sep}voxbar${sep}models$sep$dn',
      ]);
      final appData = Platform.environment['APPDATA']?.trim();
      if (appData != null && appData.isNotEmpty) {
        out.add('$appData${sep}voxbar${sep}models$sep$dn');
      }
    }
    return out.toSet().toList();
  }

  /// Default owned local installation directory for SenseVoice Small INT8 ONNX.
  String defaultSenseVoiceInstallDir() {
    final sep = Platform.pathSeparator;
    const dn = SenseVoiceSmallSpec.directoryName;
    final root = _modelsRootDir;
    if (root != null && root.isNotEmpty) {
      return '$root$sep$dn';
    }
    final home =
        Platform.environment['HOME']?.trim() ??
        Platform.environment['USERPROFILE']?.trim() ??
        Directory.systemTemp.path;
    if (Platform.isMacOS) {
      return '$home${sep}Library${sep}Application Support${sep}RelayChat${sep}models$sep$dn';
    }
    if (Platform.isWindows) {
      final localApp =
          Platform.environment['LOCALAPPDATA']?.trim() ??
          '$home${sep}AppData${sep}Local';
      return '$localApp${sep}RelayChat${sep}models$sep$dn';
    }
    return '$home$sep.local${sep}share${sep}relaychat${sep}models$sep$dn';
  }

  /// Validates a SenseVoice model directory (mirrors `voxbar_sherpa_discover`:
  /// single non-aux `.onnx` + `tokens.txt`, rejecting encoder/decoder/joiner
  /// multi-file layouts that would cause sherpa-onnx to abort).
  static ({String dir, String modelPath, String tokensPath})?
  inspectSenseVoiceDir(String inputDir) {
    var cur = Directory(inputDir);
    for (var depth = 0; depth < 2; depth++) {
      if (!cur.existsSync()) return null;
      String? modelPath;
      var modelIsInt8 = false;
      String? tokensPath;
      var tokensRank = 0;
      final subdirs = <Directory>[];
      try {
        for (final ent in cur.listSync(followLinks: false)) {
          if (ent is Directory) {
            final base = ent.path.split(Platform.pathSeparator).last;
            if (!base.startsWith('.')) subdirs.add(ent);
            continue;
          }
          if (ent is! File) continue;
          final name = ent.path.split(Platform.pathSeparator).last;
          final lower = name.toLowerCase();
          if (name.startsWith('.')) continue;
          if (lower.endsWith('.txt')) {
            final rank = lower == 'tokens.txt'
                ? 2
                : lower.contains('tokens')
                ? 1
                : 0;
            if (rank > tokensRank) {
              tokensRank = rank;
              tokensPath = ent.path;
            }
            continue;
          }
          if (!lower.endsWith('.onnx')) continue;
          if (lower.contains('silero_vad') ||
              lower.contains('ten-vad') ||
              lower.contains('ten_vad')) {
            continue;
          }
          if (lower.startsWith('encoder') ||
              lower.startsWith('decoder') ||
              lower.startsWith('joiner') ||
              lower.contains('nemo128') ||
              lower.contains('-model.')) {
            return null;
          }
          final isInt8 =
              lower.contains('.int8.onnx') ||
              lower.contains('-int8.onnx') ||
              lower.contains('_int8.onnx');
          if (modelPath == null || (isInt8 && !modelIsInt8)) {
            modelPath = ent.path;
            modelIsInt8 = isInt8;
          }
        }
      } catch (_) {
        return null;
      }
      if (modelPath != null && tokensPath != null) {
        return (dir: cur.path, modelPath: modelPath, tokensPath: tokensPath);
      }
      if (modelPath == null && subdirs.length == 1) {
        cur = subdirs.single;
      } else {
        break;
      }
    }
    return null;
  }

  /// Non-blocking async version of [inspectSenseVoiceDir] so the UI isolate
  /// never performs synchronous filesystem directory traversal.
  static Future<({String dir, String modelPath, String tokensPath})?>
  inspectSenseVoiceDirAsync(String inputDir) async {
    var cur = Directory(inputDir);
    for (var depth = 0; depth < 2; depth++) {
      if (await FileSystemEntity.type(cur.path, followLinks: false) !=
          FileSystemEntityType.directory) {
        return null;
      }
      String? modelPath;
      var modelIsInt8 = false;
      String? tokensPath;
      var tokensRank = 0;
      final subdirs = <Directory>[];
      try {
        await for (final ent in cur.list(followLinks: false)) {
          if (ent is Directory) {
            final base = ent.path.split(Platform.pathSeparator).last;
            if (!base.startsWith('.')) subdirs.add(ent);
            continue;
          }
          if (ent is! File) continue;
          final name = ent.path.split(Platform.pathSeparator).last;
          final lower = name.toLowerCase();
          if (name.startsWith('.')) continue;
          if (lower.endsWith('.txt')) {
            final rank = lower == 'tokens.txt'
                ? 2
                : lower.contains('tokens')
                ? 1
                : 0;
            if (rank > tokensRank) {
              tokensRank = rank;
              tokensPath = ent.path;
            }
            continue;
          }
          if (!lower.endsWith('.onnx')) continue;
          if (lower.contains('silero_vad') ||
              lower.contains('ten-vad') ||
              lower.contains('ten_vad')) {
            continue;
          }
          if (lower.startsWith('encoder') ||
              lower.startsWith('decoder') ||
              lower.startsWith('joiner') ||
              lower.contains('nemo128') ||
              lower.contains('-model.')) {
            return null;
          }
          final isInt8 =
              lower.contains('.int8.onnx') ||
              lower.contains('-int8.onnx') ||
              lower.contains('_int8.onnx');
          if (modelPath == null || (isInt8 && !modelIsInt8)) {
            modelPath = ent.path;
            modelIsInt8 = isInt8;
          }
        }
      } catch (_) {
        return null;
      }
      if (modelPath != null && tokensPath != null) {
        return (dir: cur.path, modelPath: modelPath, tokensPath: tokensPath);
      }
      if (modelPath == null && subdirs.length == 1) {
        cur = subdirs.single;
      } else {
        break;
      }
    }
    return null;
  }

  /// Resolves the first existing valid SenseVoice Small directory on disk.
  Future<String?> resolveInstalledSenseVoiceDir() async {
    for (final d in candidateSenseVoiceModelDirs()) {
      try {
        final inspected = await inspectSenseVoiceDirAsync(d);
        if (inspected != null) return inspected.dir;
      } catch (_) {}
    }
    return null;
  }

  /// Downloads SenseVoice Small (`sensevoice-small.int8.onnx` + `tokens.txt`)
  /// in a background isolate with throttled streaming progress, free-space
  /// verification, cancellation, and strict SHA-256 verification before
  /// atomically publishing the directory.
  Future<CohereModelDownloadResult> downloadSenseVoiceModel({
    void Function(double progress)? onProgress,
    List<OfflineAsrFileArtifact>? artifactsOverride,
    String? destinationDirOverride,
    int? requiredFreeBytesOverride,
  }) async {
    final artifacts = artifactsOverride ?? SenseVoiceSmallSpec.files;
    if (artifacts.isEmpty) {
      return const CohereModelDownloadResult(
        ok: false,
        reason: 'no_artifacts_specified',
      );
    }
    var allLoopback = true;
    for (final a in artifacts) {
      final uri = Uri.tryParse(a.downloadUrl);
      final isLoopback = parseStrictLoopbackUrl(a.downloadUrl) != null;
      if (!isLoopback) allLoopback = false;
      if (uri == null || (uri.scheme != 'https' && !isLoopback)) {
        return const CohereModelDownloadResult(
          ok: false,
          reason: 'insecure_download_url',
        );
      }
    }
    final destDirPath = destinationDirOverride ?? defaultSenseVoiceInstallDir();
    final destDir = Directory(destDirPath);
    try {
      await destDir.parent.create(recursive: true);
      if (await destDir.parent.resolveSymbolicLinks() !=
              destDir.parent.absolute.path ||
          await FileSystemEntity.isLink(destDirPath)) {
        return const CohereModelDownloadResult(
          ok: false,
          reason: 'shared_model_path',
        );
      }
      final requiredBytes =
          requiredFreeBytesOverride ??
          (allLoopback ? 0 : SenseVoiceSmallSpec.sizeBytes + 64 * 1024 * 1024);
      if (requiredBytes > 0) {
        final freeBytes = await checkAvailableDiskSpaceBytes(
          destDir.parent.path,
        );
        if (freeBytes != null && freeBytes < requiredBytes) {
          return const CohereModelDownloadResult(
            ok: false,
            reason: 'insufficient_disk_space',
          );
        }
      }
    } catch (e) {
      return CohereModelDownloadResult(ok: false, reason: 'download_failed:$e');
    }

    final handle = _DownloadHandle();
    _activeDownload = handle;
    try {
      final result = await _runBackgroundDownload(
        handle: handle,
        onProgress: onProgress,
        isMultiFile: true,
        destinationPath: destDirPath,
        artifacts: [
          for (final a in artifacts)
            (
              a.fileName,
              a.downloadUrl,
              a.sizeBytes,
              a.sha256.trim().toLowerCase(),
            ),
        ],
      );
      if (result.ok) {
        cancelPending();
        _downloadedSenseVoiceDir = destDirPath;
        onProgress?.call(1.0);
      }
      return result;
    } finally {
      if (identical(_activeDownload, handle)) {
        _activeDownload = null;
      }
    }
  }

  /// Removes only RelayChat's owned SenseVoice Small model directory.
  /// Shared/discovered directories (e.g. VoxBar) remain read-only.
  Future<bool> deleteInstalledSenseVoiceModel() async {
    final p = _downloadedSenseVoiceDir ?? defaultSenseVoiceInstallDir();
    try {
      final d = Directory(p);
      if (await FileSystemEntity.type(p, followLinks: false) ==
              FileSystemEntityType.directory &&
          await d.resolveSymbolicLinks() == d.absolute.path) {
        cancelPending();
        await d.delete(recursive: true);
        _downloadedSenseVoiceDir = null;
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

  /// Human-friendly failure explanation for UI feedback (`#18` + `#37`-`#39`).
  static String describeFailureReason(
    String? reason, {
    required bool isEnglish,
  }) => switch (reason) {
    'cohere_nano_model_missing' =>
      isEnglish
          ? 'Offline voice pack (339 MB) not downloaded yet. Tap to download or open Me → General & Voice.'
          : '尚未下载高清多语离线语音包（339 MB），可立即下载或前往「我 → 语音与通用」。',
    'sensevoice_model_missing' =>
      isEnglish
          ? 'Offline voice pack (228 MB) not downloaded yet. Tap to download or open Me → General & Voice.'
          : '尚未下载轻量极速离线语音包（228 MB），可立即下载或前往「我 → 语音与通用」。',
    'crispasr_runtime_unavailable' =>
      isEnglish
          ? 'Voice pack found, but the local transcription runtime is not bundled on this device.'
          : '已检测到离线语音包，但当前设备未包含对应的本地转写组件。',
    'sherpa_runtime_unavailable' =>
      isEnglish
          ? 'Voice pack found, but the local SenseVoice transcription runtime is not bundled on this device.'
          : '已检测到离线语音包，但当前设备未包含轻量语音转写组件。',
    'insufficient_disk_space' =>
      isEnglish
          ? 'Not enough free storage space to download this voice pack.'
          : '设备剩余存储空间不足，请先在「我 → 存储空间与缓存」清理后再下载。',
    'download_cancelled' =>
      isEnglish ? 'Voice pack download cancelled.' : '已取消下载离线语音包。',
    'transcription_queue_full' =>
      isEnglish
          ? 'Too many voice notes queued. Please wait a moment.'
          : '排队转写的语音较多，请稍候片刻再试。',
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

  static bool _hasRelayChatCrispShim(ffi.DynamicLibrary lib) {
    if (!lib.providesSymbol('relaychat_crispasr_transcribe_pcm16') ||
        !lib.providesSymbol('relaychat_asr_free_string') ||
        !lib.providesSymbol('relaychat_asr_release_cached_models') ||
        !lib.providesSymbol('relaychat_asr_capabilities')) {
      return false;
    }
    final capabilities = lib
        .lookupFunction<ffi.Int32 Function(), int Function()>(
          'relaychat_asr_capabilities',
        );
    const crispAsrCapability = 1 << 3;
    return (capabilities() & crispAsrCapability) != 0;
  }

  static bool _hasLegacyVoxbarCrispShim(ffi.DynamicLibrary lib) {
    if (!lib.providesSymbol('voxbar_crispasr_transcribe_pcm16') ||
        !lib.providesSymbol('voxbar_free_string') ||
        !lib.providesSymbol('voxbar_release_cached_models') ||
        !lib.providesSymbol('voxbar_shim_capabilities')) {
      return false;
    }
    final capabilities = lib
        .lookupFunction<ffi.Int32 Function(), int Function()>(
          'voxbar_shim_capabilities',
        );
    const crispAsrCapability = 1 << 3;
    return (capabilities() & crispAsrCapability) != 0;
  }

  static bool _hasRelayChatSherpaShim(ffi.DynamicLibrary lib) {
    if (!lib.providesSymbol('relaychat_sherpa_transcribe_pcm16') ||
        !lib.providesSymbol('relaychat_asr_free_string') ||
        !lib.providesSymbol('relaychat_asr_release_cached_models') ||
        !lib.providesSymbol('relaychat_asr_capabilities')) {
      return false;
    }
    final capabilities = lib
        .lookupFunction<ffi.Int32 Function(), int Function()>(
          'relaychat_asr_capabilities',
        );
    const sherpaCapability = 1 << 1;
    return (capabilities() & sherpaCapability) != 0;
  }

  static bool _hasLegacyVoxbarSherpaShim(ffi.DynamicLibrary lib) {
    if (!lib.providesSymbol('voxbar_sherpa_transcribe_pcm16') ||
        !lib.providesSymbol('voxbar_free_string') ||
        !lib.providesSymbol('voxbar_release_cached_models') ||
        !lib.providesSymbol('voxbar_shim_capabilities')) {
      return false;
    }
    final capabilities = lib
        .lookupFunction<ffi.Int32 Function(), int Function()>(
          'voxbar_shim_capabilities',
        );
    const sherpaCapability = 1 << 1;
    return (capabilities() & sherpaCapability) != 0;
  }

  static bool _isPinnedTrustedFile(String candidate) {
    if (!candidate.contains(Platform.pathSeparator) &&
        !candidate.contains('/')) {
      return Platform.isAndroid;
    }
    try {
      return FileSystemEntity.typeSync(candidate, followLinks: false) ==
          FileSystemEntityType.file;
    } catch (_) {
      return false;
    }
  }

  static ffi.DynamicLibrary? _openCrispAsrLibrary(
    List<String> customLibraryPaths, {
    bool allowExternalLibraries = !kReleaseMode,
  }) {
    if (kIsWeb) return null;
    final libNames = Platform.isLinux || Platform.isAndroid
        ? const [
            'librelaychat_crispasr.so',
            'libvoxbar_crispasr.so',
            'libcrispasr.so',
          ]
        : Platform.isMacOS
        ? const [
            'librelaychat_crispasr.dylib',
            'libvoxbar_crispasr.dylib',
            'libcrispasr.dylib',
          ]
        : Platform.isWindows
        ? const [
            'relaychat_crispasr.dll',
            'voxbar_crispasr.dll',
            'crispasr.dll',
          ]
        : const <String>[];
    final sep = Platform.pathSeparator;
    final exeDir = File(Platform.resolvedExecutable).parent.path;
    final bundledCandidates = <String>[
      if (Platform.isLinux)
        for (final name in libNames) '$exeDir/lib/$name',
      if (Platform.isLinux) '$exeDir/lib/crispasr/libcrispasr.so',
      if (Platform.isAndroid) ...libNames,
    ];
    final envDirCandidates = <String>[];
    if (allowExternalLibraries) {
      for (final envKey in const [
        'RELAYCHAT_CRISPASR_LIB_DIR',
        'RELAYCHAT_ASR_LIB_DIR',
        'VOXBAR_NATIVE_LIB_DIR',
      ]) {
        final dir = Platform.environment[envKey]?.trim();
        if (dir != null && dir.isNotEmpty) {
          for (final name in libNames) {
            envDirCandidates.add('$dir$sep$name');
          }
          if (Platform.isLinux) {
            envDirCandidates.add('$dir/crispasr/libcrispasr.so');
          }
        }
      }
    }
    final home = Platform.environment['HOME']?.trim() ?? '';
    final candidates = <String>[
      if (allowExternalLibraries) ...customLibraryPaths,
      if (allowExternalLibraries &&
          Platform.environment['RELAYCHAT_CRISPASR_LIB']?.trim().isNotEmpty ==
              true)
        Platform.environment['RELAYCHAT_CRISPASR_LIB']!.trim(),
      ...envDirCandidates,
      ...bundledCandidates,
      if (allowExternalLibraries && Platform.isLinux && home.isNotEmpty)
        for (final name in libNames) '$home/.local/share/voxbar/lib/$name',
      if (allowExternalLibraries && Platform.isLinux)
        for (final name in libNames) '/opt/voxbar/lib/$name',
      if (allowExternalLibraries) ...libNames,
    ];
    for (final candidate in candidates) {
      if (!allowExternalLibraries && !_isPinnedTrustedFile(candidate)) {
        continue;
      }
      try {
        final lib = ffi.DynamicLibrary.open(candidate);
        if (_hasRelayChatCrispShim(lib) || _hasLegacyVoxbarCrispShim(lib)) {
          return lib;
        }
        if (const [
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

  static ffi.DynamicLibrary? _openSherpaLibrary(
    List<String> customSherpaPaths, {
    bool allowExternalLibraries = !kReleaseMode,
  }) {
    if (kIsWeb) return null;
    final libNames = Platform.isLinux || Platform.isAndroid
        ? const ['librelaychat_sherpa.so', 'libvoxbar_sherpa.so']
        : Platform.isMacOS
        ? const ['librelaychat_sherpa.dylib', 'libvoxbar_sherpa.dylib']
        : Platform.isWindows
        ? const ['relaychat_sherpa.dll', 'voxbar_sherpa.dll']
        : const <String>[];
    final sep = Platform.pathSeparator;
    final exeDir = File(Platform.resolvedExecutable).parent.path;
    final bundledCandidates = <String>[
      if (Platform.isLinux)
        for (final name in libNames) '$exeDir/lib/$name',
      if (Platform.isAndroid) ...libNames,
    ];
    final envDirCandidates = <String>[];
    if (allowExternalLibraries) {
      for (final envKey in const [
        'RELAYCHAT_SHERPA_LIB_DIR',
        'RELAYCHAT_ASR_LIB_DIR',
        'VOXBAR_NATIVE_LIB_DIR',
      ]) {
        final dir = Platform.environment[envKey]?.trim();
        if (dir != null && dir.isNotEmpty) {
          for (final name in libNames) {
            envDirCandidates.add('$dir$sep$name');
          }
        }
      }
    }
    final home = Platform.environment['HOME']?.trim() ?? '';
    final candidates = <String>[
      if (allowExternalLibraries) ...customSherpaPaths,
      if (allowExternalLibraries &&
          Platform.environment['RELAYCHAT_SHERPA_LIB']?.trim().isNotEmpty ==
              true)
        Platform.environment['RELAYCHAT_SHERPA_LIB']!.trim(),
      ...envDirCandidates,
      ...bundledCandidates,
      if (allowExternalLibraries && Platform.isLinux && home.isNotEmpty)
        for (final name in libNames) '$home/.local/share/voxbar/lib/$name',
      if (allowExternalLibraries && Platform.isLinux)
        for (final name in libNames) '/opt/voxbar/lib/$name',
      if (allowExternalLibraries) ...libNames,
    ];
    for (final candidate in candidates) {
      if (!allowExternalLibraries && !_isPinnedTrustedFile(candidate)) {
        continue;
      }
      try {
        final lib = ffi.DynamicLibrary.open(candidate);
        if (_hasRelayChatSherpaShim(lib) || _hasLegacyVoxbarSherpaShim(lib)) {
          return lib;
        }
        lib.close();
      } catch (_) {}
    }
    return null;
  }

  /// Probes whether an in-process `librelaychat_crispasr` / `libcrispasr`
  /// native library is loadable with CrispASR session symbols.
  bool probeCrispAsrFfiAvailable() =>
      _probe(customLibraryPaths, allowExternalLibraries);

  /// Probes whether an in-process `librelaychat_sherpa` native library is
  /// loadable with SenseVoice / sherpa-onnx capabilities (`1 << 1`).
  bool probeSherpaFfiAvailable() =>
      _probeSherpa(customSherpaLibraryPaths, allowExternalLibraries);

  static bool _probe(List<String> paths, bool allowExternal) {
    final lib = _openCrispAsrLibrary(
      paths,
      allowExternalLibraries: allowExternal,
    );
    lib?.close();
    return lib != null;
  }

  static bool _probeSherpa(List<String> paths, bool allowExternal) {
    final lib = _openSherpaLibrary(
      paths,
      allowExternalLibraries: allowExternal,
    );
    lib?.close();
    return lib != null;
  }

  static (bool, bool) _probeBoth((List<String>, List<String>, bool) args) {
    final (crispPaths, sherpaPaths, allowExternal) = args;
    return (
      _probe(crispPaths, allowExternal),
      _probeSherpa(sherpaPaths, allowExternal),
    );
  }

  // These handles never cross the worker isolate boundary.
  ffi.DynamicLibrary? _library;
  ffi.DynamicLibrary? _sherpaLibrary;
  ffi.Pointer<ffi.Void> _session = ffi.nullptr;
  String? _sessionModel;

  void _releaseModel() {
    final lib = _library;
    if (lib != null) {
      if (lib.providesSymbol('relaychat_asr_release_cached_models')) {
        lib.lookupFunction<ffi.Void Function(), void Function()>(
          'relaychat_asr_release_cached_models',
        )();
      } else if (lib.providesSymbol('voxbar_release_cached_models')) {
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
    final sherpa = _sherpaLibrary;
    if (sherpa != null) {
      if (sherpa.providesSymbol('relaychat_asr_release_cached_models')) {
        sherpa.lookupFunction<ffi.Void Function(), void Function()>(
          'relaychat_asr_release_cached_models',
        )();
      } else if (sherpa.providesSymbol('voxbar_release_cached_models')) {
        sherpa.lookupFunction<ffi.Void Function(), void Function()>(
          'voxbar_release_cached_models',
        )();
      }
      sherpa.close();
      _sherpaLibrary = null;
    }
  }

  Future<OfflineTranscriptResult?> _transcribeViaSherpaFfi(
    String modelDir,
    String wavPath,
    String language,
  ) async {
    final lib = _sherpaLibrary ??= _openSherpaLibrary(
      customSherpaLibraryPaths,
      allowExternalLibraries: allowExternalLibraries,
    );
    if (lib == null) return null;
    final wavBytes = await File(wavPath).readAsBytes();
    if (_stopping) return null;
    final pcm16 = extractPcm16Samples(wavBytes);
    if (pcm16 == null || pcm16.isEmpty) {
      return const OfflineTranscriptResult(ok: false, reason: 'invalid_wav');
    }

    return pkg_ffi.using((arena) {
      final dirPtr = modelDir.toNativeUtf8(allocator: arena);
      final langPtr = language.toNativeUtf8(allocator: arena);
      final pcmPtr = arena<ffi.Float>(pcm16.length);
      final floats = pcmPtr.asTypedList(pcm16.length);
      for (var i = 0; i < pcm16.length; i++) {
        floats[i] = pcm16[i] / 32768.0;
      }
      // 2 threads keeps mobile/desktop CPU usage ~56% lower than 4 threads
      // with comparable SenseVoice latency.
      const threads = 2;
      final isFirstParty = lib.providesSymbol(
        'relaychat_sherpa_transcribe_pcm16',
      );
      final transcribe = lib
          .lookupFunction<_VoxbarTranscribeNative, _VoxbarTranscribeDart>(
            isFirstParty
                ? 'relaychat_sherpa_transcribe_pcm16'
                : 'voxbar_sherpa_transcribe_pcm16',
          );
      final freeStr = lib.lookupFunction<_VoxbarFreeNative, _VoxbarFreeDart>(
        isFirstParty ? 'relaychat_asr_free_string' : 'voxbar_free_string',
      );
      final ptr = transcribe(
        dirPtr,
        pcmPtr,
        pcm16.length,
        16000,
        langPtr,
        threads,
      );
      if (ptr == ffi.nullptr) return null;
      final String text;
      try {
        text = ptr.toDartString().trim();
      } finally {
        freeStr(ptr);
      }
      if (text.isEmpty) return null;
      return OfflineTranscriptResult(
        ok: true,
        text: text,
        backend: 'sherpa-onnx-ffi:sensevoice-small-int8',
      );
    });
  }

  Future<OfflineTranscriptResult?> _transcribeViaCrispAsrFfi(
    String modelPath,
    String wavPath,
    String language,
  ) async {
    final lib = _library ??= _openCrispAsrLibrary(
      customLibraryPaths,
      allowExternalLibraries: allowExternalLibraries,
    );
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
      final isFirstParty = lib.providesSymbol(
        'relaychat_crispasr_transcribe_pcm16',
      );
      if (isFirstParty ||
          lib.providesSymbol('voxbar_crispasr_transcribe_pcm16')) {
        final transcribe = lib
            .lookupFunction<_VoxbarTranscribeNative, _VoxbarTranscribeDart>(
              isFirstParty
                  ? 'relaychat_crispasr_transcribe_pcm16'
                  : 'voxbar_crispasr_transcribe_pcm16',
            );
        final freeStr = lib.lookupFunction<_VoxbarFreeNative, _VoxbarFreeDart>(
          isFirstParty ? 'relaychat_asr_free_string' : 'voxbar_free_string',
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

  Future<String?> resolveSherpaCliPath() async {
    final envBin = Platform.environment['RELAYCHAT_SHERPA_BIN']?.trim();
    if (envBin != null && envBin.isNotEmpty) {
      if (await File(envBin).exists()) return envBin;
    }
    if (!Platform.isLinux && !Platform.isMacOS && !Platform.isWindows) {
      return null;
    }
    final cmd = Platform.isWindows ? 'where' : 'which';
    for (final bin in const [
      'sherpa-onnx-offline',
      'sherpa-onnx-offline.exe',
    ]) {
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
    final senseVoiceDir = await resolveInstalledSenseVoiceDir();
    final cliPath = await resolveCrispAsrCliPath();
    final sherpaCliPath = await resolveSherpaCliPath();
    final loopback = parseStrictLoopbackUrl(
      loopbackServerUrl ?? Platform.environment['RELAYCHAT_CRISPASR_URL'],
    );
    final (crispReady, sherpaReady) = await compute(_probeBoth, (
      customLibraryPaths,
      customSherpaLibraryPaths,
      allowExternalLibraries,
    ));
    return CohereNanoRuntimeStatus(
      modelPath: modelPath,
      crispAsrFfiReady: crispReady,
      crispAsrCliPath: cliPath,
      loopbackServerUrl: loopback?.toString(),
      senseVoiceModelDir: senseVoiceDir,
      sherpaFfiReady: sherpaReady,
      sherpaCliPath: sherpaCliPath,
      activeModelId: _activeModelId,
    );
  }

  _NanoWorker? _worker;

  /// Completes the caller immediately. Synchronous native calls cannot safely
  /// be interrupted; the worker drains and unloads before accepting more work.
  void cancelPending() => _worker?.stop('transcription_cancelled');

  /// Releases cached native ONNX/GGUF ASR weights immediately when no
  /// transcription is currently running (e.g., mobile app backgrounded or OS
  /// memory pressure, reclaiming 228–339 MB RAM, #56).
  void releaseIdleModels() {
    final worker = _worker;
    if (worker != null && !worker.isBusy) {
      worker.stop('idle_reclaim');
    }
  }

  /// One in-flight request, no backlog of voice notes or unbounded isolates.
  Future<OfflineTranscriptResult> transcribeWavFile(
    String wavPath, {
    String? locale,
    String? modelId,
  }) {
    final targetModel = normalizeModelId(modelId ?? _activeModelId);
    final worker = _worker ??= _NanoWorker(this, () => _worker = null);
    return worker.submit(wavPath, locale, targetModel);
  }

  bool _stopping = false;
  HttpClient? _http;
  Process? _cli;

  Future<OfflineTranscriptResult> _transcribe(
    String wavPath,
    String? locale,
    String modelId,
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
    if (await File(trimmed).length() > 16000 * 2 * 120 + 65536) {
      return const OfflineTranscriptResult(
        ok: false,
        reason: 'audio_too_large',
      );
    }

    final isSenseVoice = modelId == SenseVoiceSmallSpec.modelId;
    final lang = isSenseVoice
        ? normalizeSenseVoiceLanguageCode(locale)
        : normalizeLanguageCode(locale);

    // 1. Localhost-only loopback HTTP server (strictly loopback-verified).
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
        isSenseVoice ? (lang.isEmpty ? 'auto' : lang) : lang,
        modelName: isSenseVoice
            ? SenseVoiceSmallSpec.modelId
            : 'cohere-transcribe-2.0-nano',
        backendLabel: isSenseVoice
            ? 'sherpa-onnx-loopback:sensevoice-small-int8'
            : 'crispasr-loopback:cohere-transcribe-2-nano',
      );
      if (httpRes != null) return httpRes;
    }

    if (isSenseVoice) {
      // 2a. In-process Sherpa-ONNX FFI (libvoxbar_sherpa) with SenseVoice Small INT8 ONNX.
      final svDir = await resolveInstalledSenseVoiceDir();
      if (!_stopping && svDir != null) {
        final ffiRes = await _transcribeViaSherpaFfi(svDir, trimmed, lang);
        if (ffiRes != null) return ffiRes;
      }

      // 3a. Local sherpa-onnx-offline CLI with SenseVoice Small INT8 ONNX.
      final sherpaCli = await resolveSherpaCliPath();
      final inspected = svDir != null
          ? await inspectSenseVoiceDirAsync(svDir)
          : null;
      if (!_stopping && inspected != null && sherpaCli != null) {
        try {
          final args = <String>[
            '--sense-voice-model=${inspected.modelPath}',
            '--tokens=${inspected.tokensPath}',
            '--sense-voice-use-itn=true',
            if (lang.isNotEmpty) '--sense-voice-language=$lang',
            '--num-threads=2',
            trimmed,
          ];
          final proc = _cli = await Process.start(sherpaCli, args);
          if (_stopping) proc.kill(ProcessSignal.sigkill);
          final output = await Future.wait([
            _readText(proc.stdout),
            _readText(proc.stderr),
          ], eagerError: true);
          if (await proc.exitCode == 0) {
            final out = _extractSherpaTranscriptText(
              '${output[0]}\n${output[1]}',
            );
            if (out.isNotEmpty) {
              return OfflineTranscriptResult(
                ok: true,
                text: out,
                backend: 'sherpa-onnx-cli:sensevoice-small-int8',
              );
            }
          }
        } catch (_) {
          _cli?.kill(ProcessSignal.sigkill);
        } finally {
          _cli = null;
        }
      }

      if (svDir == null) {
        return const OfflineTranscriptResult(
          ok: false,
          backend: SenseVoiceSmallSpec.modelId,
          reason: 'sensevoice_model_missing',
        );
      }
      return const OfflineTranscriptResult(
        ok: false,
        backend: SenseVoiceSmallSpec.modelId,
        reason: 'sherpa_runtime_unavailable',
      );
    }

    // 2b. In-process CrispASR FFI (libvoxbar_crispasr / libcrispasr) with local GGUF.
    final modelPath = await resolveInstalledModelPath();
    if (!_stopping && modelPath != null) {
      final ffiRes = await _transcribeViaCrispAsrFfi(modelPath, trimmed, lang);
      if (ffiRes != null) return ffiRes;
    }

    // 3b. Local CrispASR CLI with Cohere Transcribe 2.0 Nano Q5_K GGUF.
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

  static String _extractSherpaTranscriptText(String raw) {
    for (final line in raw.split('\n').reversed) {
      final trimmed = line.trim();
      if (trimmed.startsWith('{') && trimmed.contains('"text"')) {
        try {
          final decoded = jsonDecode(trimmed);
          if (decoded is Map<String, dynamic>) {
            final text = (decoded['text'] ?? '').toString().trim();
            if (text.isNotEmpty) return text;
          }
        } catch (_) {}
      }
    }
    return '';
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
    String language, {
    required String modelName,
    required String backendLabel,
  }) async {
    final client = _http = HttpClient()
      ..connectionTimeout = const Duration(seconds: 5)
      ..findProxy = (_) => 'DIRECT';
    try {
      final endpoint = baseUri.path.contains('/audio/transcriptions')
          ? baseUri
          : baseUri.replace(path: '/v1/audio/transcriptions');
      final boundary =
          '----RelayChatOfflineAsr${DateTime.now().microsecondsSinceEpoch}';
      final wavBytes = await File(wavPath).readAsBytes();
      final body = BytesBuilder(copy: false)
        ..add(utf8.encode('--$boundary\r\n'))
        ..add(
          utf8.encode(
            'Content-Disposition: form-data; name="model"\r\n\r\n'
            '$modelName\r\n',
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
            backend: backendLabel,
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

typedef _WorkerInit = (
  SendPort,
  List<String>,
  List<String>,
  List<String>,
  List<String>,
  String?,
  bool,
);
typedef _Job = (String, String?, String);

class _NanoWorker {
  _NanoWorker(this.owner, this.onExit) {
    replies.listen(_receive);
    Isolate.spawn<_WorkerInit>(
      _run,
      (
        replies.sendPort,
        owner.candidateModelPaths(),
        owner.customLibraryPaths,
        owner.candidateSenseVoiceModelDirs(),
        owner.customSherpaLibraryPaths,
        owner.loopbackServerUrl,
        owner.allowExternalLibraries,
      ),
      onExit: replies.sendPort,
      debugName: 'offline-asr',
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

  bool get isBusy => _pending != null || _job != null;

  Future<OfflineTranscriptResult> submit(
    String path,
    String? locale,
    String modelId,
  ) {
    if (_pending != null || _stopping) {
      return Future.value(
        const OfflineTranscriptResult(ok: false, reason: 'transcription_busy'),
      );
    }
    _timer?.cancel();
    _timer = Timer(owner.inferenceTimeout, () => stop('transcription_timeout'));
    final pending = _pending = Completer<OfflineTranscriptResult>();
    _job = (path, locale, modelId);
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
    final (
      reply,
      models,
      libraries,
      senseVoiceDirs,
      sherpaLibraries,
      url,
      allowExternal,
    ) = init;
    final service = CohereTranscribeNanoService(
      customModelPaths: models,
      customLibraryPaths: libraries,
      customSenseVoiceModelDirs: senseVoiceDirs,
      customSherpaLibraryPaths: sherpaLibraries,
      loopbackServerUrl: url,
      allowExternalLibraries: allowExternal,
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
        final (path, locale, modelId) = message as _Job;
        reply.send(await service._transcribe(path, locale, modelId));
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

class _DownloadHandle {
  SendPort? controlPort;
  bool cancelled = false;

  void cancel() {
    cancelled = true;
    controlPort?.send('cancel');
  }
}

typedef _DownloadArtifactTuple = (String, String, int, String);
typedef _DownloadWorkerInit = (
  SendPort,
  bool,
  String,
  List<_DownloadArtifactTuple>,
);

Future<CohereModelDownloadResult> _runBackgroundDownload({
  required _DownloadHandle handle,
  required void Function(double progress)? onProgress,
  required bool isMultiFile,
  required String destinationPath,
  required List<_DownloadArtifactTuple> artifacts,
}) async {
  final receive = ReceivePort();
  final completer = Completer<CohereModelDownloadResult>();
  receive.listen((msg) {
    if (msg is SendPort) {
      handle.controlPort = msg;
      if (handle.cancelled) msg.send('cancel');
    } else if (msg is double) {
      onProgress?.call(msg);
    } else if (msg is Map<Object?, Object?>) {
      if (!completer.isCompleted) {
        completer.complete(
          CohereModelDownloadResult(
            ok: msg['ok'] == true,
            path: msg['path'] as String?,
            sha256: msg['sha256'] as String?,
            bytesDownloaded: (msg['bytes'] as int?) ?? 0,
            reason: msg['reason'] as String?,
          ),
        );
      }
      receive.close();
    } else if (msg == null) {
      if (!completer.isCompleted) {
        completer.complete(
          CohereModelDownloadResult(
            ok: false,
            reason: handle.cancelled ? 'download_cancelled' : 'download_failed',
          ),
        );
      }
      receive.close();
    }
  });
  try {
    await Isolate.spawn<_DownloadWorkerInit>(
      _downloadWorkerMain,
      (receive.sendPort, isMultiFile, destinationPath, artifacts),
      onExit: receive.sendPort,
      debugName: 'asr-model-download',
    );
  } catch (e) {
    receive.close();
    return CohereModelDownloadResult(ok: false, reason: 'download_failed:$e');
  }
  return completer.future;
}

Future<void> _downloadWorkerMain(_DownloadWorkerInit init) async {
  final (reply, isMultiFile, destinationPath, artifacts) = init;
  final control = ReceivePort();
  reply.send(control.sendPort);

  var cancelled = false;
  final client = HttpClient()..connectionTimeout = const Duration(seconds: 20);
  IOSink? sink;
  Directory? staging;

  control.listen((msg) {
    if (msg == 'cancel') {
      cancelled = true;
      client.close(force: true);
    }
  });

  void finish(Map<String, Object?> payload) {
    control.close();
    reply.send(payload);
  }

  try {
    final parentDir = isMultiFile
        ? Directory(destinationPath).parent
        : File(destinationPath).parent;
    staging = await parentDir.createTemp(
      isMultiFile ? '.sensevoice-' : '.nano-',
    );
    final totalExpected = artifacts.fold<int>(
      0,
      (sum, a) => sum + (a.$3 > 0 ? a.$3 : 1),
    );
    var totalReceived = 0;
    var lastProgressMs = 0;
    var lastProgressVal = -1.0;
    String? primaryHash;

    for (final (fileName, urlStr, expectedLen, expectedHash) in artifacts) {
      if (cancelled) {
        finish({'ok': false, 'reason': 'download_cancelled'});
        return;
      }
      var uri = Uri.parse(urlStr);
      bool isLoopbackHost(String host) {
        final h = host.toLowerCase();
        return h == '127.0.0.1' || h == 'localhost' || h == '::1';
      }

      final allowLoopbackHttp =
          uri.scheme.toLowerCase() == 'http' && isLoopbackHost(uri.host);
      HttpClientResponse? resp;
      for (var hops = 0; hops < 6; hops++) {
        final scheme = uri.scheme.toLowerCase();
        // Enforce HTTPS on all remote requests and every redirect hop (Alert #7).
        final schemeAllowed =
            scheme == 'https' ||
            (allowLoopbackHttp && scheme == 'http' && isLoopbackHost(uri.host));
        if (!schemeAllowed) {
          finish({'ok': false, 'reason': 'insecure_redirect'});
          return;
        }
        final req = await client.getUrl(uri);
        req.followRedirects = false;
        final candidate = await req.close().timeout(
          const Duration(minutes: 15),
        );
        if (cancelled) {
          finish({'ok': false, 'reason': 'download_cancelled'});
          return;
        }
        if (candidate.statusCode >= 300 && candidate.statusCode < 400) {
          final loc = candidate.headers.value(HttpHeaders.locationHeader);
          await candidate.drain<void>();
          if (loc == null || loc.trim().isEmpty) {
            finish({'ok': false, 'reason': 'http_${candidate.statusCode}'});
            return;
          }
          uri = uri.resolve(loc.trim());
          continue;
        }
        resp = candidate;
        break;
      }
      if (resp == null) {
        finish({'ok': false, 'reason': 'too_many_redirects'});
        return;
      }
      if (resp.statusCode < 200 || resp.statusCode >= 300) {
        finish({'ok': false, 'reason': 'http_${resp.statusCode}'});
        return;
      }
      final effectiveTotal = !isMultiFile && resp.contentLength > 0
          ? resp.contentLength
          : (totalExpected > 0 ? totalExpected : expectedLen);
      final outPath = isMultiFile
          ? '${staging.path}${Platform.pathSeparator}$fileName'
          : '${staging.path}${Platform.pathSeparator}model.part';
      sink = File(outPath).openWrite();
      final digestSink = _SingleDigestSink();
      final hasher = crypto.sha256.startChunkedConversion(digestSink);
      await for (final chunk in resp) {
        if (cancelled) {
          finish({'ok': false, 'reason': 'download_cancelled'});
          return;
        }
        sink.add(chunk);
        hasher.add(chunk);
        totalReceived += chunk.length;
        if (effectiveTotal > 0) {
          final p = (totalReceived / effectiveTotal).clamp(0.0, 0.99);
          final nowMs = DateTime.now().millisecondsSinceEpoch;
          if (p - lastProgressVal >= 0.01 || nowMs - lastProgressMs >= 120) {
            lastProgressVal = p;
            lastProgressMs = nowMs;
            reply.send(p);
          }
        }
      }
      await sink.flush();
      await sink.close();
      sink = null;
      hasher.close();

      final actualHash = digestSink.digest.toString().toLowerCase();
      if (actualHash != expectedHash) {
        finish({
          'ok': false,
          'sha256': actualHash,
          'bytes': totalReceived,
          'reason': 'sha256_mismatch',
        });
        return;
      }
      primaryHash ??= actualHash;
    }

    if (cancelled) {
      finish({'ok': false, 'reason': 'download_cancelled'});
      return;
    }

    if (isMultiFile) {
      final destDir = Directory(destinationPath);
      if (await FileSystemEntity.type(destinationPath, followLinks: false) ==
          FileSystemEntityType.directory) {
        if (await destDir.resolveSymbolicLinks() != destDir.absolute.path) {
          finish({'ok': false, 'reason': 'shared_model_path'});
          return;
        }
        await destDir.delete(recursive: true);
      }
      await staging.rename(destinationPath);
      staging = null;
    } else {
      final partFile = File(
        '${staging.path}${Platform.pathSeparator}model.part',
      );
      await partFile.rename(destinationPath);
    }

    finish({
      'ok': true,
      'path': destinationPath,
      'sha256': primaryHash,
      'bytes': totalReceived,
    });
  } catch (e) {
    if (sink != null) {
      try {
        await sink.close();
      } catch (_) {}
    }
    finish({
      'ok': false,
      'reason': cancelled ? 'download_cancelled' : 'download_failed:$e',
    });
  } finally {
    client.close(force: true);
    try {
      if (staging != null && await staging.exists()) {
        await staging.delete(recursive: true);
      }
    } on FileSystemException {
      // Cleanup errors must not turn a verified install into a failure.
    }
  }
}
