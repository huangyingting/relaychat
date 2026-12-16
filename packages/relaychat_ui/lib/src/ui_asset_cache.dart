import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:material_ui/material_ui.dart';

/// Bounded, non-blocking UI asset cache eliminating synchronous disk I/O
/// (`FileSystemEntity.typeSync`) and repeated `base64Decode` calls during
/// widget `build()` frames.
class UiAssetCache {
  UiAssetCache({this.maxThumbnails = 256, this.maxFileEntries = 512});

  /// Process-wide default cache shared across avatars and chat attachments.
  static final UiAssetCache shared = UiAssetCache();

  final int maxThumbnails;
  final int maxFileEntries;

  final LinkedHashMap<String, _CachedThumb> _thumbnails =
      LinkedHashMap<String, _CachedThumb>();
  final LinkedHashMap<String, bool> _fileExists = LinkedHashMap<String, bool>();
  final Set<String> _probingPaths = <String>{};
  final ValueNotifier<int> _fileAvailabilityRevision = ValueNotifier<int>(0);
  int _thumbnailDecodeCount = 0;
  final LinkedHashMap<String, MemoryImage> _decryptedImages =
      LinkedHashMap<String, MemoryImage>();
  final Set<String> _decryptingIds = <String>{};
  final Set<String> _plainFileFallbackIds = <String>{};

  /// Returns an in-memory [MemoryImage] for an `RCAT1` at-rest encrypted
  /// attachment, or schedules a single async decryption through [loader]
  /// without ever writing plaintext to flash (Alert #4). Falls back to
  /// [FileImage] only if [loader] returns `null` (e.g., in-memory test doubles).
  ImageProvider? decryptedAttachmentImage(
    String attachmentId,
    Future<Uint8List?> Function() loader, {
    String? fallbackPath,
  }) {
    final hit = _decryptedImages.remove(attachmentId);
    if (hit != null) {
      _decryptedImages[attachmentId] = hit;
      return hit;
    }
    if (_plainFileFallbackIds.contains(attachmentId) &&
        fallbackPath != null &&
        fallbackPath.isNotEmpty) {
      return FileImage(File(fallbackPath));
    }
    if (_decryptingIds.add(attachmentId)) {
      unawaited(
        loader()
            .then((bytes) {
              if (bytes != null && bytes.isNotEmpty) {
                _decryptedImages[attachmentId] = MemoryImage(bytes);
                while (_decryptedImages.length > 48) {
                  _decryptedImages.remove(_decryptedImages.keys.first);
                }
                _fileAvailabilityRevision.value++;
              } else {
                if (_plainFileFallbackIds.add(attachmentId)) {
                  _fileAvailabilityRevision.value++;
                }
              }
            })
            .catchError((Object _) {})
            .whenComplete(() {
              _decryptingIds.remove(attachmentId);
            }),
      );
    }
    return null;
  }

  /// Notifies listeners whenever a background async file existence probe
  /// resolves to a different state than previously assumed.
  ValueListenable<int> get fileAvailabilityListenable =>
      _fileAvailabilityRevision;

  /// Number of `base64Decode` operations performed (useful for perf tests).
  int get thumbnailDecodeCount => _thumbnailDecodeCount;

  /// Returns a cached [MemoryImage] for [cacheKey] / [base64Data], decoding at
  /// most once per unique payload and maintaining an LRU bound of [maxThumbnails].
  MemoryImage? thumbnailImage(String cacheKey, String? base64Data) {
    if (base64Data == null || base64Data.isEmpty) return null;
    final existing = _thumbnails.remove(cacheKey);
    if (existing != null && existing.base64Data == base64Data) {
      _thumbnails[cacheKey] = existing;
      return existing.image;
    }
    try {
      final bytes = base64Decode(base64Data);
      if (bytes.isEmpty) return null;
      _thumbnailDecodeCount++;
      final image = MemoryImage(bytes);
      _thumbnails[cacheKey] = _CachedThumb(base64Data, image);
      while (_thumbnails.length > maxThumbnails) {
        _thumbnails.remove(_thumbnails.keys.first);
      }
      return image;
    } catch (_) {
      return null;
    }
  }

  /// Non-blocking file presence check safe to call inside `build()`.
  ///
  /// Never performs synchronous disk I/O. If [path] is not yet cached, returns
  /// [assumePresentUntilVerified] immediately (avoiding frame-1 flicker when
  /// engine metadata already indicates a local file) and schedules a single
  /// async `FileSystemEntity.type` probe that updates [fileAvailabilityListenable]
  /// if the actual filesystem state differs.
  bool isFilePresent(String? path, {bool assumePresentUntilVerified = true}) {
    if (path == null || path.isEmpty) return false;
    final cached = _fileExists.remove(path);
    if (cached != null) {
      _fileExists[path] = cached;
      return cached;
    }
    _scheduleProbe(path, assumed: assumePresentUntilVerified);
    return assumePresentUntilVerified;
  }

  void _scheduleProbe(String path, {required bool assumed}) {
    if (!_probingPaths.add(path)) return;
    unawaited(
      FileSystemEntity.type(path, followLinks: false)
          .then((type) {
            final present = type == FileSystemEntityType.file;
            _putFileExists(path, present);
            if (present != assumed) {
              _fileAvailabilityRevision.value++;
            }
          })
          .catchError((Object _) {
            _putFileExists(path, false);
            if (assumed) {
              _fileAvailabilityRevision.value++;
            }
          })
          .whenComplete(() {
            _probingPaths.remove(path);
          }),
    );
  }

  void _putFileExists(String path, bool present) {
    _fileExists.remove(path);
    _fileExists[path] = present;
    while (_fileExists.length > maxFileEntries) {
      _fileExists.remove(_fileExists.keys.first);
    }
  }

  void markFilePresent(String? path) {
    if (path == null || path.isEmpty) return;
    final prev = _fileExists[path];
    _putFileExists(path, true);
    if (prev != true) {
      _fileAvailabilityRevision.value++;
    }
  }

  void markFileMissing(String? path) {
    if (path == null || path.isEmpty) return;
    final prev = _fileExists[path];
    _putFileExists(path, false);
    if (prev != false) {
      _fileAvailabilityRevision.value++;
    }
  }

  void invalidateFile(String? path) {
    if (path == null || path.isEmpty) return;
    if (_fileExists.remove(path) != null) {
      _fileAvailabilityRevision.value++;
    }
  }

  void clear() {
    _thumbnails.clear();
    _decryptedImages.clear();
    _decryptingIds.clear();
    _plainFileFallbackIds.clear();
    _fileExists.clear();
    _probingPaths.clear();
    _fileAvailabilityRevision.value++;
  }
}

class _CachedThumb {
  const _CachedThumb(this.base64Data, this.image);

  final String base64Data;
  final MemoryImage image;
}
